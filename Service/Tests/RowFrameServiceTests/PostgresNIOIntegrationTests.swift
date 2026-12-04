//
//  PostgresNIOIntegrationTests.swift
//  RowFrame
//
//  Copyright (c) 2026 Jerry Hale.
//
//  This file is part of RowFrame and is licensed under the GNU Affero
//  General Public License, version 3 only. See LICENSE for the full text.
//
//  SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
import MySQLNIO
import NIOCore
import NIOPosix
import NIOSSL
import NIOTLS
import PostgresNIO
import RowFrameCore
import XCTVapor
@testable import RowFrameService

final class PostgresNIOIntegrationTests: XCTestCase {
    private let loop = MultiThreadedEventLoopGroup.singleton.next()
    private let logger = LocalPostgres.driverLogger

    func testConnectionAPIActivatesOnlyProbedPostgresProfiles() async throws {
        let fixture = try Fixture()
        let workspace = FixtureWorkspace.test
        let directory = URL(fileURLWithPath: fixture.path("rf59-profiles"), isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let profileFile = directory.appendingPathComponent(workspace.rawValue + ".json")
        let network = directory.appendingPathComponent("network.json")
        let resources = directory.appendingPathComponent("resources.json")
        let postgresRefs = [["tlsTrust": "pg-ca", "secretRef": "pg-reader"],
                            ["tlsTrust": "pg-untrusted", "secretRef": "pg-reader"]]
        let mysqlRefs = [["tlsTrust": "mysql-ca", "secretRef": "mysql-reader"]]
        var targets: [[String: Any]] = [
            ["host": "127.0.0.1", "port": 3306, "address": "127.0.0.1"],
            ["host": "localhost", "port": fixture.port, "address": "127.0.0.1", "workspaceProfiles": [workspace.rawValue: mysqlRefs]],
            ["engine": "postgresql", "host": "localhost", "port": fixture.port, "address": "127.0.0.1", "workspaceProfiles": [workspace.rawValue: postgresRefs]],
        ]
        if fixture.port != 5432 {
            targets.append(["engine": "postgresql", "host": "localhost", "port": 5432, "address": "127.0.0.1", "workspaceProfiles": [workspace.rawValue: postgresRefs]])
        }
        try JSONSerialization.data(withJSONObject: targets).write(to: network)
        try JSONSerialization.data(withJSONObject: [
            "secrets": ["pg-reader": ["username": "rowframe_query", "passwordFile": fixture.path("reporting-password")]],
            "trust": ["pg-ca": fixture.path("tls/ca.pem"), "pg-untrusted": fixture.path("other-tls/ca.pem")],
        ]).write(to: resources)
        let profiles = WorkspaceConnectionProfiles(environment: [
            "ROWFRAME_MYSQL_PROFILE_DIR": directory.path,
            "ROWFRAME_MYSQL_NETWORK_POLICY_FILE": network.path,
            "ROWFRAME_MYSQL_PROFILE_RESOURCES_FILE": resources.path,
        ])
        let gate = ProfileSaveTestGate()
        let setup = WorkspaceConnectionSetup(profiles: profiles) { candidate, workspace, loop in
            let reading = try await profiles.test(candidate, for: workspace, on: loop)
            if case .postgresql(let postgres) = candidate, postgres.profile.name == "Paused save" { await gate.pause() }
            return reading
        }
        let identity = OIDCIdentity(issuer: workspace.provider.issuer, subject: FixtureAccount.testAdmin.rawValue)
        let session = BrowserSession(id: workspace.rawValue, identity: identity, workspace: workspace.id,
                                     expiresAt: ContinuousClock.now + .seconds(30), expiry: Task {})
        let app = try await Application.make(.testing)
        do {
            let routes = app.grouped("api", "v1").grouped(PrivateAPIResponses(),
                EngineRoutingTestSession(administrator: true, fixedSession: session), RequireCSRF(origin: "https://rowframe.test"))
            setup.register(on: routes)
            let datasets = WorkspaceDatasets(rowPolicy: .init(file: nil, memberships: nil), profiles: profiles)
            DatasetRoutes(datasets: datasets).register(on: routes)
            PivotRoutes(datasets: datasets).register(on: routes)
            try await checkPostgresConnectionAPI(app, session: session, port: fixture.port, profileFile: profileFile, gate: gate)
            XCTAssertThrowsError(try profiles.activeMySQLConnection(for: workspace.id)) { error in
                XCTAssertEqual(error as? MySQLProfileError, .engineUnavailable)
            }
            try await app.asyncShutdown()
        } catch {
            try? await app.asyncShutdown()
            throw error
        }
    }

    private func checkPostgresConnectionAPI(_ app: Application, session: BrowserSession,
                                            port: Int, profileFile: URL, gate: ProfileSaveTestGate) async throws {
        let path = "/api/v1/workspaces/\(session.workspace.rawValue)/connection"
        let headers: HTTPHeaders = ["X-Test-Workspace": session.workspace.rawValue, "Content-Type": "application/json",
                                    "Origin": "https://rowframe.test", "X-CSRF-Token": session.csrfToken]
        let proposal: [String: Any] = [
            "engine": "postgresql", "name": "PostgreSQL setup", "host": "localhost", "port": port,
            "database": "rowframe_fixture", "schema": "rf58_setup", "tlsTrust": "pg-ca", "secretRef": "pg-reader",
            "allowedSchemas": [], "allowedViews": [["schema": "rowframe_fixture", "view": "approved_order_details"]],
        ]

        func send(_ method: HTTPMethod, _ path: String, proposal: [String: Any],
                  requestHeaders: HTTPHeaders? = nil) async throws -> XCTHTTPResponse {
            let bytes = try JSONSerialization.data(withJSONObject: proposal)
            return try await app.sendRequest(method, path, headers: requestHeaders ?? headers, body: ByteBuffer(bytes: bytes))
        }

        let before = try await app.sendRequest(.GET, path, headers: headers)
        XCTAssertEqual(before.status, .ok)
        let settings = try before.content.decode(FixtureConnectionSettings.self)
        XCTAssertEqual(settings.profile.selection.engine, .mysql)
        let sameEndpoint = settings.selections.filter { $0.host == "localhost" && $0.port == port }
        XCTAssertEqual(Set(sameEndpoint.map(\.engine)), [.mysql, .postgresql])
        var noCSRF = headers
        noCSRF.remove(name: "X-CSRF-Token")
        var analyst = headers
        analyst.add(name: "X-Test-Restricted", value: "1")
        for (method, route) in [(HTTPMethod.POST, path + "/test"), (.PUT, path)] {
            let deniedCSRF = try await send(method, route, proposal: proposal, requestHeaders: noCSRF)
            XCTAssertEqual(deniedCSRF.status, .forbidden)
            XCTAssertEqual(try deniedCSRF.content.decode(APIErrorBody.self).code, "csrf_invalid")
            let deniedRole = try await send(method, route, proposal: proposal, requestHeaders: analyst)
            XCTAssertEqual(deniedRole.status, .forbidden)
            XCTAssertEqual(try deniedRole.content.decode(APIErrorBody.self).code, "connection_setup_forbidden")
        }
        var live = proposal
        if port == 5432 { live.removeValue(forKey: "port") }
        let tested = try await send(.POST, path + "/test", proposal: live)
        XCTAssertEqual(tested.status, .ok)
        let reading = try tested.content.decode(ConnectionReading.self)
        XCTAssertTrue(reading.tlsVersion.hasPrefix("TLSv1."))
        XCTAssertFalse(reading.tlsCipher.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: profileFile.path))

        let invalidProposals: [([String: Any], String)] = [
            (["secretRef": "mysql-reader", "tlsTrust": "mysql-ca"], "profile_selection_not_allowed"),
            (["host": "outside-policy.example"], "target_not_allowed"),
            (["tlsTrust": "pg-untrusted"], "tls_verification_failed"),
            (["schema": "rf58_denied"], "source_unavailable"),
            (["schema": "rf58_missing"], "source_unavailable"),
            (["allowedSchemas": ["rf58_setup"], "allowedViews": []], "source_unavailable"),
            (["allowedSchemas": ["rowframe_fixture"], "allowedViews": [["schema": "rowframe_fixture", "view": "missing_view"]]], "source_unavailable"),
            (["engine": "unknown"], "invalid_profile"),
        ]
        for (replacement, code) in invalidProposals {
            for (method, route) in [(HTTPMethod.POST, path + "/test"), (.PUT, path)] {
                let response = try await send(method, route, proposal: proposal.merging(replacement) { _, candidate in candidate })
                XCTAssertEqual(response.status, .unprocessableEntity, code)
                XCTAssertEqual(try response.content.decode(APIErrorBody.self).code, code)
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: profileFile.path))
        let after = try await app.sendRequest(.GET, path, headers: headers)
        XCTAssertEqual(try after.content.decode(FixtureConnectionSettings.self), settings)
        let stillMySQL = try await app.sendRequest(.GET, "/api/v1/datasets", headers: headers)
        XCTAssertEqual(try stillMySQL.content.decode(DatasetList.self).datasets.map(\.id), ["order-details", "orders"])

        let activation = try await send(.PUT, path, proposal: live)
        XCTAssertEqual(activation.status, .ok)
        let active = try activation.content.decode(FixtureConnectionSettings.self)
        XCTAssertEqual(active.profile.selection.engine, .postgresql)
        XCTAssertEqual(try JSONDecoder().decode(WorkspaceConnectionProfile.self, from: Data(contentsOf: profileFile)), active.profile)
        for replacement in [["host": "outside-policy.example"], ["tlsTrust": "pg-untrusted"]] {
            let failed = try await send(.PUT, path, proposal: proposal.merging(replacement) { _, proposed in proposed })
            XCTAssertEqual(failed.status, .unprocessableEntity)
        }
        let preserved = try await app.sendRequest(.GET, path, headers: headers)
        XCTAssertEqual(try preserved.content.decode(FixtureConnectionSettings.self), active)
        let datasets = try await app.sendRequest(.GET, "/api/v1/datasets", headers: headers)
        let summaries = try datasets.content.decode(DatasetList.self).datasets
        XCTAssertEqual(summaries.count, 1)
        let datasetID = try XCTUnwrap(summaries.first?.id)
        XCTAssertEqual(PostgresDatasetID(datasetID)?.kind, .published)
        let pivot = try await send(.POST, "/api/v1/pivots", proposal: [
            "datasetId": datasetID, "rows": [], "columns": [], "measures": ["row-count"], "filters": [], "inputs": [],
        ])
        XCTAssertEqual(pivot.status, .accepted)
        let result = try await completedPivot(pivot.content.decode(PivotJobStatus.self).queryId, app: app, headers: headers)
        XCTAssertEqual(result.status, .completed)
        let count = try XCTUnwrap(result.result?.cells.first?.values.first ?? nil)
        XCTAssertEqual(count.value, "5")

        let paused = proposal.merging(["name": "Paused save"]) { _, proposed in proposed }
        let bytes = try JSONSerialization.data(withJSONObject: paused)
        let slow = Task { try await app.sendRequest(.PUT, path, headers: headers, body: ByteBuffer(bytes: bytes)) }
        do {
            let deadline = ContinuousClock.now + .seconds(5)
            while !(await gate.isPaused) {
                guard ContinuousClock.now < deadline else { throw FixtureFailure.probeDidNotPause }
                try await Task.sleep(for: .milliseconds(20))
            }
            let winning = proposal.merging(["name": "Winning save"]) { _, proposed in proposed }
            let winner = try await send(.PUT, path, proposal: winning)
            XCTAssertEqual(winner.status, .ok)
            await gate.resume()
            let loser = try await slow.value
            XCTAssertEqual(loser.status, .conflict)
            XCTAssertEqual(try loser.content.decode(APIErrorBody.self).code, "profile_changed")
            let current = try await app.sendRequest(.GET, path, headers: headers)
            XCTAssertEqual(try current.content.get(String.self, at: "profile", "name"), "Winning save")
        } catch {
            await gate.resume()
            _ = await slow.result
            throw error
        }

        var saved = proposal
        saved.removeValue(forKey: "port")
        try JSONSerialization.data(withJSONObject: saved).write(to: profileFile)
        let configured = try await app.sendRequest(.GET, path, headers: headers)
        XCTAssertEqual(configured.status, .ok)
        guard case .postgresql(let profile) = try configured.content.decode(FixtureConnectionSettings.self).profile else {
            return XCTFail("Expected a stored PostgreSQL profile.")
        }
        XCTAssertEqual(profile.database, "rowframe_fixture")
        XCTAssertEqual(profile.schema, "rf58_setup")
        XCTAssertEqual(profile.port, 5432)
    }

    func testWorkspaceRoutesKeepMySQLAndPostgresSourcesSeparate() async throws {
        let profiles = try Fixture().savedPostgresProfile(for: .test)
        let datasets = WorkspaceDatasets(rowPolicy: .init(file: nil, memberships: nil), profiles: profiles)
        let app = try await Application.make(.testing)
        do {
            let routes = app.grouped("api", "v1").grouped(PrivateAPIResponses(), EngineRoutingTestSession())
            DatasetRoutes(datasets: datasets).register(on: routes)
            PivotRoutes(datasets: datasets).register(on: routes)
            try await checkWorkspaceRoutes(app)
            try await app.asyncShutdown()
        } catch {
            try? await app.asyncShutdown()
            throw error
        }
    }

    private func checkWorkspaceRoutes(_ app: Application) async throws {
        let mysql: HTTPHeaders = ["X-Test-Workspace": FixtureWorkspace.development.rawValue]
        let postgres: HTTPHeaders = ["X-Test-Workspace": FixtureWorkspace.test.rawValue]
        let mysqlList = try await app.sendRequest(.GET, "/api/v1/datasets", headers: mysql)
        XCTAssertEqual(mysqlList.status, .ok)
        let legacy = try mysqlList.content.decode(DatasetList.self).datasets
        XCTAssertEqual(legacy.map(\.id), ["order-details", "orders"])
        let postgresList = try await app.sendRequest(.GET, "/api/v1/datasets", headers: postgres)
        XCTAssertEqual(postgresList.status, .ok)
        let summary = try XCTUnwrap(postgresList.content.decode(DatasetList.self).datasets.first)
        let dataset = summary.id
        XCTAssertEqual(PostgresDatasetID(dataset)?.kind, .published)
        XCTAssertEqual(summary.source, legacy.first?.source)

        let detail = try await app.sendRequest(.GET, "/api/v1/datasets/\(dataset)", headers: postgres)
        XCTAssertEqual(detail.status, .ok)
        XCTAssertEqual(try detail.content.get(String.self, at: "measures", 0, "id"), "row-count")
        let wrongPostgres = try await app.sendRequest(.GET, "/api/v1/datasets/order-details", headers: postgres)
        let wrongMySQL = try await app.sendRequest(.GET, "/api/v1/datasets/\(dataset)", headers: mysql)
        XCTAssertEqual(wrongPostgres.status, .notFound)
        XCTAssertEqual(wrongMySQL.status, .notFound)
        XCTAssertEqual(try wrongPostgres.content.decode(APIErrorBody.self).code, "dataset_source_inactive")
        XCTAssertEqual(try wrongMySQL.content.decode(APIErrorBody.self).code, "dataset_source_inactive")

        let definition = try JSONDecoder().decode(PivotRequest.self, from: Data("""
            {"datasetId":"\(dataset)","rows":[],"columns":[],"measures":["row-count"],"filters":[],"inputs":[]}
            """.utf8))
        let receipt = try await app.sendRequest(.POST, "/api/v1/pivots", headers: postgres) { request async throws in
            try request.content.encode(definition)
        }
        XCTAssertEqual(receipt.status, .accepted)
        let id = try receipt.content.decode(PivotJobStatus.self).queryId
        let completed = try await completedPivot(id, app: app, headers: postgres)
        XCTAssertEqual(completed.status, .completed)
        let value = try XCTUnwrap(completed.result?.cells.first?.values.first ?? nil)
        XCTAssertEqual(value.type, .integer)
        XCTAssertEqual(value.value, "5")
        let proof = try XCTUnwrap(completed.resultProof)
        let proofResponse = try await app.sendRequest(.POST, "/api/v1/pivots/\(id)/verify-result", headers: postgres) { request async throws in
            try request.content.encode(EngineRoutingTestProof(proof: proof, definition: definition))
        }
        XCTAssertEqual(proofResponse.status, .noContent)
        let otherWorkspace = try await app.sendRequest(.GET, "/api/v1/pivots/\(id)", headers: mysql)
        XCTAssertEqual(otherWorkspace.status, .notFound)
    }

    func testPostgresFixtureEnforcesMembershipFieldGrantsAndRowScope() async throws {
        let fixture = try Fixture()
        let workspace = FixtureWorkspace.development
        let policy = URL(fileURLWithPath: fixture.path("rf60-row-policy.json"))
        try Data("{}".utf8).write(to: policy, options: .atomic)
        let rowPolicy = WorkspaceRowPolicy(file: policy.path, memberships: nil)
        let datasets = WorkspaceDatasets(rowPolicy: rowPolicy, profiles: try fixture.savedPostgresProfile(for: workspace))
        let pivots = PivotRoutes(datasets: datasets)
        let origin = "https://rowframe.test"
        let authentication = BrowserAuthentication(origin: origin,
            providers: [workspace.id: BrowserOIDC(provider: workspace.provider, redirectURI: origin + "/auth/callback", clientSecret: "unused")],
            workspaces: [workspace.summary], memberships: nil)
        let sessions = BrowserSessions(jobs: pivots.jobs, lifetime: 30, authentication: authentication)
        func headers(for account: FixtureAccount) async -> HTTPHeaders {
            let identity = OIDCIdentity(issuer: workspace.provider.issuer, subject: account.rawValue)
            let session = await sessions.startSession(identity: identity, workspace: workspace.id, replacing: nil)
            return ["Cookie": "\(AuthCookie.session)=\(session.id)", "Origin": origin, "X-CSRF-Token": session.csrfToken]
        }
        let broad = await headers(for: .analyst)
        let restricted = await headers(for: .restricted)
        let viewer = await headers(for: .viewer)
        let nonmember = await headers(for: .testAdmin)
        let app = try await Application.make(.testing)
        do {
            let routes = app.grouped("api", "v1").grouped(PrivateAPIResponses(), RequireBrowserSession(sessions: sessions),
                RequireCSRF(origin: origin))
            DatasetRoutes(datasets: datasets).register(on: routes)
            pivots.register(on: routes)
            try await checkPostgresScope(app, broad: broad, restricted: restricted, viewer: viewer, nonmember: nonmember,
                policy: policy, expected: fixture.rowCounts(), fixture: fixture)
            try await app.asyncShutdown()
        } catch {
            try? await app.asyncShutdown()
            throw error
        }
    }

    private func checkPostgresScope(_ app: Application, broad: HTTPHeaders, restricted: HTTPHeaders, viewer: HTTPHeaders,
                                   nonmember: HTTPHeaders, policy: URL, expected: RowCounts, fixture: Fixture) async throws {
        struct Field: Decodable {
            let id: String
            let allowedPlacements: [String]
        }
        let listPath = "/api/v1/datasets"
        let list = try await app.sendRequest(.GET, listPath, headers: broad)
        let dataset = try XCTUnwrap(list.content.decode(DatasetList.self).datasets.first?.id)
        let source = try XCTUnwrap(PostgresDatasetID(dataset)?.sourceID)
        let detailPath = "\(listPath)/\(dataset)"
        let fixtureBuckets = DateBucketPeriod.allCases.filter { !$0.isFiscal }.map {
            "bucket.\($0.rawValue)." + DiscoveredDatasetID.encode("order_date")
        }
        let sharedFields = ["sales-channel", "order-date", "quantity-ordered", "line-amount"] + fixtureBuckets
        for (headers, fields) in [(broad, ["customer", "product-line"] + sharedFields), (restricted, ["customer"] + sharedFields)] {
            let list = try await app.sendRequest(.GET, listPath, headers: headers)
            XCTAssertEqual(list.status, .ok)
            XCTAssertEqual(try list.content.decode(DatasetList.self).datasets.map(\.id), [dataset])
            let detail = try await app.sendRequest(.GET, detailPath, headers: headers)
            XCTAssertEqual(detail.status, .ok)
            let granted = try detail.content.get([Field].self, at: "fields")
            XCTAssertEqual(granted.map(\.id), fields)
            XCTAssertTrue(granted.allSatisfy { field in
                Set(field.allowedPlacements) == (["quantity-ordered", "line-amount"].contains(field.id) ? ["filters"] : ["rows", "columns", "filters"])
            })
        }

        let viewerList = try await app.sendRequest(.GET, listPath, headers: viewer)
        XCTAssertTrue(try viewerList.content.decode(DatasetList.self).datasets.isEmpty)
        let viewerDetail = try await app.sendRequest(.GET, detailPath, headers: viewer)
        XCTAssertEqual(viewerDetail.status, .forbidden)
        let outsider = try await app.sendRequest(.GET, listPath, headers: nonmember)
        XCTAssertEqual(outsider.status, .unauthorized)
        let deniedField = try await app.sendRequest(.GET, detailPath + "/fields/product-line/members", headers: restricted)
        XCTAssertEqual(deniedField.status, .notFound)
        XCTAssertEqual(try deniedField.content.get(String.self, at: "code"), "field_not_found")
        let productLines = try await app.sendRequest(.GET, detailPath + "/fields/product-line/members", headers: broad)
        XCTAssertEqual(productLines.status, .ok)
        XCTAssertEqual(try productLines.content.decode(MemberPage.self).members.map(\.id), ["12", "13"])

        let definition = PivotRequest(datasetId: dataset, rows: [], columns: [], measures: ["row-count"], filters: [], inputs: [])
        let deniedPivot = try await app.sendRequest(.POST, "/api/v1/pivots", headers: nonmember) { request async throws in
            try request.content.encode(definition)
        }
        XCTAssertEqual(deniedPivot.status, .unauthorized)

        func runCount(_ headers: HTTPHeaders, matches expected: String) async throws -> PivotJobStatus {
            let receipt = try await app.sendRequest(.POST, "/api/v1/pivots", headers: headers) { request async throws in
                try request.content.encode(definition)
            }
            XCTAssertEqual(receipt.status, .accepted)
            let accepted = try receipt.content.decode(PivotJobStatus.self)
            let completed = try await completedPivot(accepted.queryId, app: app, headers: headers)
            XCTAssertEqual(completed.status, .completed)
            let value = try XCTUnwrap(completed.result?.cells.first?.values.first ?? nil)
            XCTAssertEqual(value.type, .integer)
            XCTAssertEqual(value.value, expected)
            return completed
        }

        _ = try await runCount(broad, matches: expected.broad)
        let initial = try await runCount(restricted, matches: expected.restricted)
        let proof = EngineRoutingTestProof(proof: try XCTUnwrap(initial.resultProof), definition: definition)
        func verifyInitialCount() async throws -> HTTPResponseStatus {
            let response = try await app.sendRequest(.POST, "/api/v1/pivots/\(initial.queryId)/verify-result",
                                                     headers: restricted) { request async throws in
                try request.content.encode(proof)
            }
            return response.status
        }
        try await checkScopedPivot(fixture, app: app, dataset: dataset, broad: broad, restricted: restricted)
        try await checkGroupedCalculations(fixture, app: app, dataset: dataset, broad: broad, restricted: restricted)
        let scopeCursor = try await checkScopedFieldTools(fixture, app: app, dataset: dataset, broad: broad, restricted: restricted)
        let verified = try await verifyInitialCount()
        XCTAssertEqual(verified, .noContent)
        // Customer 145 is outside the account's original grant.
        let key = "fixture:postgresql:\(source)"
        func narrow(to customers: [String], key: String) throws {
            try JSONEncoder().encode([key: ["fixture-restricted": customers]]).write(to: policy, options: .atomic)
        }
        try narrow(to: ["141", "145"], key: key)
        let staleCursor = URLQueryItem(name: "cursor", value: scopeCursor).query
        let oldMembers = try await app.sendRequest(.GET, "\(detailPath)/fields/customer/members?\(staleCursor)", headers: restricted)
        XCTAssertEqual(oldMembers.status, .badRequest)
        let revoked = try await verifyInitialCount()
        XCTAssertEqual(revoked, .notFound)
        let priorCount = try await app.sendRequest(.GET, "/api/v1/pivots/\(initial.queryId)", headers: restricted)
        XCTAssertEqual(priorCount.status, .notFound)
        _ = try await runCount(restricted, matches: expected.narrowed)
        try narrow(to: ["145"], key: key)
        _ = try await runCount(restricted, matches: expected.empty)
        try narrow(to: ["141"], key: "fixture")
        _ = try await runCount(restricted, matches: expected.empty)
        try narrow(to: ["141"], key: "fixture:postgresql:other-source")
        _ = try await runCount(restricted, matches: expected.restricted)
    }

    private func checkScopedFieldTools(_ fixture: Fixture, app: Application, dataset: String,
                                       broad: HTTPHeaders, restricted: HTTPHeaders) async throws -> String {
        let route = "/api/v1/datasets/\(dataset)"
        let source = "rowframe_fixture.sales_order_items"
        try fixture.adminSQL("UPDATE \(source) SET customer_name = 'Café Supply' WHERE customer_number IN (141, 145)")
        defer {
            try? fixture.adminSQL("""
                UPDATE \(source) SET customer_name = CASE customer_number
                    WHEN 141 THEN 'Harbor Trail Supply' ELSE 'Juniper Market' END WHERE customer_number IN (141, 145)
                """)
        }
        var restrictedCursor: String?
        for (headers, customers, marchChannels) in [(broad, ["124", "141", "145"], ["store", "web"]),
                                                   (restricted, ["124", "141"], ["store"])] {
            var seen: [String] = []
            var next: String?
            repeat {
                let query = [URLQueryItem(name: "limit", value: "1"), URLQueryItem(name: "cursor", value: next)].query
                let response = try await app.sendRequest(.GET, "\(route)/fields/customer/members?\(query)", headers: headers)
                XCTAssertEqual(response.status, .ok)
                let page = try response.content.decode(MemberPage.self)
                seen += page.members.map(\.id)
                next = page.nextCursor
                if customers.count == 2, restrictedCursor == nil { restrictedCursor = next }
            } while next != nil && seen.count <= customers.count
            XCTAssertEqual(seen, customers)
            let search = URLQueryItem(name: "q", value: "CAFE\u{301}").query
            let response = try await app.sendRequest(.GET, "\(route)/fields/customer/members?\(search)", headers: headers)
            XCTAssertEqual(response.status, .ok)
            let matches = try response.content.decode(MemberPage.self).members
            XCTAssertEqual(matches.map(\.id), Array(customers.dropFirst()))
            XCTAssertTrue(matches.allSatisfy { $0.label == "Café Supply" })

            let inputs = """
                [{"inputId":"order-period","lower":{"type":"date","value":"2024-03-01"},
                  "upper":{"type":"date","value":"2024-03-31"}}]
                """
            let members = try await postJSON("""
                {"q":"","limit":1,"inputs":\(inputs)}
                """, to: "\(route)/fields/sales-channel/members", app: app, headers: headers)
            XCTAssertEqual(members.status, .ok)
            var page = try members.content.decode(MemberPage.self)
            var values = page.members
            if let cursor = page.nextCursor {
                let nextPage = try await postJSON("""
                    {"cursor":"\(cursor)","limit":1,"inputs":\(inputs)}
                    """, to: "\(route)/fields/sales-channel/members", app: app, headers: headers)
                page = try nextPage.content.decode(MemberPage.self)
                values += page.members
                XCTAssertNil(page.nextCursor)
            }
            XCTAssertEqual(try values.map { try XCTUnwrap($0.value?.scalar) }, marchChannels.map(PivotValue.text))

            let month = "bucket.month." + DiscoveredDatasetID.encode("order_date")
            let profile = try await postJSON("""
                {"fieldIds":["customer","sales-channel","\(month)"],"inputs":\(inputs)}
                """, to: "\(route)/field-profile", app: app, headers: headers)
            XCTAssertEqual(profile.status, .ok)
            let sample = try profile.content.decode(FieldProfileResponse.self)
            XCTAssertEqual(sample.status, .available)
            XCTAssertEqual(sample.sampleSize, marchChannels.count)
            XCTAssertEqual(sample.fields?.map(\.sampledDistinctCount), [marchChannels.count, marchChannels.count, 1])
            let allRows = try await postJSON("""
                {"fieldIds":["sales-channel"],"inputs":[]}
                """, to: "\(route)/field-profile", app: app, headers: headers)
            let all = try allRows.content.decode(FieldProfileResponse.self)
            XCTAssertEqual(all.sampleSize, customers.count == 2 ? 4 : 5)
            XCTAssertEqual(all.fields?.first?.sampledDistinctCount, 3)
        }
        let cursor = try XCTUnwrap(restrictedCursor)
        let query = URLQueryItem(name: "cursor", value: cursor).query
        let borrowed = try await app.sendRequest(.GET, "\(route)/fields/customer/members?\(query)", headers: broad)
        XCTAssertEqual(borrowed.status, .badRequest)
        return cursor
    }

    private struct ScopedGroup: Hashable, Decodable {
        let rowLevel: Int
        let columnLevel: Int
        let customer: String?
        let channel: String?
        let sum: String?
        let count: String
    }

    private func checkScopedPivot(_ fixture: Fixture, app: Application, dataset: String,
                                  broad: HTTPHeaders, restricted: HTTPHeaders) async throws {
        func submit(_ headers: HTTPHeaders, from: String, through: String, filters: String) async throws -> XCTHTTPResponse {
            let request = Data("""
                {"datasetId":"\(dataset)","rows":["customer"],"columns":["sales-channel"],
                 "measures":["sum-quantity-ordered","row-count"],"filters":\(filters),
                 "inputs":[{"inputId":"order-period","lower":{"type":"date","value":"\(from)"},
                            "upper":{"type":"date","value":"\(through)"}}]}
                """.utf8)
            return try await app.sendRequest(.POST, "/api/v1/pivots", headers: headers,
                body: ByteBuffer(bytes: request)) { request async throws in
                request.headers.contentType = .json
            }
        }
        let filters = """
            [{"fieldId":"quantity-ordered","operator":"notEquals","value":{"type":"integer","value":"2"}},
             {"fieldId":"order-date","operator":"lessThan","value":{"type":"date","value":"2024-06-01"}}]
            """
        let database = try fixture.connection()
        for (headers, scope) in [(broad, "TRUE"), (restricted, "customer_number IN (124, 141)")] {
            for (from, through) in [("2024-02-01", "2024-03-31"), ("2024-05-01", "2024-05-31")] {
                let sql = PostgresQuery(unsafeSQL: """
                    SELECT coalesce(json_agg(expected), '[]')::text FROM (
                        SELECT 1 - grouping(customer_number) AS "rowLevel",
                               1 - grouping(sales_channel) AS "columnLevel",
                               customer_number::text AS customer, sales_channel AS channel,
                               sum(quantity_ordered)::text AS sum, count(*)::text AS count
                        FROM rowframe_fixture.approved_order_details
                        WHERE \(scope) AND quantity_ordered <> 2
                          AND order_date < DATE '2024-06-01'
                          AND order_date BETWEEN DATE '\(from)' AND DATE '\(through)'
                        GROUP BY GROUPING SETS ((customer_number, sales_channel), (customer_number), (sales_channel), ())
                    ) AS expected
                    """)
                let expected = try await database.withReadOnlyTransaction(on: loop) { connection in
                    let json = try await self.scalar(sql, as: String.self, on: connection)
                    return try JSONDecoder().decode([ScopedGroup].self, from: Data(json.utf8))
                }
                let accepted = try await submit(headers, from: from, through: through, filters: filters)
                XCTAssertEqual(accepted.status, .accepted)
                let job = try await completedPivot(accepted.content.decode(PivotJobStatus.self).queryId, app: app, headers: headers)
                XCTAssertEqual(job.status, .completed)
                let result = try XCTUnwrap(job.result)
                XCTAssertEqual(result.measures.map(\.valueType), [.decimal, .integer])
                let actual = try pivotGroups(result)
                XCTAssertEqual(actual.count, expected.count)
                XCTAssertEqual(Set(actual), Set(expected))
                if from == "2024-02-01" {
                    XCTAssertTrue(result.columns.contains { $0.members.first?.label == "NULL" && $0.members.first?.memberId == nil })
                    XCTAssertLessThan(result.cells.count, result.rows.count * result.columns.count)
                } else {
                    XCTAssertTrue(result.rows.isEmpty && result.columns.isEmpty && result.cells.isEmpty)
                    XCTAssertEqual(result.totals.count, 1)
                }
            }
        }
        let denied = try await submit(restricted, from: "2024-02-01", through: "2024-05-31", filters: """
            [{"fieldId":"customer","operator":"equals","value":{"type":"member","value":"145"}}]
            """)
        XCTAssertEqual(denied.status, .forbidden)
        let overflow = try await submit(broad, from: "2024-02-01", through: "2024-05-31", filters: """
            [{"fieldId":"quantity-ordered","operator":"equals","value":{"type":"integer","value":"9223372036854775808"}}]
            """)
        XCTAssertEqual(overflow.status, .unprocessableEntity)
    }

    private struct CalculationGroup: Hashable, Decodable {
        let row: [String?]
        let column: [String?]
        let values: [String?]
    }

    private func checkGroupedCalculations(_ fixture: Fixture, app: Application, dataset: String,
                                          broad: HTTPHeaders, restricted: HTTPHeaders) async throws {
        try fixture.adminSQL("""
            INSERT INTO rowframe_fixture.sales_order_items VALUES
                (67001, 'RF67_ZERO', 124, 'Cedar & Coast Outfitters', 'USA', 12, 'Camping & Shelter', '2024-05-05', 0, 5.00, 'return'),
                (67002, 'RF67_RETURN', 141, 'Harbor Trail Supply', 'Canada', 12, 'Camping & Shelter', '2024-05-06', -2, 12.55, 'return')
            """)
        defer { try? fixture.adminSQL("DELETE FROM rowframe_fixture.sales_order_items WHERE order_number IN (67001, 67002)") }
        let month = "bucket.month." + DiscoveredDatasetID.encode("order_date")
        let measureIDs = ["percent.amount-grandTotal", "ratio.amount-per-unit", "row-count", "min-line-amount", "max-line-amount",
                          "average-line-amount", "distinct-count-customer", "distinct-count-sales-channel", "sum-line-amount",
                          "percent.amount-rowTotal", "percent.amount-columnTotal", "min-quantity-ordered", "percent.row-count"]
        let measures = String(decoding: try JSONEncoder().encode(measureIDs), as: UTF8.self)
        let database = try fixture.connection()
        for (headers, roleSQL) in [(broad, "TRUE"), (restricted, "customer_number IN (124, 141)")] {
            for (from, through) in [("2024-02-01", "2024-05-31"), ("2024-05-05", "2024-05-05"), ("2024-06-01", "2024-06-30")] {
                let expectedSQL = PostgresQuery(unsafeSQL: """
                    WITH source AS (
                        SELECT *, date_trunc('month', order_date::timestamp)::date AS month
                        FROM rowframe_fixture.approved_order_details
                        WHERE \(roleSQL) AND order_date BETWEEN DATE '\(from)' AND DATE '\(through)'
                    ), stats AS (
                        SELECT 2 - grouping(customer_number) - grouping(month) AS r, 1 - grouping(sales_channel) AS c,
                               customer_number, month, sales_channel, sum(line_amount) AS amount, sum(quantity_ordered) AS units,
                               count(*) AS population, min(line_amount) AS low, max(line_amount) AS high, avg(line_amount) AS mean,
                               count(DISTINCT customer_number) AS customers, count(DISTINCT sales_channel) AS channels,
                               min(quantity_ordered) AS min_units
                        FROM source
                        GROUP BY GROUPING SETS ((customer_number, month, sales_channel), (customer_number, month),
                            (customer_number, sales_channel), (customer_number), (sales_channel), ())
                    )
                    SELECT coalesce(jsonb_agg(jsonb_build_object(
                        'row', CASE s.r WHEN 0 THEN '[]'::jsonb WHEN 1 THEN jsonb_build_array(s.customer_number::text)
                                    ELSE jsonb_build_array(s.customer_number::text, s.month::text) END,
                        'column', CASE s.c WHEN 0 THEN '[]'::jsonb ELSE jsonb_build_array(s.sales_channel) END,
                        'values', jsonb_build_array(
                            round(s.amount / nullif(grand.amount, 0), 6)::text, round(s.amount / nullif(s.units, 0), 6)::text,
                            s.population::text, s.low::text, s.high::text, round(s.mean, 6)::text, s.customers::text, s.channels::text,
                            s.amount::text, round(s.amount / nullif(rt.amount, 0), 6)::text, round(s.amount / nullif(ct.amount, 0), 6)::text,
                            s.min_units::text, round(s.population::numeric / nullif(grand.population, 0), 4)::text)
                        )), '[]')::text
                    FROM stats AS s
                    JOIN stats AS grand ON grand.r = 0 AND grand.c = 0
                    JOIN stats AS rt ON rt.r = s.r AND rt.c = 0 AND rt.customer_number IS NOT DISTINCT FROM s.customer_number
                        AND rt.month IS NOT DISTINCT FROM s.month
                    JOIN stats AS ct ON ct.r = 0 AND ct.c = s.c AND ct.sales_channel IS NOT DISTINCT FROM s.sales_channel
                    """)
                let expected = try await database.withReadOnlyTransaction(on: loop) { connection in
                    let json = try await self.scalar(expectedSQL, as: String.self, on: connection)
                    return try JSONDecoder().decode([CalculationGroup].self, from: Data(json.utf8))
                }
                let accepted = try await postJSON("""
                    {"datasetId":"\(dataset)","rows":["customer","\(month)"],"columns":["sales-channel"],"measures":\(measures),
                     "filters":[],"inputs":[{"inputId":"order-period","lower":{"type":"date","value":"\(from)"},
                                            "upper":{"type":"date","value":"\(through)"}}]}
                    """, to: "/api/v1/pivots", app: app, headers: headers)
                XCTAssertEqual(accepted.status, .accepted)
                let job = try await completedPivot(accepted.content.decode(PivotJobStatus.self).queryId, app: app, headers: headers)
                XCTAssertEqual(job.status, .completed)
                let result = try XCTUnwrap(job.result)
                XCTAssertEqual(result.measures.map(\.id), measureIDs)
                XCTAssertEqual(result.measures.first?.unit, "%")
                XCTAssertEqual(result.measures[1].unit, "USD per unit")
                XCTAssertEqual(result.measures[8].currencyCode, "USD")
                XCTAssertEqual(result.measures[11].valueType, .integer)
                let actual = try calculationGroups(result)
                XCTAssertEqual(actual.count, expected.count)
                XCTAssertEqual(Set(actual), Set(expected))
                if from == "2024-02-01" {
                    XCTAssertLessThan(result.cells.count, result.rows.count * result.columns.count)
                    XCTAssertFalse(try XCTUnwrap(result.hierarchy).subtotals.isEmpty)
                }
            }
        }
    }

    private func calculationGroups(_ result: PivotResult) throws -> [CalculationGroup] {
        func keys(_ members: [PivotResult.Member]) -> [String?] {
            members.map { member in
                guard let id = member.memberId else { return nil }
                return id.hasPrefix("text.") ? DiscoveredDatasetID.decode(String(id.dropFirst(5))) : id
            }
        }
        let hierarchy = try XCTUnwrap(result.hierarchy)
        let rowPaths = Dictionary(uniqueKeysWithValues: hierarchy.rowPaths.map { ($0.key, $0.members) })
        let columnPaths = Dictionary(uniqueKeysWithValues: hierarchy.columnPaths.map { ($0.key, $0.members) })
        let leaves = result.cells.map {
            CalculationGroup(row: keys(result.rows[$0.row].members), column: keys(result.columns[$0.column].members),
                             values: $0.values.map { $0?.value })
        }
        let totals = result.totals.map {
            CalculationGroup(row: keys($0.row.map { result.rows[$0].members } ?? []),
                             column: keys($0.column.map { result.columns[$0].members } ?? []), values: $0.values.map { $0?.value })
        }
        let subtotals = try hierarchy.subtotals.map {
            CalculationGroup(row: keys(try XCTUnwrap(rowPaths[$0.rowKey])), column: keys(try XCTUnwrap(columnPaths[$0.columnKey])),
                             values: $0.values.map { $0?.value })
        }
        return leaves + totals + subtotals
    }

    private func pivotGroups(_ result: PivotResult) throws -> [ScopedGroup] {
        func group(_ rowLevel: Int, _ columnLevel: Int, _ row: Int?, _ column: Int?,
                   _ values: [PivotResult.Value?]) throws -> ScopedGroup {
            XCTAssertEqual(row == nil, rowLevel == 0)
            XCTAssertEqual(column == nil, columnLevel == 0)
            let customer = row.flatMap { result.rows[$0].members.first?.memberId }
            let member = column.flatMap { result.columns[$0].members.first }
            let channel = member?.memberId == nil ? nil : member?.label
            return .init(rowLevel: rowLevel, columnLevel: columnLevel, customer: customer, channel: channel,
                         sum: values.first.flatMap { $0?.value }, count: try XCTUnwrap(values.last.flatMap { $0?.value }))
        }
        return try result.cells.map { try group(1, 1, $0.row, $0.column, $0.values) } +
            result.totals.map { try group($0.rowLevel, $0.columnLevel, $0.row, $0.column, $0.values) }
    }

    private func completedPivot(_ id: String, app: Application, headers: HTTPHeaders,
                                route: String = "/api/v1/pivots") async throws -> PivotJobStatus {
        let deadline = ContinuousClock.now + .seconds(5)
        repeat {
            let response = try await app.sendRequest(.GET, "\(route)/\(id)", headers: headers)
            XCTAssertEqual(response.status, .ok)
            let job = try response.content.decode(PivotJobStatus.self)
            if job.status != .queued && job.status != .running { return job }
            try await Task.sleep(for: .milliseconds(20))
        } while ContinuousClock.now < deadline
        throw FixtureFailure.pivotDidNotComplete
    }

    func testPostgresCatalogDiscoversOnlyApprovedReadableSources() async throws {
        let fixture = try Fixture()
        let workspace = FixtureWorkspace.development
        let approvedView = DatasetSourceName(schema: "rf61_views", name: "Current \"Orders\"")
        let profiles = try fixture.savedPostgresProfile(for: workspace, schema: "Catalog Sales",
            allowedSchemas: ["Catalog Sales", "rf61_denied", "pg_catalog", "information_schema"],
            additionalViews: [approvedView])
        guard case .postgresql(let profile) = try profiles.activeConnectionProfile(for: workspace.id) else {
            return XCTFail("Expected a saved PostgreSQL profile.")
        }
        let reading = try await fixture.connection().probeCatalog(profile, on: loop)
        XCTAssertTrue(reading.tlsVersion.hasPrefix("TLS"))
        let datasets = WorkspaceDatasets(rowPolicy: .init(file: nil, memberships: nil), profiles: profiles)
        let app = try await Application.make(.testing)
        do {
            let routes = app.grouped("api", "v1").grouped(PrivateAPIResponses(), EngineRoutingTestSession())
            DatasetRoutes(datasets: datasets).register(on: routes)
            PivotRoutes(datasets: datasets).register(on: routes)
            try await checkPostgresCatalog(app, workspace: workspace, approvedView: approvedView)
            try await app.asyncShutdown()
        } catch {
            try? await app.asyncShutdown()
            throw error
        }
    }

    private func checkPostgresCatalog(_ app: Application, workspace: FixtureWorkspace, approvedView: DatasetSourceName) async throws {
        let headers: HTTPHeaders = ["X-Test-Workspace": workspace.rawValue]
        let route = "/api/v1/datasets"
        let first = try await app.sendRequest(.GET, route, headers: headers)
        XCTAssertEqual(first.status, .ok)
        let page1 = try first.content.decode(DatasetList.self)
        XCTAssertEqual(page1.datasets.count, 51)
        let published = try XCTUnwrap(page1.datasets.first?.id)
        let sourceID = try XCTUnwrap(PostgresDatasetID(published)?.sourceID)
        XCTAssertEqual(PostgresDatasetID(published)?.kind, .published)
        func discoveredID(_ name: DatasetSourceName) -> String {
            PostgresDatasetID(kind: .discovered, sourceID: sourceID, name: name).value
        }
        let cursor = try XCTUnwrap(page1.nextCursor)
        let second = try await app.sendRequest(.GET, "\(route)?cursor=\(cursor)", headers: headers)
        XCTAssertEqual(second.status, .ok)
        let page2 = try second.content.decode(DatasetList.self)
        XCTAssertNil(page2.nextCursor)
        let discovered = Array(page1.datasets.dropFirst()) + page2.datasets
        let table = DatasetSourceName(schema: "Catalog Sales", name: "Orders. Q4")
        let wide = DatasetSourceName(schema: table.schema, name: "too_wide")
        let unsupported = DatasetSourceName(schema: table.schema, name: "unsupported")
        let expected = [table] + (1...53).map {
            DatasetSourceName(schema: table.schema, name: String(format: "page_%02d", $0))
        } + [wide, unsupported, approvedView]
        XCTAssertEqual(discovered.map(\.source), expected)
        XCTAssertTrue(discovered.allSatisfy { $0.kind == "discovered" && $0.metadataOnly == false })
        XCTAssertEqual(Set(discovered.map(\.id)).count, expected.count)
        let summary = try XCTUnwrap(discovered.first)
        XCTAssertEqual(summary.sourceType, .table)
        XCTAssertEqual(summary.description, "Quarterly order catalog.")
        let view = try XCTUnwrap(discovered.last)
        XCTAssertEqual(view.sourceType, .view)
        XCTAssertEqual(view.description, "Approved subset of order fields.")

        try await checkPostgresColumns(app, headers: headers, table: summary, view: view)
        let invalid = try await app.sendRequest(.GET, "\(route)?cursor=invalid", headers: headers)
        XCTAssertEqual(invalid.status, .badRequest)
        let tooWide = try await app.sendRequest(.GET, "\(route)/\(discoveredID(wide))", headers: headers)
        XCTAssertEqual(tooWide.status, .unprocessableEntity)
        XCTAssertEqual(try tooWide.content.decode(APIErrorBody.self).code, "catalog_too_large")
        let unsupportedDetail = try await app.sendRequest(.GET, "\(route)/\(discoveredID(unsupported))", headers: headers)
        XCTAssertEqual(unsupportedDetail.status, .ok)
        XCTAssertTrue(try unsupportedDetail.content.get([CatalogField].self, at: "fields").isEmpty)
        XCTAssertEqual(try unsupportedDetail.content.get(String.self, at: "unsupportedColumns", 0, "dataType"), "uuid")

        let denied = [DatasetSourceName(schema: "rf61_denied", name: "hidden"),
                      .init(schema: "rf61_views", name: "unapproved"),
                      .init(schema: table.schema, name: "unreadable"),
                      .init(schema: table.schema, name: "materialized_orders"),
                      .init(schema: "pg_catalog", name: "pg_class"),
                      .init(schema: table.schema, name: "orders. q4")]
        for name in denied {
            let response = try await app.sendRequest(.GET, "\(route)/\(discoveredID(name))", headers: headers)
            XCTAssertEqual(response.status, .notFound, "\(name)")
        }

        var restricted = headers
        restricted.add(name: "X-Test-Restricted", value: "1")
        let scoped = try await app.sendRequest(.GET, route, headers: restricted)
        XCTAssertEqual(try scoped.content.decode(DatasetList.self).datasets.map(\.id), [published])
        let scopedDetail = try await app.sendRequest(.GET, "\(route)/\(summary.id)", headers: restricted)
        XCTAssertEqual(scopedDetail.status, .notFound)
        let count = PivotRequest(datasetId: summary.id, rows: [], columns: [], measures: ["row-count"], filters: [], inputs: [])
        let pivot = try await app.sendRequest(.POST, "/api/v1/pivots", headers: headers) { request async throws in
            try request.content.encode(count)
        }
        XCTAssertEqual(pivot.status, .accepted)
        let job = try await completedPivot(pivot.content.decode(PivotJobStatus.self).queryId, app: app, headers: headers)
        XCTAssertEqual((job.result?.cells.first?.values.first ?? nil)?.value, "0")
    }

    private struct CatalogField: Decodable {
        let valueType: String
        let sourceColumn: DatasetSourceColumn?
    }

    private func checkPostgresColumns(_ app: Application, headers: HTTPHeaders, table: DatasetSummary, view: DatasetSummary) async throws {
        let detail = try await app.sendRequest(.GET, "/api/v1/datasets/\(table.id)", headers: headers)
        XCTAssertEqual(detail.status, .ok)
        XCTAssertEqual(try detail.content.get(String.self, at: "source", "name"), table.source.name)
        XCTAssertEqual(try detail.content.get(String.self, at: "sourceType"), "table")
        XCTAssertEqual(try detail.content.get(String.self, at: "description"), table.description)
        let fields = try detail.content.get([CatalogField].self, at: "fields").filter { $0.sourceColumn != nil }
        XCTAssertEqual(fields.compactMap { $0.sourceColumn?.name }, ["Order ID", "Amount", "label", "is_paid", "shipped_on"])
        XCTAssertEqual(fields.compactMap { $0.sourceColumn?.position }, [1, 2, 3, 4, 5])
        XCTAssertEqual(fields.map(\.valueType), ["integer", "decimal", "text", "boolean", "date"])
        XCTAssertEqual(fields.compactMap { $0.sourceColumn?.nullable }, [false, true, true, false, true])
        XCTAssertEqual(fields.compactMap { $0.sourceColumn?.dataType }, ["bigint", "numeric(12,2)", "character varying(40)", "boolean", "date"])
        XCTAssertEqual(fields.dropFirst().first?.sourceColumn?.description, "Amount before tax.")
        let unsupported = try detail.content.get([DatasetSourceColumn].self, at: "unsupportedColumns")
        XCTAssertEqual(unsupported.map(\.name), ["metadata"])
        XCTAssertEqual(unsupported.map(\.dataType), ["jsonb"])
        let viewDetail = try await app.sendRequest(.GET, "/api/v1/datasets/\(view.id)", headers: headers)
        XCTAssertEqual(viewDetail.status, .ok)
        XCTAssertEqual(try viewDetail.content.get(String.self, at: "sourceType"), "view")
        XCTAssertEqual(try viewDetail.content.get([CatalogField].self, at: "fields").compactMap { $0.sourceColumn?.name }, ["Order ID"])
    }

    func testPostgresCuratedDefinitionsFollowTheActiveSourceAndColumnGrants() async throws {
        let fixture = try Fixture()
        let workspace = FixtureWorkspace.development
        let profiles = try fixture.savedPostgresProfile(for: workspace, schema: "rf63_sales", allowedSchemas: ["rf63_sales"])
        let datasets = WorkspaceDatasets(rowPolicy: .init(file: nil, memberships: nil), profiles: profiles)
        let pivots = PivotRoutes(datasets: datasets)
        let origin = "https://rowframe.test"
        let authentication = BrowserAuthentication(origin: origin,
            providers: [workspace.id: BrowserOIDC(provider: workspace.provider, redirectURI: origin + "/auth/callback", clientSecret: "unused")],
            workspaces: [workspace.summary], memberships: nil)
        let sessions = BrowserSessions(jobs: pivots.jobs, lifetime: 30, authentication: authentication)
        func headers(for account: FixtureAccount) async -> HTTPHeaders {
            let identity = OIDCIdentity(issuer: workspace.provider.issuer, subject: account.rawValue)
            let session = await sessions.startSession(identity: identity, workspace: workspace.id, replacing: nil)
            return ["Cookie": "\(AuthCookie.session)=\(session.id)", "Origin": origin, "X-CSRF-Token": session.csrfToken]
        }
        let admin = await headers(for: .developmentAdmin)
        let analyst = await headers(for: .analyst)
        let restricted = await headers(for: .restricted)
        let app = try await Application.make(.testing)
        do {
            let routes = app.grouped("api", "v1").grouped(PrivateAPIResponses(), RequireBrowserSession(sessions: sessions),
                RequireCSRF(origin: origin))
            DatasetRoutes(datasets: datasets).register(on: routes)
            pivots.register(on: routes)
            WorkspaceConnectionSetup(profiles: profiles).register(on: routes)
            try await checkPostgresPublication(app, workspace: workspace, profiles: profiles, fixture: fixture,
                                               admin: admin, analyst: analyst, restricted: restricted)
            try await app.asyncShutdown()
        } catch {
            try? await app.asyncShutdown()
            throw error
        }
    }

    func testPostgresCompositeJoinsPreserveGrainAndRejectFanOut() async throws {
        let fixture = try Fixture()
        let workspace = FixtureWorkspace.development
        let profiles = try fixture.savedPostgresProfile(for: workspace, schema: "rf64_joins", allowedSchemas: ["rf64_joins"])
        let datasets = WorkspaceDatasets(rowPolicy: .init(file: nil, memberships: nil), profiles: profiles)
        let pivots = PivotRoutes(datasets: datasets)
        let origin = "https://rowframe.test"
        let authentication = BrowserAuthentication(origin: origin,
            providers: [workspace.id: BrowserOIDC(provider: workspace.provider, redirectURI: origin + "/auth/callback", clientSecret: "unused")],
            workspaces: [workspace.summary], memberships: nil)
        let sessions = BrowserSessions(jobs: pivots.jobs, lifetime: 60, authentication: authentication)
        func headers(for account: FixtureAccount) async -> HTTPHeaders {
            let identity = OIDCIdentity(issuer: workspace.provider.issuer, subject: account.rawValue)
            let session = await sessions.startSession(identity: identity, workspace: workspace.id, replacing: nil)
            return ["Cookie": "\(AuthCookie.session)=\(session.id)", "Origin": origin, "X-CSRF-Token": session.csrfToken]
        }
        let admin = await headers(for: .developmentAdmin)
        let analyst = await headers(for: .analyst)
        let identity = OIDCIdentity(issuer: workspace.provider.issuer, subject: FixtureAccount.analyst.rawValue)
        let access = try XCTUnwrap(workspace.access(for: identity))
        let app = try await Application.make(.testing)
        do {
            let routes = app.grouped("api", "v1").grouped(PrivateAPIResponses(), RequireBrowserSession(sessions: sessions),
                RequireCSRF(origin: origin))
            WorkspaceConnectionSetup(profiles: profiles).register(on: routes)
            DatasetRoutes(datasets: datasets).register(on: routes)
            pivots.register(on: routes)
            let base = try await postgresJoinBase(app, headers: admin)
            let routesUnderTest = JoinFixtureRoutes(workspace: workspace, base: base)
            let table = try await verifyPostgresJoinKeys(app, routes: routesUnderTest, admin: admin, analyst: analyst)
            try await checkPostgresJoinApprovalScope(app, routes: routesUnderTest, table: table, admin: admin, profiles: profiles)
            try await checkPostgresJoinedReads(app, routes: routesUnderTest, table: table, admin: admin, analyst: analyst,
                                               datasets: datasets, access: access, fixture: fixture)
            try await app.asyncShutdown()
        } catch {
            try? await app.asyncShutdown()
            throw error
        }
    }

    private struct JoinFixtureRoutes {
        let workspace: FixtureWorkspace
        let base: PostgresDatasetID

        var publication: String { "/api/v1/workspaces/\(workspace.rawValue)/dataset-definitions/\(base.value)" }
        var review: String { publication + "/join-paths" }
        var verify: String { review + "/verify" }
        var curated: String { PostgresDatasetID(kind: .curated, sourceID: base.sourceID, name: base.name).value }

        func mapping(to target: String) -> JoinPath {
            .init(target: .init(schema: base.name.schema, name: target), pairs: [
                .init(baseColumn: "a_region", targetColumn: "zone"),
                .init(baseColumn: "z_location", targetColumn: "loc"),
            ])
        }
    }

    private struct JoinFixtureReview: Decodable {
        let candidates: [VerifiedJoin]
        let approvals: [JoinApproval]
    }

    private struct JoinFixtureApproval: Content {
        let path: JoinPath
        let direction: VerifiedJoin.Direction
        let relationship: VerifiedJoin.Relationship
        let joinType: JoinApproval.JoinType
        let baseGrain: String
        let evidenceRevision: String
    }

    private func postgresJoinBase(_ app: Application, headers: HTTPHeaders) async throws -> PostgresDatasetID {
        let page = try await datasetPage(app, headers: headers)
        let source = try XCTUnwrap(page.datasets.first { $0.source == .init(schema: "rf64_joins", name: "visits") })
        return try XCTUnwrap(PostgresDatasetID(source.id))
    }

    private func verifyPostgresJoinKeys(_ app: Application, routes: JoinFixtureRoutes, admin: HTTPHeaders,
                                        analyst: HTTPHeaders) async throws -> VerifiedJoin {
        let review = try await app.sendRequest(.GET, routes.review, headers: admin)
        XCTAssertEqual(review.status, .ok)
        let candidate = try XCTUnwrap(review.content.decode(JoinFixtureReview.self).candidates.first)
        XCTAssertEqual(candidate.evidence.foreignKey, "visit_location_fk")
        XCTAssertEqual(candidate.evidence.targetUniqueKey, "Location Directory_pkey")
        XCTAssertEqual(candidate.path.pairs.map(\.baseColumn), ["z_location", "a_region"])
        XCTAssertEqual(candidate.path.pairs.map(\.targetColumn), ["loc", "zone"])
        XCTAssertEqual(candidate.relationship, .manyToOne)
        let table = routes.mapping(to: "Location Directory")
        let manual = try await sendJoinFixture(.POST, routes.verify, body: table, app: app, headers: admin)
        XCTAssertEqual(try manual.content.decode(VerifiedJoin.self).evidenceRevision, candidate.evidenceRevision)
        let denied = try await sendJoinFixture(.POST, routes.verify, body: table, app: app, headers: analyst)
        XCTAssertEqual(denied.status, .forbidden)

        for target in ["partial_key", "expression_key", "collation_key", "invalid_key"] {
            let invalid = try await sendJoinFixture(.POST, routes.verify, body: routes.mapping(to: target), app: app, headers: admin)
            XCTAssertEqual(invalid.status, .unprocessableEntity, target)
            XCTAssertEqual(try invalid.content.decode(APIErrorBody.self).code, "join_key_unverified", target)
        }
        let includesBadge = JoinPath(target: table.target,
            pairs: table.pairs + [.init(baseColumn: "badge", targetColumn: "badge")])
        let includes = try await sendJoinFixture(.POST, routes.verify, body: includesBadge, app: app, headers: admin)
        XCTAssertEqual(try includes.content.decode(APIErrorBody.self).code, "join_key_unverified")
        let partitioned = try await sendJoinFixture(.POST, routes.verify, body: routes.mapping(to: "partitioned_locations"),
                                                     app: app, headers: admin)
        XCTAssertEqual(partitioned.status, .ok)
        XCTAssertEqual(try partitioned.content.decode(VerifiedJoin.self).path.pairs.map(\.targetColumn), ["loc", "zone"])
        let directory = PostgresDatasetID(kind: .discovered, sourceID: routes.base.sourceID, name: table.target)
        let oneToOne = JoinPath(target: .init(schema: routes.base.name.schema, name: "standalone_unique"),
            pairs: [.init(baseColumn: "loc", targetColumn: "loc"), .init(baseColumn: "zone", targetColumn: "zone")])
        let unique = try await sendJoinFixture(.POST, JoinFixtureRoutes(workspace: routes.workspace, base: directory).verify,
                                              body: oneToOne, app: app, headers: admin)
        let candidateKey = try unique.content.decode(VerifiedJoin.self)
        XCTAssertEqual(candidateKey.relationship, .oneToOne)
        XCTAssertEqual(candidateKey.evidence.targetUniqueKey, "standalone_location_key")
        XCTAssertEqual(candidateKey.path.pairs.map(\.targetColumn), ["zone", "loc"])
        let fields = try await app.sendRequest(.GET, routes.review + "/target?schema=rf64_joins&source=Location%20Directory", headers: admin)
        XCTAssertEqual(try fields.content.get([DatasetSourceColumn].self, at: "columns").map(\.name), ["loc", "zone", "badge"])
        return candidate
    }

    private func checkPostgresJoinApprovalScope(_ app: Application, routes: JoinFixtureRoutes, table: VerifiedJoin,
                                                 admin: HTTPHeaders, profiles: WorkspaceConnectionProfiles) async throws {
        let approval = try await sendJoinFixture(.PUT, routes.review, body: joinApproval(table), app: app, headers: admin)
        XCTAssertEqual(approval.status, .ok)
        XCTAssertTrue(try approval.content.decode(JoinApproval.self).preserveUnmatched)
        let active = try profiles.activeConnectionProfile(for: routes.workspace.id)
        var alternate = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(active)) as? [String: Any])
        alternate["host"] = "127.0.0.1"
        let second = try JSONDecoder().decode(WorkspaceConnectionProfile.self, from: JSONSerialization.data(withJSONObject: alternate))
        try await activate(second, in: routes.workspace, app: app, headers: admin)
        let otherBase = try await postgresJoinBase(app, headers: admin)
        let old = try await app.sendRequest(.GET, routes.review, headers: admin)
        XCTAssertEqual(try old.content.decode(APIErrorBody.self).code, "dataset_source_inactive")
        let other = try await app.sendRequest(.GET, JoinFixtureRoutes(workspace: routes.workspace, base: otherBase).review, headers: admin)
        XCTAssertTrue(try other.content.decode(JoinFixtureReview.self).approvals.isEmpty)
        try await activate(active, in: routes.workspace, app: app, headers: admin)
        let restored = try await app.sendRequest(.GET, routes.review, headers: admin)
        XCTAssertEqual(try restored.content.decode(JoinFixtureReview.self).approvals.first?.status, .approved)
    }

    private func checkPostgresJoinedReads(_ app: Application, routes: JoinFixtureRoutes, table: VerifiedJoin,
                                          admin: HTTPHeaders, analyst: HTTPHeaders, datasets: WorkspaceDatasets,
                                          access: WorkspaceAccess, fixture: Fixture) async throws {
        let forbidden = try await sendJoinFixture(.PUT, routes.publication, body: joinPublication(table.id, field: "private_note"),
                                                   app: app, headers: admin)
        XCTAssertEqual(try forbidden.content.decode(APIErrorBody.self).code, "invalid_joined_field")
        let published = try await sendJoinFixture(.PUT, routes.publication, body: joinPublication(table.id, field: "badge"),
                                                   app: app, headers: admin)
        XCTAssertEqual(published.status, .ok)
        let saved = try published.content.decode(CuratedDatasetRecord.self)
        let detail = try await app.sendRequest(.GET, "/api/v1/datasets/\(routes.curated)", headers: analyst)
        let field = try detail.content.get(String.self, at: "fields", 4, "joined", "column")
        XCTAssertEqual(field, "badge")
        let database = try fixture.connection()
        let joined = try await datasets.resolve(routes.curated, for: access, on: loop)
        try await comparePostgresJoin(joined, database: database)
        let count = PivotRequest(datasetId: routes.curated, rows: [], columns: [], measures: ["row-count"], filters: [], inputs: [])
        let receipt = try await sendJoinFixture(.POST, "/api/v1/pivots", body: count, app: app, headers: analyst)
        XCTAssertEqual(receipt.status, .accepted)
        let result = try await completedPivot(receipt.content.decode(PivotJobStatus.self).queryId, app: app, headers: analyst)
        XCTAssertEqual(result.status, .completed)
        XCTAssertEqual((result.result?.cells.first?.values.first ?? nil)?.value, "5")
        let badge = try XCTUnwrap(joined.published.joinPaths.first?.fields.first?.id.rawValue)
        let grouped = PivotRequest(datasetId: routes.curated, rows: [badge], columns: ["field." + DiscoveredDatasetID.encode("a_region")],
                                   measures: ["row-count"], filters: [], inputs: [])
        let groupedReceipt = try await sendJoinFixture(.POST, "/api/v1/pivots", body: grouped, app: app, headers: analyst)
        XCTAssertEqual(groupedReceipt.status, .accepted)
        let groupedJob = try await completedPivot(groupedReceipt.content.decode(PivotJobStatus.self).queryId, app: app, headers: analyst)
        let groupedResult = try XCTUnwrap(groupedJob.result)
        let keys = groupedResult.rows.compactMap { $0.members.first?.memberId }
        XCTAssertEqual(Set(keys), ["unmatched", "value.North", "value.South", "value.Remote"])
        XCTAssertEqual(groupedResult.rows.filter { $0.members.first?.memberId == nil }.count, 1)
        XCTAssertEqual(groupedResult.cells.count, 5)
        XCTAssertEqual((groupedResult.totals.first { $0.rowLevel == 0 && $0.columnLevel == 0 }?.values.first ?? nil)?.value, "5")
        let joinedChoices = try await postJSON("""
            {"inputs":[]}
            """, to: "/api/v1/datasets/\(routes.curated)/fields/\(badge)/members", app: app, headers: analyst)
        XCTAssertEqual(joinedChoices.status, .ok)
        let members = try joinedChoices.content.decode(MemberPage.self).members
        XCTAssertEqual(members.map(\.id), ["null", "unmatched", "value.North", "value.Remote", "value.South"])
        XCTAssertEqual(members.first?.value?.scalar, .member(MemberID("null")))
        try fixture.adminSQL(#"REVOKE SELECT (badge) ON rf64_joins."Location Directory" FROM rowframe_query"#)
        let narrowed = try await app.sendRequest(.GET, "/api/v1/datasets/\(routes.curated)", headers: analyst)
        XCTAssertEqual(narrowed.status, .ok)
        let allowed = try narrowed.content.get([PublishedField].self, at: "fields")
        XCTAssertFalse(allowed.contains { $0.id.hasPrefix("join.") })

        let path = routes.mapping(to: "location_view")
        let verified = try await sendJoinFixture(.POST, routes.verify, body: path, app: app, headers: admin)
        XCTAssertEqual(verified.status, .ok)
        let view = try verified.content.decode(VerifiedJoin.self)
        XCTAssertEqual(view.evidence.method, .viewScan)
        let approved = try await sendJoinFixture(.PUT, routes.review, body: joinApproval(view), app: app, headers: admin)
        XCTAssertEqual(approved.status, .ok)
        let republished = try await sendJoinFixture(.PUT, routes.publication,
            body: joinPublication(view.id, field: "badge", revision: saved.revision), app: app, headers: admin)
        XCTAssertEqual(republished.status, .ok)
        let authorized = try await datasets.resolve(routes.curated, for: access, on: loop)
        let plan = try authorized.source.queries.pivot(count.definition(), dataset: authorized)
        let run = try plan.prepareRead()
        // Simulate target rows changing after the service has prepared an approved plan.
        try fixture.adminSQL("INSERT INTO rf64_joins.view_rows VALUES (7, 'north', 'Duplicate')")
        do {
            _ = try await run(DatasetReadControl(), loop, LocalPostgres.driverLogger)
            XCTFail("Expected the runtime guard to reject duplicate target keys.")
        } catch DatasetReadFailure.joinFanOut {
            // The normal pivot execution path maps this failure to join_fanout.
        }
        let duplicate = try await sendJoinFixture(.POST, routes.verify, body: path, app: app, headers: admin)
        XCTAssertEqual(duplicate.status, .unprocessableEntity)
        XCTAssertEqual(try duplicate.content.decode(APIErrorBody.self).code, "join_fanout")
        let changed = try await app.sendRequest(.GET, routes.review, headers: admin)
        let latest = try changed.content.decode(JoinFixtureReview.self).approvals
        XCTAssertEqual(latest.first { $0.candidate.id == view.id }?.status, .needsReview)
    }

    private func comparePostgresJoin(_ dataset: AuthorizedDataset, database: LocalPostgres) async throws {
        let join = try XCTUnwrap(dataset.published.joinPaths.first)
        let badge = try XCTUnwrap(join.fields.first?.alias)
        let source = PostgresJoinedSource(base: dataset.source.name, paths: [join], columns: ["visit_id", badge, join.missing])
        try await database.withReadOnlyTransaction(on: loop) { connection in
            let expected = try await connection.query("""
                SELECT v.visit_id, d.badge, d.loc IS NULL
                FROM rf64_joins.visits AS v
                LEFT JOIN rf64_joins."Location Directory" AS d ON d.loc = v.z_location AND d.zone = v.a_region
                ORDER BY v.visit_id
                """, logger: self.logger).collect()
            let actual = try await connection.query(PostgresQuery(unsafeSQL: """
                WITH \(source.ctes.joined(separator: ",\n"))
                SELECT visit_id, \(PostgresJoinedSource.quote(badge)), \(PostgresJoinedSource.quote(join.missing))
                FROM \(source.from) ORDER BY visit_id
                """), logger: self.logger).collect()
            func describe(_ rows: [PostgresRow]) throws -> [String] {
                try rows.map {
                    let (id, badge, missing) = try $0.decode((Int64, String?, Bool).self)
                    return "\(id):\(badge ?? "NULL"):\(missing)"
                }
            }
            XCTAssertEqual(try describe(actual), try describe(expected))
            XCTAssertEqual(try describe(actual), ["1:North:false", "2:South:false", "3:NULL:true", "4:NULL:false", "5:Remote:false"])
        }
    }

    private func sendJoinFixture(_ method: HTTPMethod, _ path: String, body: some Content,
                                 app: Application, headers: HTTPHeaders) async throws -> XCTHTTPResponse {
        try await app.sendRequest(method, path, headers: headers) { request async throws in try request.content.encode(body) }
    }

    private func joinApproval(_ candidate: VerifiedJoin) -> JoinFixtureApproval {
        .init(path: candidate.path, direction: candidate.direction, relationship: candidate.relationship, joinType: .left,
              baseGrain: "One row per visit", evidenceRevision: candidate.evidenceRevision)
    }

    private func joinPublication(_ pathID: String, field: String, revision: String? = nil) -> PublishFixture {
        .init(definition: .init(label: "Visits with locations", grain: "One row per visit", fields: [],
            measures: [.init(measureId: "row-count", label: "Visit count", unit: "visits", currencyFieldId: nil,
                             normalizedCurrency: nil, weightedRatio: nil, percentOfTotal: nil, format: nil, decimalScale: nil)],
            inputs: [], dateBuckets: nil, joinPaths: [.init(pathId: pathID, joinType: .left,
                                                          fields: [.init(column: field, label: "Location badge")])]),
            expectedRevision: revision)
    }

    private struct PublishFixture: Content {
        let definition: CuratedDatasetDraft
        var expectedRevision: String? = nil
    }

    private func checkPostgresPublication(_ app: Application, workspace: FixtureWorkspace, profiles: WorkspaceConnectionProfiles,
                                          fixture: Fixture, admin: HTTPHeaders, analyst: HTTPHeaders, restricted: HTTPHeaders) async throws {
        let source = DatasetSourceName(schema: "rf63_sales", name: "curated_orders")
        let discovered = try await datasetPage(app, headers: analyst)
        let summary = try XCTUnwrap(discovered.datasets.first { $0.source == source && $0.kind == "discovered" })
        let sourceID = try XCTUnwrap(PostgresDatasetID(summary.id)?.sourceID)
        let curated = PostgresDatasetID(kind: .curated, sourceID: sourceID, name: source).value
        let path = "/api/v1/workspaces/\(workspace.rawValue)/dataset-definitions/\(summary.id)"
        let detailPath = "/api/v1/datasets/\(curated)"
        let date = DiscoveredDatasetID.encode("Order Date")
        let quantity = DiscoveredDatasetID.encode("quantity")
        let amount = DiscoveredDatasetID.encode("amount")
        let currency = DiscoveredDatasetID.encode("currency_code")
        let draft = try JSONDecoder().decode(CuratedDatasetDraft.self, from: Data("""
            {"label":"Shared orders","grain":"One row per order",
             "fields":[{"fieldId":"field.\(date)","label":"Order received"}],
             "measures":[{"measureId":"row-count","label":"Orders","unit":"orders"},
                         {"measureId":"sum.\(quantity)","label":"Units sold","unit":"units"},
                         {"measureId":"sum.\(amount)","label":"Sales value","unit":"currency","currencyFieldId":"field.\(currency)"}],
             "inputs":[{"fieldId":"field.\(date)","label":"Order period","required":true,"kind":"range"}]}
            """.utf8))
        let proposal = PublishFixture(definition: draft)
        func put(_ proposal: PublishFixture, headers: HTTPHeaders) async throws -> XCTHTTPResponse {
            try await app.sendRequest(.PUT, path, headers: headers) { request async throws in try request.content.encode(proposal) }
        }

        let denied = try await put(proposal, headers: analyst)
        XCTAssertEqual(try denied.content.decode(APIErrorBody.self).code, "dataset_publication_forbidden")
        var noCSRF = admin
        noCSRF.remove(name: "X-CSRF-Token")
        let deniedCSRF = try await put(proposal, headers: noCSRF)
        XCTAssertEqual(try deniedCSRF.content.decode(APIErrorBody.self).code, "csrf_invalid")
        let empty = try await app.sendRequest(.GET, path, headers: admin)
        XCTAssertEqual(empty.status, .ok)
        XCTAssertThrowsError(try empty.content.get(CuratedDatasetRecord.self, at: "published"))

        let published = try await put(proposal, headers: admin)
        XCTAssertEqual(published.status, .ok)
        let saved = try published.content.decode(CuratedDatasetRecord.self)
        let loaded = try await app.sendRequest(.GET, path, headers: admin)
        XCTAssertEqual(try loaded.content.get(String.self, at: "published", "revision"), saved.revision)
        let competing = try await put(proposal, headers: admin)
        XCTAssertEqual(competing.status, .conflict)
        XCTAssertEqual(try competing.content.decode(APIErrorBody.self).code, "dataset_revision_changed")

        let page = try await datasetPage(app, headers: analyst)
        XCTAssertEqual(page.datasets.first { $0.id == curated }?.label, draft.label)
        let detail = try await app.sendRequest(.GET, detailPath, headers: analyst)
        XCTAssertEqual(detail.status, .ok)
        XCTAssertEqual(try detail.content.get(String.self, at: "kind"), "curated")
        XCTAssertEqual(try detail.content.get(String.self, at: "grain"), draft.grain)
        XCTAssertEqual(try detail.content.get(Bool.self, at: "metadataOnly"), false)
        let fields = try detail.content.get([PublishedField].self, at: "fields")
        XCTAssertEqual(fields.first { $0.id == "field." + date }?.label, "Order received")
        XCTAssertEqual(fields.first { $0.id == "field." + date }?.sourceColumn?.name, "Order Date")
        XCTAssertFalse(fields.contains { $0.sourceColumn?.name == "private_note" })
        XCTAssertEqual(try detail.content.get(String.self, at: "measures", 1, "label"), "Units sold")
        XCTAssertEqual(try detail.content.get(String.self, at: "measures", 2, "currencyFieldId"), "field." + currency)
        XCTAssertEqual(try detail.content.get(Int.self, at: "measures", 2, "decimalScale"), 2)
        XCTAssertEqual(try detail.content.get(String.self, at: "inputs", 0, "id"), "input." + date)
        XCTAssertEqual(try detail.content.get(String.self, at: "inputs", 0, "kind"), "range")
        XCTAssertEqual(try detail.content.get(Bool.self, at: "inputs", 0, "required"), true)
        let outOfScope = try await app.sendRequest(.GET, detailPath, headers: restricted)
        XCTAssertEqual(outOfScope.status, .notFound)
        try await checkCuratedInput(app, analyst: analyst, datasetID: curated, date: date)
        try await checkPublishedCalculations(app, workspace: workspace, sourceID: sourceID, fixture: fixture,
                                             admin: admin, analyst: analyst)
        try await checkPostgresCalendar(app, workspace: workspace, sourceID: sourceID, admin: admin, analyst: analyst)
        try await checkPostgresSearchAndSample(app, sourceID: sourceID, analyst: analyst)

        let boundProfile = try profiles.activeConnectionProfile(for: workspace.id)
        var alternate = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(boundProfile)) as? [String: Any])
        alternate["host"] = "127.0.0.1"
        let otherProfile = try JSONDecoder().decode(WorkspaceConnectionProfile.self, from: JSONSerialization.data(withJSONObject: alternate))
        try await activate(otherProfile, in: workspace, app: app, headers: admin)
        let otherPage = try await datasetPage(app, headers: analyst)
        XCTAssertEqual(otherPage.datasets.filter { $0.source == source }.map(\.kind), ["discovered"])
        let inactive = try await app.sendRequest(.GET, detailPath, headers: analyst)
        XCTAssertEqual(try inactive.content.decode(APIErrorBody.self).code, "dataset_source_inactive")
        try await activate(boundProfile, in: workspace, app: app, headers: admin)
        let restored = try await app.sendRequest(.GET, detailPath, headers: analyst)
        XCTAssertEqual(restored.status, .ok)

        try fixture.adminSQL("REVOKE SELECT (public_note) ON rf63_sales.curated_orders FROM rowframe_query")
        let unrelated = try await app.sendRequest(.GET, detailPath, headers: analyst)
        XCTAssertEqual(unrelated.status, .ok)
        XCTAssertFalse(try unrelated.content.get([PublishedField].self, at: "fields").contains { $0.sourceColumn?.name == "public_note" })
        try fixture.adminSQL("REVOKE SELECT (currency_code) ON rf63_sales.curated_orders FROM rowframe_query")
        let narrowed = try await app.sendRequest(.GET, detailPath, headers: analyst)
        XCTAssertEqual(narrowed.status, .unprocessableEntity)
        XCTAssertEqual(try narrowed.content.decode(APIErrorBody.self).code, "dataset_definition_changed")
        let deniedMeasure = try await put(.init(definition: draft, expectedRevision: saved.revision), headers: admin)
        XCTAssertEqual(try deniedMeasure.content.decode(APIErrorBody.self).code, "invalid_dataset_definition")
        try fixture.adminSQL("GRANT SELECT (currency_code) ON rf63_sales.curated_orders TO rowframe_query")
        let restoredGrant = try await app.sendRequest(.GET, detailPath, headers: analyst)
        XCTAssertEqual(restoredGrant.status, .ok)

        // The same field ID and measure still validate against bigint, but the stored PostgreSQL binding changed.
        try fixture.adminSQL("ALTER TABLE rf63_sales.curated_orders ALTER COLUMN quantity TYPE BIGINT")
        let retyped = try await app.sendRequest(.GET, detailPath, headers: analyst)
        XCTAssertEqual(try retyped.content.decode(APIErrorBody.self).code, "dataset_definition_changed")
        let repaired = try await put(.init(definition: draft, expectedRevision: saved.revision), headers: admin)
        XCTAssertEqual(repaired.status, .ok)
        XCTAssertNotEqual(try repaired.content.decode(CuratedDatasetRecord.self).revision, saved.revision)
        let repairedDetail = try await app.sendRequest(.GET, detailPath, headers: analyst)
        XCTAssertEqual(repairedDetail.status, .ok)
    }

    private func checkPublishedCalculations(_ app: Application, workspace: FixtureWorkspace, sourceID: String,
                                            fixture: Fixture, admin: HTTPHeaders, analyst: HTTPHeaders) async throws {
        let source = DatasetSourceName(schema: "rf63_sales", name: "measure_checks")
        let discovered = PostgresDatasetID(kind: .discovered, sourceID: sourceID, name: source).value
        let curated = PostgresDatasetID(kind: .curated, sourceID: sourceID, name: source).value
        let amount = DiscoveredDatasetID.encode("amount")
        let area = DiscoveredDatasetID.encode("area")
        let currency = DiscoveredDatasetID.encode("currency_code")
        let numerator = DiscoveredDatasetID.encode("numerator")
        let denominator = DiscoveredDatasetID.encode("denominator")
        let sourceMeasures = ["sum", "min", "max", "average"].map { """
            {"measureId":"\($0).\(amount)","label":"\($0) amount","unit":"currency"}
            """ }.joined(separator: ",")
        let draft = try JSONDecoder().decode(CuratedDatasetDraft.self, from: Data("""
            {"label":"Exact measures","grain":"One row per reading","fields":[],
             "measures":[
                {"measureId":"percent.amount-share","label":"Amount share","unit":"%","format":"percentage","decimalScale":6,
                  "percentOfTotal":{"baseMeasureId":"sum.\(amount)","denominator":"grandTotal"}},
                {"measureId":"ratio.score","label":"Score","unit":"%","format":"percentage","decimalScale":3,
                  "weightedRatio":{"numeratorFieldId":"field.\(numerator)","denominatorFieldId":"field.\(denominator)",
                                   "eligibleRows":"pairedNonNull","rounding":"halfAwayFromZero","zeroDenominator":"null"}},
                {"measureId":"row-count","label":"Readings","unit":"rows"},
                {"measureId":"distinctCount.\(area)","label":"Areas","unit":"areas"},
                \(sourceMeasures)
             ],
             "inputs":[{"fieldId":"field.\(area)","label":"Area","required":true},
                       {"fieldId":"field.\(currency)","label":"Original currency","required":false}]}
            """.utf8))
        let published = try await sendJoinFixture(.PUT, "/api/v1/workspaces/\(workspace.rawValue)/dataset-definitions/\(discovered)",
                                                   body: PublishFixture(definition: draft), app: app, headers: admin)
        XCTAssertEqual(published.status, .ok)
        let selected = ["ratio.score", "min.\(amount)", "max.\(amount)", "average.\(amount)", "sum.\(amount)",
                        "distinctCount.\(area)", "row-count", "percent.amount-share"]
        func run(_ selector: String, currencyCode: String? = nil, ids: [String]? = nil) async throws -> PivotJobStatus {
            let measureIDs = String(decoding: try JSONEncoder().encode(ids ?? selected), as: UTF8.self)
            let dollars = currencyCode.map { #",{"inputId":"input.\#(currency)","value":{"type":"text","value":"\#($0)"}}"# } ?? ""
            let receipt = try await postJSON("""
                {"datasetId":"\(curated)","rows":[],"columns":[],"measures":\(measureIDs),"filters":[],
                 "inputs":[{"inputId":"input.\(area)","value":{"type":"text","value":"\(selector)"}}\(dollars)]}
                """, to: "/api/v1/pivots", app: app, headers: analyst)
            XCTAssertEqual(receipt.status, .accepted)
            return try await completedPivot(receipt.content.decode(PivotJobStatus.self).queryId, app: app, headers: analyst)
        }
        for selector in ["sales", "mixed", "unknown", "malformed"] {
            let failed = try await run(selector, ids: ["percent.amount-share"])
            XCTAssertEqual(failed.error?.code, "currency_scope_required")
            XCTAssertNil(failed.result)
        }

        let accepted = try await run("sales", currencyCode: "USD")
        let result = try XCTUnwrap(accepted.result)
        let database = try fixture.connection()
        let reference = try await database.withReadOnlyTransaction(on: loop) { connection in
            let json = try await self.scalar("""
                SELECT jsonb_build_array(round(1::numeric / 6, 3)::text, min(amount)::text, max(amount)::text,
                           round(sum(amount) * 0.5, 24)::text, sum(amount)::text, '1', count(*)::text, '1.000000')::text
                FROM rf63_sales.measure_checks WHERE area = 'sales' AND currency_code = 'USD'
                """, as: String.self, on: connection)
            return try JSONDecoder().decode([String?].self, from: Data(json.utf8))
        }
        XCTAssertEqual(result.cells.first?.values.map { $0?.value }, reference)
        XCTAssertEqual(result.measures.map(\.currencyCode), [nil, "USD", "USD", "USD", "USD", nil, nil, nil])
        let onlyShare = try await run("rounding", ids: ["percent.amount-share", "ratio.score"])
        XCTAssertEqual(onlyShare.result?.cells.first?.values.map { $0?.value }, ["1.000000", "-1.235"])
        // This quotient is just below 1.2345. Rounding an already rounded SQL division could produce 1.235.
        let nearTie = try await run("near-tie", ids: ["ratio.score"])
        XCTAssertEqual((nearTie.result?.cells.first?.values.first ?? nil)?.value, "1.234")
        let allNull = try await run("zero")
        XCTAssertEqual(allNull.result?.cells.first?.values.map { $0?.value }, [nil, nil, nil, nil, nil, "1", "1", nil])
        XCTAssertEqual(allNull.result?.measures[1].currencyCode, "USD")
        let empty = try await run("empty")
        XCTAssertEqual(empty.result?.cells.first?.values.map { $0?.value }, [nil, nil, nil, nil, nil, "0", "0", nil])
        XCTAssertNil(empty.result?.measures[1].currencyCode)
    }

    func testPostgresCurrencyGuardUsesOnlyRowsInEachAnalystScope() async throws {
        let fixture = try Fixture()
        let database = try fixture.connection()
        let workspace = FixtureWorkspace.development
        let source = DatasetSourceName(schema: "rf63_sales", name: "measure_checks")
        let customer = FieldID("customer")
        let amount = FieldID("amount")
        let area = FieldID("area")
        let currency = FieldID("currency")
        let available = Set([customer, amount, area, currency])
        let measure = DatasetBinding.numericMeasure("sum-amount", label: "Amount", aggregation: .sum(amount), operand: .decimal,
                                                    scale: 20, currency: .scoped(currency))
        let catalog = DatasetDefinition(id: DatasetID("scoped-check"), label: "Scoped currency", grain: "One row per reading",
            fields: [
                .init(id: customer, label: "Customer", valueType: .integer, allowedPlacements: [.rows]),
                .init(id: amount, label: "Amount", valueType: .decimal, allowedPlacements: [.filters]),
                .init(id: area, label: "Area", valueType: .text, allowedPlacements: [.filters]),
                .init(id: currency, label: "Currency", valueType: .text, allowedPlacements: [.filters]),
            ], measures: [measure])
        let published = DatasetBinding(definition: catalog, revision: "1", viewName: source.name,
            fields: [customer: .integer(column: "customer_number", unsigned: true)], inputs: [:],
            rowPolicy: .customers(customer), fieldGrants: [.broadAnalyst: available, .restrictedAnalyst: available],
            schema: source.schema, baseMeasureFields: available)
        let queries = PostgresWorkspaceQuery(database: database, source: source, fields: [
            customer: .scalar("customer_number", .integer), amount: .scalar("amount", .decimal),
            area: .scalar("area", .text), currency: .scalar("currency_code", .text),
        ])

        for (account, sqlScope) in [(FixtureAccount.analyst, "TRUE"), (.restricted, "customer_number IN (124, 141)")] {
            let identity = OIDCIdentity(issuer: workspace.provider.issuer, subject: account.rawValue)
            let access = try XCTUnwrap(workspace.access(for: identity))
            let permissions = try WorkspaceRowPolicy(file: nil, memberships: nil).permissions(for: access, dataset: published,
                                                                                              sourceRevision: "test")
            let dataset = AuthorizedDataset(catalog: catalog, published: published, source: .init(name: source, queries: queries),
                                            permissions: permissions)
            for code in ["sales", "mixed", "unknown", "malformed", "empty"] {
                let expected = try await database.withReadOnlyTransaction(on: loop) { connection in
                    let rows = try await connection.query(PostgresQuery(unsafeSQL: """
                        SELECT count(*), count(currency_code), count(DISTINCT currency_code), min(currency_code), sum(amount)::text
                        FROM rf63_sales.measure_checks WHERE \(sqlScope) AND area = '\(code)'
                        """), logger: self.logger).collect()
                    return try XCTUnwrap(rows.first).decode((Int64, Int64, Int64, String?, String?).self)
                }
                let definition = PivotDefinition(datasetID: catalog.id, rows: [], columns: [], measures: [measure.id],
                    filters: [.init(fieldID: area, predicate: .equals(.text(code)))])
                let plan = try queries.pivot(definition, dataset: dataset)
                let read = try plan.prepareRead()
                let valid = expected.0 == 0 || (expected.0 == expected.1 && expected.2 == 1 && expected.3.map(MeasureCurrency.isCode) == true)
                do {
                    let result = try await read(DatasetReadControl(), loop, logger).result
                    XCTAssertTrue(valid)
                    XCTAssertEqual(result.measures.first?.currencyCode, expected.3)
                    XCTAssertEqual((result.cells.first?.values.first ?? nil)?.value, expected.4)
                } catch DatasetReadFailure.currencyScopeRequired {
                    XCTAssertFalse(valid)
                }
            }
        }
    }

    private func postJSON(_ json: String, to path: String, app: Application, headers: HTTPHeaders) async throws -> XCTHTTPResponse {
        try await app.sendRequest(.POST, path, headers: headers, body: ByteBuffer(bytes: Data(json.utf8))) { request async throws in
            request.headers.contentType = .json
        }
    }

    private func checkPostgresCalendar(_ app: Application, workspace: FixtureWorkspace, sourceID: String,
                                       admin: HTTPHeaders, analyst: HTTPHeaders) async throws {
        let source = DatasetSourceName(schema: "rf63_sales", name: "calendar_events")
        let discovered = PostgresDatasetID(kind: .discovered, sourceID: sourceID, name: source).value
        let curated = PostgresDatasetID(kind: .curated, sourceID: sourceID, name: source).value
        let response = try await app.sendRequest(.GET, "/api/v1/datasets/\(discovered)", headers: analyst)
        let discoveredFields = try response.content.get([CalendarField].self, at: "fields")
        XCTAssertEqual(discoveredFields.first { $0.dateBucket?.sourceColumn == "event_at" }?.dateBucket?.timeZone, "UTC")
        let draft = try JSONDecoder().decode(CuratedDatasetDraft.self, from: Data("""
            {"label":"Event calendar","grain":"One row per event","fields":[],"inputs":[],
             "measures":[{"measureId":"row-count","label":"Events","unit":"events"}],
             "dateBuckets":{"calendar":"gregorian","timeZone":"America/New_York","fiscalYearStartMonth":4}}
            """.utf8))
        let published = try await sendJoinFixture(.PUT, "/api/v1/workspaces/\(workspace.rawValue)/dataset-definitions/\(discovered)",
                                                  body: PublishFixture(definition: draft), app: app, headers: admin)
        XCTAssertEqual(published.status, .ok)
        let result = try await app.sendRequest(.GET, "/api/v1/datasets/\(curated)", headers: analyst)
        let fields = try result.content.get([CalendarField].self, at: "fields")
        let fixtures: [(String, DateBucketSourceType, String?)] = [
            ("business_date", .date, nil), ("wall_at", .timestamp, "America/New_York"),
            ("event_at", .timestamptz, "America/New_York"),
        ]
        let monthCounts = ["2024-02-01": "2024-02:1", "2024-03-01": "2024-03:4", "2024-04-01": "2024-04:1",
                           "2024-11-01": "2024-11:3", "2024-12-01": "2024-12:1", "null": "NULL:1"]
        let quarterCounts = ["2024-01-01": "FY2024 Q4:5", "2024-04-01": "FY2025 Q1:1", "2024-10-01": "FY2025 Q3:4", "null": "NULL:1"]
        let fiscalYearCounts = ["2023-04-01": "FY2024:5", "2024-04-01": "FY2025:5", "null": "NULL:1"]
        for (column, type, timeZone) in fixtures {
            for (period, expected) in [(DateBucketPeriod.month, monthCounts), (.fiscalQuarter, quarterCounts), (.fiscalYear, fiscalYearCounts)] {
                let field = try XCTUnwrap(fields.first { $0.dateBucket?.sourceColumn == column && $0.dateBucket?.period == period })
                XCTAssertEqual(field.dateBucket?.sourceType, type)
                XCTAssertEqual(field.dateBucket?.timeZone, timeZone)
                XCTAssertEqual(field.dateBucket?.fiscalYearStartMonth, period.isFiscal ? 4 : nil)
                let request = PivotRequest(datasetId: curated, rows: [field.id], columns: [], measures: ["row-count"], filters: [], inputs: [])
                let accepted = try await sendJoinFixture(.POST, "/api/v1/pivots", body: request, app: app, headers: analyst)
                let job = try await completedPivot(accepted.content.decode(PivotJobStatus.self).queryId, app: app, headers: analyst)
                let pivot = try XCTUnwrap(job.result)
                let counts = try pivot.cells.map { cell -> (String, String) in
                    let member = try XCTUnwrap(pivot.rows[cell.row].members.first)
                    let count = try XCTUnwrap(cell.values.first ?? nil)
                    return (member.memberId ?? "null", "\(member.label):\(count.value)")
                }
                XCTAssertEqual(Dictionary(uniqueKeysWithValues: counts), expected)
            }
        }
        let quarter = try XCTUnwrap(fields.first { $0.dateBucket?.sourceColumn == "event_at" && $0.dateBucket?.period == .fiscalQuarter })
        let choices = try await postJSON("""
            {"q":"FY2025 Q1","inputs":[]}
            """, to: "/api/v1/datasets/\(curated)/fields/\(quarter.id)/members", app: app, headers: analyst)
        XCTAssertEqual(choices.status, .ok)
        let selected = try XCTUnwrap(choices.content.decode(MemberPage.self).members.first)
        XCTAssertEqual(selected.id, "2024-04-01")
        XCTAssertEqual(selected.value?.scalar, .member(MemberID("2024-04-01")))
        let filtered = try await postJSON("""
            {"datasetId":"\(curated)","rows":[],"columns":[],"measures":["row-count"],"inputs":[],
             "filters":[{"fieldId":"\(quarter.id)","operator":"oneOf","values":[
                 {"type":"member","value":"\(selected.id)"},{"type":"member","value":"null"}]}]}
            """, to: "/api/v1/pivots", app: app, headers: analyst)
        let job = try await completedPivot(filtered.content.decode(PivotJobStatus.self).queryId, app: app, headers: analyst)
        XCTAssertEqual((job.result?.cells.first?.values.first ?? nil)?.value, "2")
    }

    private struct CalendarField: Decodable {
        let id: String
        let dateBucket: DateBucketMetadata?
    }

    private func checkPostgresSearchAndSample(_ app: Application, sourceID: String, analyst: HTTPHeaders) async throws {
        func id(_ table: String) -> String {
            PostgresDatasetID(kind: .discovered, sourceID: sourceID, name: .init(schema: "rf63_sales", name: table)).value
        }
        let sample = try await postJSON("""
            {"fieldIds":["field.\(DiscoveredDatasetID.encode("sample_id"))"],"inputs":[]}
            """, to: "/api/v1/datasets/\(id("profile_sample"))/field-profile", app: app, headers: analyst)
        let profile = try sample.content.decode(FieldProfileResponse.self)
        XCTAssertEqual(profile.sampleSize, 1_000)
        XCTAssertEqual(profile.fields?.first?.sampledDistinctCount, 1_000)

        let path = "/api/v1/datasets/\(id("search_sample"))/fields/field.\(DiscoveredDatasetID.encode("choice"))/members"
        let first = try await app.sendRequest(.GET, path + "?limit=1", headers: analyst)
        let nullPage = try first.content.decode(MemberPage.self)
        XCTAssertEqual(nullPage.members.map(\.id), ["null"])
        let cursor = try XCTUnwrap(nullPage.nextCursor)
        let blankQuery = [URLQueryItem(name: "limit", value: "1"), URLQueryItem(name: "cursor", value: cursor)].query
        let blank = try await app.sendRequest(.GET, path + "?" + blankQuery, headers: analyst)
        XCTAssertEqual(try blank.content.decode(MemberPage.self).members.map(\.label), [""])
        for (needle, count) in [("CAFÉ", 2), ("STRASSE", 1)] {
            let query = URLQueryItem(name: "q", value: needle).query
            let response = try await app.sendRequest(.GET, path + "?" + query, headers: analyst)
            let matches = try response.content.decode(MemberPage.self).members
            XCTAssertEqual(matches.count, count)
            XCTAssertEqual(Set(matches.map(\.id)).count, count)
        }
        let longPage = try await app.sendRequest(.GET, path + "?q=zzz&limit=1", headers: analyst)
        let firstLong = try longPage.content.decode(MemberPage.self)
        XCTAssertEqual(firstLong.members.first?.label.count, 4096)
        let longCursor = try XCTUnwrap(firstLong.nextCursor)
        let nextQuery = [URLQueryItem(name: "q", value: "zzz"), URLQueryItem(name: "cursor", value: longCursor)].query
        let nextPage = try await app.sendRequest(.GET, path + "?" + nextQuery, headers: analyst)
        XCTAssertEqual(try nextPage.content.decode(MemberPage.self).members.first?.label.count, 4097)
    }

    private struct PublishedField: Decodable {
        let id: String
        let label: String
        let sourceColumn: DatasetSourceColumn?
    }

    private func checkCuratedInput(_ app: Application, analyst: HTTPHeaders, datasetID: String, date: String) async throws {
        func pivot(inputs: String) async throws -> XCTHTTPResponse {
            let amount = DiscoveredDatasetID.encode("amount")
            let definition = Data("""
                {"datasetId":"\(datasetID)","rows":[],"columns":[],"measures":["row-count","sum.\(amount)"],"filters":[],"inputs":\(inputs)}
                """.utf8)
            return try await app.sendRequest(.POST, "/api/v1/pivots",
                headers: analyst, body: ByteBuffer(bytes: definition)) { request async throws in
                request.headers.contentType = .json
            }
        }
        let missingResponse = try await pivot(inputs: "[]")
        XCTAssertEqual(missingResponse.status, .unprocessableEntity)
        let missing = try missingResponse.content.decode(APIErrorBody.self)
        XCTAssertEqual(missing.code, "invalid_pivot")
        XCTAssertEqual(missing.details?.first?.path, "/inputs")
        XCTAssertTrue(missing.message.contains("Order period"))
        let supplied = try await pivot(inputs: """
            [{"inputId":"input.\(date)","lower":{"type":"date","value":"2024-02-12"},"upper":{"type":"date","value":"2024-02-12"}}]
            """)
        XCTAssertEqual(supplied.status, .accepted)
        let job = try await completedPivot(supplied.content.decode(PivotJobStatus.self).queryId, app: app, headers: analyst)
        let result = try XCTUnwrap(job.result)
        XCTAssertEqual(result.cells.first?.values.map { $0?.value }, ["1", "299.90"])
        XCTAssertEqual(result.measures.last?.currencyCode, "USD")
    }

    func testMySQLAndPostgresReportsShareMySQLStoreAcrossWorkspaces() async throws {
        try await verifyMixedReportStore(engine: nil)
    }

    func testMySQLAndPostgresReportsSharePostgresStoreAcrossWorkspaces() async throws {
        try await verifyMixedReportStore(engine: .postgresql)
    }

    private func verifyMixedReportStore(engine: ConnectionEngine?) async throws {
        let fixture = try Fixture()
        guard ProcessInfo.processInfo.environment["ROWFRAME_TEST_MIXED_ENGINES"] == "1" else {
            throw XCTSkip("Run Database/check-workspace-workflow.sh --postgres-driver.")
        }
        let store = try XCTUnwrap(ReportStoreConfiguration.open(engine: engine?.rawValue))
        XCTAssertEqual(store is PostgresReportStore, engine == .postgresql)
        let mysqlWorkspace = FixtureWorkspace.development
        let postgresWorkspace = FixtureWorkspace.test
        let profiles = try fixture.savedPostgresProfile(for: postgresWorkspace)
        let configured = try profiles.activeConnectionProfile(for: postgresWorkspace.id)
        guard case .mysql = try profiles.activeConnectionProfile(for: mysqlWorkspace.id),
              case .postgresql = configured else { return XCTFail("Expected two simultaneously active reporting engines.") }

        let datasets = WorkspaceDatasets(rowPolicy: .init(file: nil, memberships: nil), profiles: profiles)
        let pivots = PivotRoutes(datasets: datasets)
        let origin = "https://rowframe.test"
        let workspaces = [mysqlWorkspace, postgresWorkspace]
        let providers = Dictionary(uniqueKeysWithValues: workspaces.map { workspace in
            (workspace.id, BrowserOIDC(provider: workspace.provider, redirectURI: origin + "/auth/callback", clientSecret: "unused"))
        })
        let authentication = BrowserAuthentication(origin: origin, providers: providers, workspaces: workspaces.map(\.summary),
                                                   memberships: nil)
        let sessions = BrowserSessions(jobs: pivots.jobs, lifetime: 60, authentication: authentication)
        func headers(_ workspace: FixtureWorkspace, _ account: FixtureAccount = .analyst) async -> HTTPHeaders {
            let identity = OIDCIdentity(issuer: workspace.provider.issuer, subject: account.rawValue)
            let session = await sessions.startSession(identity: identity, workspace: workspace.id, replacing: nil)
            return ["Cookie": "\(AuthCookie.session)=\(session.id)", "Origin": origin, "X-CSRF-Token": session.csrfToken]
        }

        let app = try await Application.make(.testing)
        do {
            let routes = app.grouped("api", "v1").grouped(PrivateAPIResponses(), RequireBrowserSession(sessions: sessions),
                                                         RequireCSRF(origin: origin))
            DatasetRoutes(datasets: datasets).register(on: routes)
            pivots.register(on: routes)
            ReportRoutes(pivots: pivots, store: store).register(on: routes)

            let mysql = await headers(mysqlWorkspace)
            let postgres = await headers(postgresWorkspace)
            let mysqlPage = try await datasetPage(app, headers: mysql)
            XCTAssertTrue(mysqlPage.datasets.contains { $0.id == "order-details" })
            XCTAssertTrue(mysqlPage.datasets.contains { $0.id == "orders" })
            let pgPage = try await datasetPage(app, headers: postgres)
            let pgDataset = try XCTUnwrap(pgPage.datasets.first { PostgresDatasetID($0.id)?.kind == .published }?.id)
            let mysqlDefinition = try sharedStoreDefinition(dataset: "order-details", postgres: false)
            let pgDefinition = try sharedStoreDefinition(dataset: pgDataset, postgres: true)

            let initial = try await runAndSaveMixedReports(app, fixture: fixture, mysql: mysql, postgres: postgres,
                                                           mysqlDefinition: mysqlDefinition, pgDefinition: pgDefinition)
            try await assertStoredMixedReports(fixture, initial: initial, engine: engine)
            if engine == nil { try await assertReportCredentialsAreSeparated(fixture) }

            let reopenedMySQL = await headers(mysqlWorkspace)
            let reopenedPostgres = await headers(postgresWorkspace)
            try await assertMixedReportAccess(app, report: initial.mysql, headers: reopenedMySQL,
                                              otherWorkspace: reopenedPostgres, otherOwner: headers(mysqlWorkspace, .peer))
            try await assertMixedReportAccess(app, report: initial.postgres, headers: reopenedPostgres,
                                              otherWorkspace: reopenedMySQL, otherOwner: headers(postgresWorkspace, .testAdmin))

            try await refreshAfterFixtureChanges(app, fixture: fixture, mysql: reopenedMySQL, postgres: reopenedPostgres, initial: initial)
            try await assertStoredMixedReports(fixture, initial: initial, engine: engine)
            try await assertReportEdits(app, store: store, report: initial.mysql, workspace: mysqlWorkspace, headers: reopenedMySQL)
            try await assertReportEdits(app, store: store, report: initial.postgres, workspace: postgresWorkspace, headers: reopenedPostgres)
            XCTAssertEqual(try profiles.activeConnectionProfile(for: postgresWorkspace.id), configured)
            try await app.asyncShutdown()
        } catch {
            try? await app.asyncShutdown()
            throw error
        }
    }

    private struct MixedReportGroup: Hashable, Decodable {
        let rowLevel: Int
        let columnLevel: Int
        let customer: String?
        let dimension: String?
        let amount: String?
        let count: String
    }

    private struct MixedSavedReports {
        let mysql: SavedReport
        let postgres: SavedReport
        let mysqlGroups: Set<MixedReportGroup>
        let postgresGroups: Set<MixedReportGroup>
    }

    private func sharedStoreDefinition(dataset: String, postgres: Bool) throws -> ReportDefinition {
        let column = postgres ? "sales-channel" : "product-line"
        let reportInput = postgres ? """
            [{"inputId":"order-period","lower":{"type":"date","value":"2024-02-12"},
                                      "upper":{"type":"date","value":"2024-02-12"}}]
            """ : "[]"
        let dateFilter = postgres ? "" : """
            ,{"fieldId":"order-date","operator":"equals","value":{"type":"date","value":"2024-02-12"}}
            """
        let pivot = try JSONDecoder().decode(PivotRequest.self, from: Data("""
            {"datasetId":"\(dataset)","rows":["customer"],"columns":["\(column)"],
             "measures":["sum-line-amount","row-count"],"inputs":\(reportInput),
             "filters":[{"fieldId":"customer","operator":"equals","value":{"type":"member","value":"124"}}\(dateFilter)]}
            """.utf8))
        return .init(formatVersion: 2, pivot: pivot, display: .init(memberLabels: .both, measureAxis: .rows, excludeZeros: true),
                     layout: .init(levels: [.init(fieldId: column, direction: .desc, measureId: "sum-line-amount", subtotal: false)],
                                   showRowTotals: true, showColumnTotals: false, showGrandTotal: true))
    }

    private func runAndSaveMixedReports(_ app: Application, fixture: Fixture, mysql: HTTPHeaders, postgres: HTTPHeaders,
                                         mysqlDefinition: ReportDefinition, pgDefinition: ReportDefinition) async throws -> MixedSavedReports {
        func start(_ definition: ReportDefinition, _ headers: HTTPHeaders) async throws -> String {
            let response = try await sendJoinFixture(.POST, "/api/v1/pivots", body: definition.pivot, app: app, headers: headers)
            XCTAssertEqual(response.status, .accepted)
            return try response.content.decode(PivotJobStatus.self).queryId
        }
        func save(_ definition: ReportDefinition, _ headers: HTTPHeaders) async throws -> SavedReport {
            let request = SaveReportRequest(name: "February sales", definition: definition)
            let response = try await sendJoinFixture(.POST, "/api/v1/reports", body: request, app: app, headers: headers)
            XCTAssertEqual(response.status, .created)
            let saved = try response.content.decode(SavedReport.self)
            XCTAssertEqual(response.headers.first(name: "ETag"), saved.entityTag)
            XCTAssertEqual(try encodedReport(saved.definition), try encodedReport(definition))
            return saved
        }
        let mysqlID = try await start(mysqlDefinition, mysql)
        let pgID = try await start(pgDefinition, postgres)
        let mysqlJob = try await completedPivot(mysqlID, app: app, headers: mysql)
        let pgJob = try await completedPivot(pgID, app: app, headers: postgres)
        let mysqlExpected = try mysqlReportGroups(fixture)
        let pgExpected = try await postgresReportGroups(fixture)
        try assertMixedReportResult(mysqlJob, matches: mysqlExpected)
        try assertMixedReportResult(pgJob, matches: pgExpected)
        let mysqlReport = try await save(mysqlDefinition, mysql)
        let pgReport = try await save(pgDefinition, postgres)
        XCTAssertNotEqual(mysqlReport.id, pgReport.id)
        return .init(mysql: mysqlReport, postgres: pgReport, mysqlGroups: Set(mysqlExpected), postgresGroups: Set(pgExpected))
    }

    private func assertMixedReportAccess(_ app: Application, report: SavedReport, headers: HTTPHeaders,
                                         otherWorkspace: HTTPHeaders, otherOwner: HTTPHeaders) async throws {
        let path = "/api/v1/reports/\(report.id)"
        let response = try await app.sendRequest(.GET, path, headers: headers)
        XCTAssertEqual(response.status, .ok)
        XCTAssertEqual(response.headers.first(name: "ETag"), report.entityTag)
        let reopened = try response.content.decode(SavedReport.self)
        XCTAssertEqual(reopened.id, report.id)
        XCTAssertEqual(try encodedReport(reopened.definition), try encodedReport(report.definition))
        XCTAssertNil(reopened.repairIssues)

        let list = try await app.sendRequest(.GET, "/api/v1/reports", headers: headers)
        XCTAssertEqual(list.status, .ok)
        let summaries = try list.content.decode(ReportList.self).reports
        let entry = try XCTUnwrap(summaries.first { $0.id == report.id })
        XCTAssertEqual(entry.datasetId, report.definition.pivot.datasetId)
        XCTAssertNil(entry.sourceUnavailable)

        for denied in [otherWorkspace, otherOwner] {
            let deniedList = try await app.sendRequest(.GET, "/api/v1/reports", headers: denied)
            XCTAssertEqual(deniedList.status, .ok)
            XCTAssertFalse(try deniedList.content.decode(ReportList.self).reports.contains { $0.id == report.id })
            for (method, path) in [(HTTPMethod.GET, path), (.POST, path + "/refresh")] {
                let unavailable = try await app.sendRequest(method, path, headers: denied)
                XCTAssertEqual(unavailable.status, .notFound)
                XCTAssertEqual(try unavailable.content.decode(APIErrorBody.self).code, "report_not_found")
            }
            var deniedWrite = denied
            deniedWrite.replaceOrAdd(name: "If-Match", value: report.entityTag)
            let deletion = try await app.sendRequest(.DELETE, path, headers: deniedWrite)
            XCTAssertEqual(deletion.status, .notFound)
        }
    }

    private func assertReportEdits(_ app: Application, store: any ReportStore, report: SavedReport,
                                   workspace: FixtureWorkspace, headers: HTTPHeaders) async throws {
        let path = "/api/v1/reports/\(report.id)"
        func matching(_ report: SavedReport) -> HTTPHeaders {
            var requestHeaders = headers
            requestHeaders.replaceOrAdd(name: "If-Match", value: report.entityTag)
            return requestHeaders
        }
        func saved(_ response: XCTHTTPResponse, status: HTTPStatus = .ok) throws -> SavedReport {
            XCTAssertEqual(response.status, status, response.body.getString(at: 0, length: response.body.readableBytes) ?? "")
            let result = try response.content.decode(SavedReport.self)
            XCTAssertEqual(UUID(uuidString: result.id)?.uuidString.lowercased(), result.id)
            XCTAssertNotNil(result.updatedAt.range(of: #"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{6}Z$"#, options: .regularExpression))
            XCTAssertEqual(response.headers.first(name: "ETag"), result.entityTag)
            return result
        }
        let definition = ReportDefinition(formatVersion: 2, pivot: report.definition.pivot,
            display: .init(memberLabels: .id, measureAxis: .columns, excludeZeros: false), layout: report.definition.layout)
        let update = SaveReportRequest(name: "Edited sales", definition: definition)
        let updated = try saved(try await sendJoinFixture(.PUT, path, body: update, app: app, headers: matching(report)))
        XCTAssertEqual(updated.id, report.id)
        XCTAssertEqual(updated.name, update.name)
        XCTAssertGreaterThan(updated.updatedAt, report.updatedAt)
        XCTAssertEqual(try encodedReport(updated.definition), try encodedReport(definition))

        let rename = ReportNameRequest(name: "Renamed sales")
        let renamed = try saved(try await sendJoinFixture(.PATCH, path, body: rename, app: app, headers: matching(updated)))
        XCTAssertEqual(renamed.id, report.id)
        XCTAssertEqual(renamed.name, rename.name)
        XCTAssertGreaterThan(renamed.updatedAt, updated.updatedAt)
        XCTAssertEqual(try encodedReport(renamed.definition), try encodedReport(definition))

        let copyName = ReportNameRequest(name: "Copied sales")
        let copied = try saved(try await sendJoinFixture(.POST, path + "/duplicate", body: copyName, app: app,
                                                         headers: matching(renamed)), status: .created)
        XCTAssertNotEqual(copied.id, report.id)
        XCTAssertEqual(copied.name, copyName.name)
        XCTAssertEqual(try encodedReport(copied.definition), try encodedReport(definition))
        let copyPath = "/api/v1/reports/\(copied.id)"
        let reopened = try saved(try await app.sendRequest(.GET, copyPath, headers: headers))
        XCTAssertEqual(reopened.entityTag, copied.entityTag)
        let deleted = try await app.sendRequest(.DELETE, copyPath, headers: matching(copied))
        XCTAssertEqual(deleted.status, .noContent)
        let absent = try await app.sendRequest(.GET, copyPath, headers: headers)
        XCTAssertEqual(absent.status, .notFound)

        // Both edits use the same snapshot, reaching the store's conditional write even if one commits first.
        let identity = OIDCIdentity(issuer: workspace.provider.issuer, subject: FixtureAccount.analyst.rawValue)
        let owner = ReportOwner(try XCTUnwrap(workspace.access(for: identity)))
        let eventLoop = loop
        @Sendable func compete(_ name: String) async throws -> SavedReport? {
            do {
                return try await store.rename(renamed, name: name, owner: owner, on: eventLoop)
            } catch ReportStoreError.changed {
                return nil
            }
        }
        async let left = compete("Edit from first connection")
        async let right = compete("Edit from second connection")
        let winners = try await [left, right].compactMap { $0 }
        XCTAssertEqual(winners.count, 1)
        let winningReport = try XCTUnwrap(winners.first)
        XCTAssertGreaterThan(winningReport.updatedAt, renamed.updatedAt)
        let current = try saved(try await app.sendRequest(.GET, path, headers: headers))
        XCTAssertEqual(current.entityTag, winningReport.entityTag)
        XCTAssertEqual(current.name, winningReport.name)
        let staleDelete = try await app.sendRequest(.DELETE, path, headers: matching(renamed))
        XCTAssertEqual(staleDelete.status, .preconditionFailed)
        XCTAssertEqual(try staleDelete.content.decode(APIErrorBody.self).code, "report_changed")
        let finalDelete = try await app.sendRequest(.DELETE, path, headers: matching(current))
        XCTAssertEqual(finalDelete.status, .noContent)

        let list = try await app.sendRequest(.GET, "/api/v1/reports", headers: headers)
        XCTAssertEqual(list.status, .ok)
        let ids = try list.content.decode(ReportList.self).reports.map(\.id)
        XCTAssertFalse(ids.contains(report.id))
        XCTAssertFalse(ids.contains(copied.id))
    }

    private func refreshAfterFixtureChanges(_ app: Application, fixture: Fixture, mysql: HTTPHeaders, postgres: HTTPHeaders,
                                            initial: MixedSavedReports) async throws {
        func refresh(_ report: SavedReport, _ headers: HTTPHeaders) async throws -> String {
            let path = "/api/v1/reports/\(report.id)"
            let reopened = try await app.sendRequest(.GET, path, headers: headers)
            XCTAssertEqual(reopened.status, .ok)
            XCTAssertEqual(reopened.headers.first(name: "ETag"), report.entityTag)
            XCTAssertEqual(try encodedReport(reopened.content.decode(SavedReport.self).definition), try encodedReport(report.definition))
            let response = try await app.sendRequest(.POST, path + "/refresh", headers: headers)
            XCTAssertEqual(response.status, .accepted)
            let stored = try response.content.get(SavedReport.self, at: "report")
            XCTAssertEqual(stored.id, report.id)
            XCTAssertEqual(stored.entityTag, report.entityTag)
            XCTAssertEqual(try encodedReport(stored.definition), try encodedReport(report.definition))
            return try response.content.get(String.self, at: "queryId")
        }
        func runBoth(mysqlExpected: [MixedReportGroup], pgExpected: [MixedReportGroup]) async throws {
            let mysqlID = try await refresh(initial.mysql, mysql)
            let pgID = try await refresh(initial.postgres, postgres)
            let mysqlJob = try await completedPivot(mysqlID, app: app, headers: mysql)
            let pgJob = try await completedPivot(pgID, app: app, headers: postgres)
            try assertMixedReportResult(mysqlJob, matches: mysqlExpected)
            try assertMixedReportResult(pgJob, matches: pgExpected)
        }
        _ = try fixture.mysqlSQL("""
            INSERT INTO rowframe_fixture.sales_order_items (order_number, product_id, line_number, quantity_ordered, unit_price)
            VALUES (10001, 9, 4, 3, 0.35)
            """)
        defer { _ = try? fixture.mysqlSQL("""
            DELETE FROM rowframe_fixture.sales_order_items WHERE order_number = 10001 AND product_id = 9 AND line_number = 4
            """) }
        let currentMySQL = try mysqlReportGroups(fixture)
        let unchangedPostgres = try await postgresReportGroups(fixture)
        XCTAssertNotEqual(Set(currentMySQL), initial.mysqlGroups)
        XCTAssertEqual(Set(unchangedPostgres), initial.postgresGroups)
        try await runBoth(mysqlExpected: currentMySQL, pgExpected: unchangedPostgres)

        try fixture.adminSQL("""
            INSERT INTO rowframe_fixture.sales_order_items VALUES
                (69001, 'RF69_REFRESH', 124, 'Cedar & Coast Outfitters', 'USA', 12, 'Camping & Shelter', '2024-02-12', 1, 12.35, 'store')
            """)
        defer { try? fixture.adminSQL("""
            DELETE FROM rowframe_fixture.sales_order_items WHERE order_number = 69001 AND product_code = 'RF69_REFRESH'
            """) }
        let currentPostgres = try await postgresReportGroups(fixture)
        XCTAssertNotEqual(Set(currentPostgres), initial.postgresGroups)
        XCTAssertEqual(Set(try mysqlReportGroups(fixture)), Set(currentMySQL))
        try await runBoth(mysqlExpected: currentMySQL, pgExpected: currentPostgres)
    }

    private func mysqlReportGroups(_ fixture: Fixture) throws -> [MixedReportGroup] {
        let result = try fixture.mysqlSQL("""
            WITH scoped AS (
                SELECT customer_number, product_line_id, line_amount
                FROM rowframe_fixture.approved_order_details
                WHERE customer_number = 124 AND order_date = '2024-02-12'
            ), grouped AS (
                SELECT 1 - GROUPING(customer_number) AS row_level, 1 - GROUPING(product_line_id) AS column_level,
                       customer_number, product_line_id, SUM(line_amount) AS amount, COUNT(*) AS n
                FROM scoped GROUP BY customer_number, product_line_id WITH ROLLUP
                UNION ALL
                SELECT 0, 1, NULL, product_line_id, SUM(line_amount), COUNT(*)
                FROM scoped GROUP BY product_line_id
            )
            SELECT JSON_ARRAYAGG(JSON_OBJECT('rowLevel', row_level, 'columnLevel', column_level,
                'customer', CAST(customer_number AS CHAR), 'dimension', CAST(product_line_id AS CHAR),
                'amount', CAST(amount AS CHAR), 'count', CAST(n AS CHAR))) FROM grouped
            """)
        return try JSONDecoder().decode([MixedReportGroup].self, from: result)
    }

    private func postgresReportGroups(_ fixture: Fixture) async throws -> [MixedReportGroup] {
        try await fixture.connection().withReadOnlyTransaction(on: loop) { connection in
            let result = try await self.scalar("""
                SELECT jsonb_agg(jsonb_build_object('rowLevel', row_level, 'columnLevel', column_level,
                    'customer', customer, 'dimension', channel, 'amount', amount, 'count', n))::text
                FROM (
                    SELECT 1 - grouping(customer_number) AS row_level, 1 - grouping(sales_channel) AS column_level,
                           customer_number::text AS customer, sales_channel AS channel,
                           sum(line_amount)::text AS amount, count(*)::text AS n
                    FROM rowframe_fixture.approved_order_details
                    WHERE customer_number = 124 AND order_date = DATE '2024-02-12'
                    GROUP BY GROUPING SETS ((customer_number, sales_channel), (customer_number), (sales_channel), ())
                ) AS grouped
                """, as: String.self, on: connection)
            return try JSONDecoder().decode([MixedReportGroup].self, from: Data(result.utf8))
        }
    }

    private func assertMixedReportResult(_ job: PivotJobStatus, matches expected: [MixedReportGroup]) throws {
        XCTAssertEqual(job.status, .completed)
        let result = try XCTUnwrap(job.result)
        XCTAssertEqual(result.measures.map(\.id), ["sum-line-amount", "row-count"])
        func group(rowLevel: Int, columnLevel: Int, row: Int?, column: Int?, values: [PivotResult.Value?]) throws -> MixedReportGroup {
            let member = column.flatMap { result.columns[$0].members.first?.memberId }
            let dimension = member.flatMap { id in
                id.hasPrefix("text.") ? DiscoveredDatasetID.decode(String(id.dropFirst(5))) : id
            }
            return try .init(rowLevel: rowLevel, columnLevel: columnLevel,
                             customer: row.flatMap { result.rows[$0].members.first?.memberId }, dimension: dimension,
                             amount: values.first.flatMap { $0?.value }, count: XCTUnwrap(values.last.flatMap { $0?.value }))
        }
        let actual = try result.cells.map { try group(rowLevel: 1, columnLevel: 1, row: $0.row, column: $0.column, values: $0.values) } +
            result.totals.map { try group(rowLevel: $0.rowLevel, columnLevel: $0.columnLevel, row: $0.row, column: $0.column, values: $0.values) }
        XCTAssertEqual(actual.count, expected.count)
        XCTAssertEqual(Set(actual), Set(expected))
    }

    private struct StoredReportScope: Decodable, Equatable {
        let id: String
        let workspace: String
        let issuer: String
        let owner: String
        let dataset: String
        let storedDataset: String
    }

    private func assertStoredMixedReports(_ fixture: Fixture, initial: MixedSavedReports, engine: ConnectionEngine?) async throws {
        let (mysql, postgres) = (initial.mysql, initial.postgres)
        let ids = try [mysql.id, postgres.id].map { try XCTUnwrap(UUID(uuidString: $0)).uuidString.lowercased() }
        let result: Data
        if engine == .postgresql {
            let password = try String(contentsOfFile: fixture.path("report-store-password"), encoding: .utf8)
                .trimmingCharacters(in: .newlines)
            let database = try LocalPostgres(hostname: "localhost", address: .init(ipAddress: "127.0.0.1", port: fixture.port),
                                             username: "rowframe_report_store", database: "rowframe_reports", password: password,
                                             caPath: fixture.path("tls/ca.pem"))
            let json = try await database.withReadOnlyTransaction(on: loop) { connection in
                try await self.scalar("""
                    SELECT json_agg(json_build_object('id', id, 'workspace', workspace_id, 'issuer', owner_issuer, 'owner', owner_id,
                        'dataset', dataset_id, 'storedDataset', definition->'pivot'->>'datasetId'))::text
                    FROM rowframe_reports.saved_reports WHERE id IN (\(ids[0])::text::uuid, \(ids[1])::text::uuid)
                    """, as: String.self, on: connection)
            }
            result = Data(json.utf8)
        } else {
            result = try fixture.mysqlSQL("""
                SELECT JSON_ARRAYAGG(JSON_OBJECT('id', id, 'workspace', workspace_id, 'issuer', owner_issuer, 'owner', owner_id,
                    'dataset', dataset_id, 'storedDataset', JSON_UNQUOTE(JSON_EXTRACT(definition, '$.pivot.datasetId'))))
                FROM rowframe_reports.saved_reports WHERE id IN ('\(ids[0])', '\(ids[1])')
                """)
        }
        let stored = try JSONDecoder().decode([StoredReportScope].self, from: result)
        XCTAssertEqual(stored.count, 2)
        for (report, workspace) in [(mysql, FixtureWorkspace.development), (postgres, .test)] {
            let expected = StoredReportScope(id: report.id, workspace: workspace.rawValue, issuer: workspace.provider.issuer,
                                             owner: FixtureAccount.analyst.rawValue, dataset: report.definition.pivot.datasetId,
                                             storedDataset: report.definition.pivot.datasetId)
            XCTAssertEqual(stored.first { $0.id == report.id }, expected)
        }
        XCTAssertEqual(mysql.definition.pivot.datasetId, "order-details")
    }

    private func encodedReport(_ definition: ReportDefinition) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try encoder.encode(definition)
    }

    private func assertReportCredentialsAreSeparated(_ fixture: Fixture) async throws {
        let reader = try LocalMySQL(username: "rowframe_query", database: "rowframe_fixture",
                                    passwordKey: "ROWFRAME_MYSQL_QUERY_PASSWORD_FILE", defaultPasswordPath: ".mysql/query-password")
        let writer = try LocalMySQL(username: ReportStoreConfiguration.username, database: "rowframe_reports",
                                    passwordKey: "ROWFRAME_MYSQL_REPORT_PASSWORD_FILE", defaultPasswordPath: ".mysql/report-password")
        func requireDenied(_ query: String, using account: LocalMySQL) async throws {
            let connection = try await account.open(on: loop)
            do {
                _ = try await connection.query(query).get()
                try await connection.close().get()
                XCTFail("The MySQL account can access the other account's data.")
            } catch {
                _ = try? await connection.close().get()
                guard case MySQLError.server(let packet) = error else { throw error }
                XCTAssertEqual(packet.errorCode, .TABLEACCESS_DENIED_ERROR)
            }
        }
        try await requireDenied("SELECT count(*) FROM rowframe_reports.saved_reports", using: reader)
        try await requireDenied("DELETE FROM rowframe_reports.saved_reports WHERE FALSE", using: reader)
        try await requireDenied("SELECT count(*) FROM rowframe_fixture.approved_order_details", using: writer)
        let postgresRole = try await fixture.connection().withReadOnlyTransaction(on: loop) { connection in
            try await self.scalar("SELECT current_user::text", as: String.self, on: connection)
        }
        XCTAssertEqual(postgresRole, "rowframe_query")
    }

    func testMixedEngineActivationRestoresSourcesAndInvalidatesRetainedWork() async throws {
        let fixture = try Fixture()
        guard ProcessInfo.processInfo.environment["ROWFRAME_TEST_MIXED_ENGINES"] == "1" else {
            throw XCTSkip("Run Database/check-workspace-workflow.sh --postgres-driver.")
        }
        let workspace = FixtureWorkspace.development
        let profiles = try fixture.savedPostgresProfile(for: workspace, schema: "Catalog Sales", allowedSchemas: ["Catalog Sales"])
        let postgres = try profiles.activeConnectionProfile(for: workspace.id)
        var alternate = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(postgres)) as? [String: Any])
        alternate["host"] = "127.0.0.1"
        let otherPostgres = try JSONDecoder().decode(WorkspaceConnectionProfile.self,
            from: JSONSerialization.data(withJSONObject: alternate))
        let mysqlPort = try XCTUnwrap(ProcessInfo.processInfo.environment["ROWFRAME_MYSQL_PORT"].flatMap(Int.init))
        let mysql = WorkspaceConnectionProfile.mysql(.init(name: "MySQL fixture", host: "127.0.0.1", port: mysqlPort,
            database: "rowframe_fixture", tlsTrust: "fixture-ca", secretRef: "fixture-reporting", allowedSchemas: [],
            allowedViews: workspace.id.publishedDatasets.map { $0.view(in: "rowframe_fixture") }))
        let identity = OIDCIdentity(issuer: workspace.provider.issuer, subject: FixtureAccount.developmentAdmin.rawValue)
        let session = BrowserSession(id: "mixed-engine-session", identity: identity, workspace: workspace.id,
                                     expiresAt: .now + .seconds(60), expiry: Task {})
        let headers: HTTPHeaders = ["X-Test-Workspace": workspace.rawValue, "Origin": "https://rowframe.test",
                                    "X-CSRF-Token": session.csrfToken]
        let datasets = WorkspaceDatasets(rowPolicy: .init(file: nil, memberships: nil), profiles: profiles)
        let pivots = PivotRoutes(datasets: datasets)
        let app = try await Application.make(.testing)
        do {
            let routes = app.grouped("api", "v1").grouped(PrivateAPIResponses(),
                EngineRoutingTestSession(administrator: true, fixedSession: session), RequireCSRF(origin: "https://rowframe.test"))
            WorkspaceConnectionSetup(profiles: profiles).register(on: routes)
            DatasetRoutes(datasets: datasets).register(on: routes)
            pivots.register(on: routes)
            ReportRoutes(pivots: pivots, store: try MySQLReportStore()).register(on: routes)
            let fixture = try await checkMixedEngineRoundTrip(app, headers: headers, workspace: workspace,
                                                             mysql: mysql, postgres: postgres, otherPostgres: otherPostgres)
            try await checkMixedReportRestoration(app, headers: headers, fixture: fixture, workspace: workspace, postgres: postgres)
            try await app.asyncShutdown()
        } catch {
            try? await app.asyncShutdown()
            throw error
        }
    }

    private struct RetainedWork {
        let definition: PivotRequest
        let job: PivotJobStatus
        let report: SavedReport
    }

    private struct MixedFixture {
        let mysql: RetainedWork
        let postgres: RetainedWork
        let postgresCursor: String
        let postgresDiscovery: DatasetSummary
    }

    private func checkMixedEngineRoundTrip(_ app: Application, headers: HTTPHeaders, workspace: FixtureWorkspace,
                                           mysql: WorkspaceConnectionProfile, postgres: WorkspaceConnectionProfile,
                                           otherPostgres: WorkspaceConnectionProfile) async throws -> MixedFixture {
        let adminCatalog = "/api/v1/workspaces/\(workspace.rawValue)/catalog?limit=1"
        let members = "/api/v1/datasets/order-details/fields/customer/members?limit=1"
        try await activate(mysql, in: workspace, app: app, headers: headers)
        let mysqlCatalog = try await app.sendRequest(.GET, adminCatalog, headers: headers)
        let mysqlCursor = try XCTUnwrap(mysqlCatalog.content.decode(MySQLCatalogDiscovery.Page.self).nextCursor)
        let mysqlMemberPage = try await app.sendRequest(.GET, members, headers: headers)
        let mysqlMemberCursor = try XCTUnwrap(mysqlMemberPage.content.decode(MemberPage.self).nextCursor)
        let mysqlPage = try await datasetPage(app, headers: headers)
        let mysqlSource = try XCTUnwrap(mysqlPage.datasets.first { $0.id == "order-details" })
        let mysqlWork = try await retainCount(mysqlSource.id, name: "MySQL source report", app: app, headers: headers)
        let mysqlCount = try XCTUnwrap(mysqlWork.job.result?.cells.first?.values.first ?? nil)
        XCTAssertGreaterThan(try XCTUnwrap(Int(mysqlCount.value)), 5)

        try await activate(postgres, in: workspace, app: app, headers: headers)
        let postgresPage = try await datasetPage(app, headers: headers)
        let postgresSource = try XCTUnwrap(postgresPage.datasets.first)
        XCTAssertNotEqual(postgresSource.id, mysqlSource.id)
        XCTAssertEqual(postgresSource.source, mysqlSource.source)
        let discovery = try XCTUnwrap(postgresPage.datasets.first { $0.kind == "discovered" })
        let postgresCursor = try XCTUnwrap(postgresPage.nextCursor)
        let postgresWork = try await retainCount(postgresSource.id, name: "PostgreSQL source report", app: app, headers: headers)
        XCTAssertEqual((postgresWork.job.result?.cells.first?.values.first ?? nil)?.value, "5")
        try await assertInactive(mysqlWork.report, app: app, headers: headers)

        try await activate(otherPostgres, in: workspace, app: app, headers: headers)
        let otherPage = try await datasetPage(app, headers: headers)
        let otherDiscovery = try XCTUnwrap(otherPage.datasets.first { $0.source == discovery.source })
        XCTAssertNotEqual(discovery.id, otherDiscovery.id)
        XCTAssertNotEqual(postgresSource.id, otherPage.datasets.first?.id)
        let wrongSource = try await app.sendRequest(.GET, "/api/v1/datasets/\(discovery.id)", headers: headers)
        XCTAssertEqual(try wrongSource.content.decode(APIErrorBody.self).code, "dataset_source_inactive")
        let wrongCursor = try await app.sendRequest(.GET, paged("/api/v1/datasets", cursor: postgresCursor), headers: headers)
        XCTAssertEqual(wrongCursor.status, .badRequest)

        try await activate(mysql, in: workspace, app: app, headers: headers)
        try await assertInactive(postgresWork.report, app: app, headers: headers)
        try await assertWork(mysqlWork, current: false, app: app, headers: headers)
        for (path, cursor) in [(adminCatalog, mysqlCursor), (members, mysqlMemberCursor)] {
            let oldPage = try await app.sendRequest(.GET, paged(path, cursor: cursor), headers: headers)
            XCTAssertEqual(oldPage.status, .badRequest)
        }
        let mysqlReport = try await app.sendRequest(.GET, "/api/v1/reports/\(mysqlWork.report.id)", headers: headers)
        XCTAssertEqual(try mysqlReport.content.decode(SavedReport.self).definition.pivot.datasetId, "order-details")
        return MixedFixture(mysql: mysqlWork, postgres: postgresWork, postgresCursor: postgresCursor, postgresDiscovery: discovery)
    }

    private func checkMixedReportRestoration(_ app: Application, headers: HTTPHeaders, fixture: MixedFixture,
                                             workspace: FixtureWorkspace, postgres: WorkspaceConnectionProfile) async throws {
        // The old PostgreSQL job and proof were never polled on the other activation.
        try await activate(postgres, in: workspace, app: app, headers: headers)
        let page = try await datasetPage(app, headers: headers)
        XCTAssertTrue(page.datasets.contains { $0.id == fixture.postgres.definition.datasetId })
        XCTAssertTrue(page.datasets.contains { $0.id == fixture.postgresDiscovery.id })
        let oldPage = try await app.sendRequest(.GET, paged("/api/v1/datasets", cursor: fixture.postgresCursor), headers: headers)
        XCTAssertEqual(oldPage.status, .badRequest)
        let fresh = try await app.sendRequest(.GET, paged("/api/v1/datasets", cursor: XCTUnwrap(page.nextCursor)), headers: headers)
        XCTAssertEqual(fresh.status, .ok)
        try await assertWork(fixture.postgres, current: false, app: app, headers: headers)
        let restored = try await app.sendRequest(.GET, "/api/v1/reports/\(fixture.postgres.report.id)", headers: headers)
        XCTAssertEqual(try restored.content.decode(SavedReport.self).definition.pivot.datasetId, fixture.postgres.definition.datasetId)
        let refresh = try await app.sendRequest(.POST, "/api/v1/reports/\(fixture.postgres.report.id)/refresh", headers: headers)
        XCTAssertEqual(refresh.status, .accepted)
        let query = try refresh.content.get(String.self, at: "queryId")
        let job = try await completedPivot(query, app: app, headers: headers)
        XCTAssertEqual((job.result?.cells.first?.values.first ?? nil)?.value, "5")
        try await assertInactive(fixture.mysql.report, app: app, headers: headers)
        let obsolete = try await app.sendRequest(.GET, "/api/v1/datasets/postgres-order-details", headers: headers)
        XCTAssertEqual(try obsolete.content.decode(APIErrorBody.self).code, "dataset_source_inactive")
    }

    private func activate(_ profile: WorkspaceConnectionProfile, in workspace: FixtureWorkspace, app: Application,
                          headers: HTTPHeaders) async throws {
        let response = try await app.sendRequest(.PUT, "/api/v1/workspaces/\(workspace.rawValue)/connection", headers: headers) {
            request async throws in try request.content.encode(profile)
        }
        XCTAssertEqual(response.status, .ok)
        XCTAssertEqual(try response.content.decode(FixtureConnectionSettings.self).profile, profile)
    }

    private func datasetPage(_ app: Application, headers: HTTPHeaders) async throws -> DatasetList {
        let response = try await app.sendRequest(.GET, "/api/v1/datasets", headers: headers)
        XCTAssertEqual(response.status, .ok)
        return try response.content.decode(DatasetList.self)
    }

    private func paged(_ path: String, cursor: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        return path + (path.contains("?") ? "&" : "?") + "cursor=" + (cursor.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")
    }

    private func retainCount(_ dataset: String, name: String, app: Application, headers: HTTPHeaders) async throws -> RetainedWork {
        let definition = PivotRequest(datasetId: dataset, rows: [], columns: [], measures: ["row-count"], filters: [], inputs: [])
        let reportInput = SaveReportRequest(name: name, definition: .init(formatVersion: 2, pivot: definition,
            display: .init(memberLabels: .label, measureAxis: .columns, excludeZeros: false),
            layout: .init(levels: [], showRowTotals: true, showColumnTotals: true, showGrandTotal: true)))
        let saved = try await app.sendRequest(.POST, "/api/v1/reports", headers: headers) { request async throws in
            try request.content.encode(reportInput)
        }
        XCTAssertEqual(saved.status, .created)
        let report = try saved.content.decode(SavedReport.self)
        let receipt = try await app.sendRequest(.POST, "/api/v1/pivots", headers: headers) { request async throws in
            try request.content.encode(definition)
        }
        XCTAssertEqual(receipt.status, .accepted)
        let job = try await completedPivot(receipt.content.decode(PivotJobStatus.self).queryId, app: app, headers: headers)
        XCTAssertEqual(job.status, .completed)
        let work = RetainedWork(definition: definition, job: job, report: report)
        try await assertWork(work, current: true, app: app, headers: headers)
        return work
    }

    private func assertWork(_ work: RetainedWork, current: Bool, app: Application, headers: HTTPHeaders) async throws {
        let path = "/api/v1/pivots/\(work.job.queryId)"
        let result = try await app.sendRequest(.GET, path, headers: headers)
        XCTAssertEqual(result.status, current ? .ok : .notFound)
        let proof = EngineRoutingTestProof(proof: try XCTUnwrap(work.job.resultProof), definition: work.definition)
        let verification = try await app.sendRequest(.POST, path + "/verify-result", headers: headers) { request async throws in
            try request.content.encode(proof)
        }
        XCTAssertEqual(verification.status, current ? .noContent : .notFound)
    }

    private func assertInactive(_ report: SavedReport, app: Application, headers: HTTPHeaders) async throws {
        let reports = try await app.sendRequest(.GET, "/api/v1/reports", headers: headers)
        let listed = try XCTUnwrap(reports.content.decode(ReportList.self).reports.first { $0.id == report.id })
        XCTAssertEqual(listed.sourceUnavailable, true)
        let path = "/api/v1/reports/\(report.id)"
        for (method, endpoint) in [(HTTPMethod.GET, path), (.POST, path + "/refresh")] {
            let unavailable = try await app.sendRequest(method, endpoint, headers: headers)
            XCTAssertEqual(unavailable.status, .notFound)
            XCTAssertEqual(try unavailable.content.decode(APIErrorBody.self).code, "dataset_source_inactive")
        }
    }

    func testTypedBindsAndExactResultsOverTLS() async throws {
        let fixture = try Fixture()
        try await fixture.connection().withConnection(on: loop) { connection in
            let secure = try await scalar("""
                SELECT ssl FROM pg_catalog.pg_stat_ssl WHERE pid = pg_catalog.pg_backend_pid()
                """, as: Bool.self, on: connection)
            XCTAssertTrue(secure)

            let rows = try await connection.query("""
                SELECT order_number, line_amount, line_amount::text
                FROM rowframe_fixture.approved_order_details
                WHERE customer_number = \(Int64(124)) AND product_code = \("CAMP_TENT_2")
                """, logger: logger).collect()
            XCTAssertEqual(rows.count, 1)
            let (order, amount, exactAmount) = try XCTUnwrap(rows.first).decode((Int64, Decimal, String).self)
            XCTAssertEqual(order, 10001)
            XCTAssertEqual(amount, Decimal(string: "299.90"))
            XCTAssertEqual(exactAmount, "299.90")

            let decimal = try XCTUnwrap(Decimal(string: "123456789012345678901234.56"))
            let roundTrip = try await connection.query("""
                SELECT \(Int64.min), \(Int64.max), \(decimal)::text,
                    '1234567890123456789012345678901234567890.1200'::numeric::text
                """, logger: logger).collect()
            let (smallest, largest, boundDecimal, wideDecimal) = try XCTUnwrap(roundTrip.first)
                .decode((Int64, Int64, String, String).self)
            XCTAssertEqual(smallest, .min)
            XCTAssertEqual(largest, .max)
            XCTAssertEqual(boundDecimal, "123456789012345678901234.56")
            XCTAssertEqual(wideDecimal, "1234567890123456789012345678901234567890.1200")
        }
    }

    func testAnalyticsTransactionIsReadOnlyAndBounded() async throws {
        let database = try Fixture().connection()
        try await database.withReadOnlyTransaction(on: loop) { connection in
            let readOnly = try await scalar("SHOW transaction_read_only", as: String.self, on: connection)
            let timeout = try await scalar("SHOW statement_timeout", as: String.self, on: connection)
            XCTAssertEqual(readOnly, "on")
            XCTAssertEqual(timeout, "2s")
            let lockTimeout = try await scalar("SHOW lock_timeout", as: String.self, on: connection)
            XCTAssertEqual(lockTimeout, "1s")
        }
    }

    func testRejectsBadTrustAndWrongConfiguredNameAtTheSameAddress() async throws {
        let fixture = try Fixture()
        let untrusted = try await connectionFailure(fixture.connection(caSubdirectory: "other-tls"))
        XCTAssertTrue(untrusted is NIOSSLError, "Expected the TLS handshake to reject the trust root.")
        let wrongName = try await connectionFailure(fixture.connection(hostname: "wrong-name.invalid"))
        XCTAssertEqual(wrongName as? LocalPostgres.ConnectionError, .wrongServerIdentity)
        // The same certificate also has a matching IP SAN. The DNS mismatch above must still fail.
        try await fixture.connection(hostname: "127.0.0.1").withConnection(on: loop) { connection in
            let value = try await scalar("SELECT 1", as: Int32.self, on: connection)
            XCTAssertEqual(value, 1)
        }
    }

    func testRequiresTLSAndClosesStalledStartupSockets() async throws {
        let fixture = try Fixture()
        let certificates = try NIOSSLCertificate.fromPEMFile(fixture.path("tls/server-cert.pem"))
        let key = try NIOSSLPrivateKey(file: fixture.path("tls/server-key.pem"), format: .pem)
        var serverTLS = TLSConfiguration.makeServerConfiguration(
            certificateChain: certificates.map { .certificate($0) }, privateKey: .privateKey(key)
        )
        let noALPN = try NIOSSLContext(configuration: serverTLS)
        serverTLS.applicationProtocols = ["postgresql"]
        let postgresTLS = try NIOSSLContext(configuration: serverTLS)
        for phase in StartupPeer.Phase.allCases {
            let closed = loop.makePromise(of: Bool.self)
            let timeout = loop.scheduleTask(in: .seconds(4)) { closed.succeed(false) }
            defer { timeout.cancel() }
            let server = try await ServerBootstrap(group: loop).childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    switch phase {
                    case .missingALPN:
                        try channel.pipeline.syncOperations.addHandler(NIOSSLServerHandler(context: noALPN))
                    case .authentication:
                        try channel.pipeline.syncOperations.addHandler(NIOSSLServerHandler(context: postgresTLS))
                    case .plaintext, .tlsHandshake: break
                    }
                    try channel.pipeline.syncOperations.addHandler(StartupPeer(phase: phase, closed: closed))
                }
            }.bind(host: "127.0.0.1", port: 0).get()

            do {
                let address = try XCTUnwrap(server.localAddress)
                let duration = TimeAmount.milliseconds(650)
                let clock = ContinuousClock()
                let start = clock.now
                let error = try await connectionFailure(fixture.connection(address: address, timeout: duration))
                let elapsed = start.duration(to: clock.now)
                switch phase {
                case .plaintext:
                    XCTAssertTrue(error is NIOSSLError)
                case .missingALPN:
                    XCTAssertEqual(error as? LocalPostgres.ConnectionError, .missingPostgresALPN)
                case .tlsHandshake, .authentication:
                    XCTAssertEqual(error as? ChannelError, .connectTimeout(duration), "\(phase)")
                    XCTAssertGreaterThanOrEqual(elapsed, .milliseconds(400), "\(phase)")
                    XCTAssertLessThan(elapsed, .seconds(3), "\(phase)")
                }
                let sawPhaseAndClosed = try await closed.futureResult.get()
                XCTAssertTrue(sawPhaseAndClosed, "Expected the client to reach \(phase) and close its socket.")
                try await server.close()
            } catch {
                try? await server.close()
                throw error
            }
        }
    }

    func testExpiredConnectionBudgetFailsBeforeStartupCompletes() async throws {
        let budget = TimeAmount.nanoseconds(1)
        let error = try await connectionFailure(Fixture().connection(timeout: budget))
        XCTAssertEqual(error as? ChannelError, .connectTimeout(budget))
    }

    func testCancellationDiscardsAnIdleBackendBeforeADelayedDispatch() async throws {
        let database = try Fixture().connection()
        try await database.withConnection(on: loop) { work in
            let backend = try await LocalPostgres.backendIdentity(on: work)
            let signalled = try await database.terminateRead(backend, on: loop)
            XCTAssertTrue(signalled)
            try await waitForBackendExit(backend.pid, database: database)
            do {
                _ = try await work.reportingRows("SELECT 1")
                XCTFail("The cancelled backend accepted another statement.")
            } catch let error as ChannelError {
                XCTAssertEqual(error, .ioOnClosedChannel)
                XCTAssertTrue(work.isClosed)
            }
        }
        let value = try await database.withConnection(on: loop) { connection in
            try await self.scalar("SELECT 1", as: Int32.self, on: connection)
        }
        XCTAssertEqual(value, 1)
    }

    func testPostgresTransportDeadlineDiscardsAWaitingConnection() async throws {
        let database = try Fixture().connection()
        var target: LocalPostgres.BackendIdentity?
        var observed: (any Error)?
        do {
            _ = try await database.withConnection(on: loop, operationTimeout: .milliseconds(300)) { connection in
                target = try await LocalPostgres.backendIdentity(on: connection)
                return try await scalar("SELECT 1 FROM pg_catalog.pg_sleep(20)", as: Int32.self, on: connection)
            }
        } catch {
            observed = error
        }
        let backend = try XCTUnwrap(target)
        // The transport watchdog is tested without a server statement timeout, so explicitly clean up the test backend.
        _ = try await database.terminateRead(backend, on: loop)
        try await waitForBackendExit(backend.pid, database: database)
        XCTAssertEqual(observed as? LocalPostgres.ConnectionError, .operationTimedOut)
        XCTAssertEqual(observed.map(PostgresReadError.init), .timeout)
    }

    func testPostgresPivotLimitsCancellationAndSourceChange() async throws {
        let fixture = try Fixture()
        let workspace = FixtureWorkspace.development
        let profiles = try fixture.savedPostgresProfile(for: workspace, schema: "rf68_limits", allowedSchemas: ["rf68_limits"])
        let datasets = WorkspaceDatasets(rowPolicy: .init(file: nil, memberships: nil), profiles: profiles)
        let app = try await Application.make(.testing)
        do {
            let routes = app.grouped("api", "v1").grouped(PrivateAPIResponses(), EngineRoutingTestSession())
            DatasetRoutes(datasets: datasets).register(on: routes)
            PivotRoutes(datasets: datasets).register(on: routes)
            let deadlineJobs = PivotJobs(datasets: datasets, pivotDeadline: .milliseconds(900))
            PivotRoutes(datasets: datasets, jobs: deadlineJobs).register(on: routes.grouped("short-deadline"))
            let headers: HTTPHeaders = ["X-Test-Workspace": workspace.rawValue]
            let page = try await datasetPage(app, headers: headers)
            let ids = Dictionary(uniqueKeysWithValues: page.datasets.filter { $0.source.schema == "rf68_limits" }.map { ($0.source.name, $0.id) })
            try await checkPivotCancellation(app, ids: ids, headers: headers, fixture: fixture)
            try await checkPivotLockAndDriverErrors(app, ids: ids, headers: headers, fixture: fixture)
            try await checkPivotResultBudgets(app, ids: ids, headers: headers)
            try await checkLatePostgresCompletion(app, ids: ids, headers: headers, fixture: fixture,
                                                  profiles: profiles, workspace: workspace)
            try await app.asyncShutdown()
        } catch {
            try? await app.asyncShutdown()
            throw error
        }
    }

    private func checkPivotCancellation(_ app: Application, ids: [String: String], headers: HTTPHeaders, fixture: Fixture) async throws {
        let database = try fixture.connection()
        let slow = PivotRequest(datasetId: try XCTUnwrap(ids["slow_read"]), rows: [], columns: [],
                                measures: ["row-count"], filters: [], inputs: [])
        let cancelledID = try await startLimitPivot(slow, app: app, headers: headers)
        let cancelledPID = try await waitForReportBackend(database, waitEvent: "PgSleep")
        let response = try await app.sendRequest(.DELETE, "/api/v1/pivots/\(cancelledID)", headers: headers)
        XCTAssertEqual(response.status, .noContent)
        try await waitForBackendExit(cancelledPID, database: database, budget: .milliseconds(1_500))
        let cancelled = try await completedPivot(cancelledID, app: app, headers: headers)
        XCTAssertEqual(cancelled.status, .cancelled)
        XCTAssertNil(cancelled.result)
        XCTAssertNil(cancelled.resultProof)
        try await checkUnrelatedPostgresRead(app, ids: ids, headers: headers)

        let timedID = try await startLimitPivot(slow, app: app, headers: headers)
        let timedPID = try await waitForReportBackend(database, waitEvent: "PgSleep")
        let timed = try await completedPivot(timedID, app: app, headers: headers)
        XCTAssertEqual(timed.status, .failed)
        XCTAssertEqual(timed.error?.code, "query_timeout")
        XCTAssertNil(timed.resultProof)
        try await waitForBackendExit(timedPID, database: database)

        let route = "/api/v1/short-deadline/pivots"
        let deadlineID = try await startLimitPivot(slow, app: app, headers: headers, route: route)
        let deadlinePID = try await waitForReportBackend(database, waitEvent: "PgSleep")
        let deadline = try await completedPivot(deadlineID, app: app, headers: headers, route: route)
        XCTAssertEqual(deadline.status, .failed)
        XCTAssertEqual(deadline.error?.code, "query_timeout")
        XCTAssertNil(deadline.result)
        XCTAssertNil(deadline.resultProof)
        try await waitForBackendExit(deadlinePID, database: database, budget: .milliseconds(950))
        print("RF68 service-deadline query \(deadlineID)")
        try await checkUnrelatedPostgresRead(app, ids: ids, headers: headers)
    }

    private func checkPivotLockAndDriverErrors(_ app: Application, ids: [String: String], headers: HTTPHeaders,
                                               fixture: Fixture) async throws {
        let database = try fixture.connection()
        try await fixture.withLimitTableLock {
            let probe = try await database.withConnection(on: loop) { connection in
                let deadline = ContinuousClock.now + .seconds(2)
                repeat {
                    if try await self.scalar("""
                        SELECT EXISTS (
                            SELECT FROM pg_catalog.pg_locks WHERE relation = 'rf68_limits.lock_target'::regclass
                                AND mode = 'AccessExclusiveLock' AND granted
                        )
                        """, as: Bool.self, on: connection) { return true }
                    try await Task.sleep(for: .milliseconds(20))
                } while ContinuousClock.now < deadline
                return false
            }
            XCTAssertTrue(probe)
            do {
                _ = try await database.withReadOnlyTransaction(on: loop, milliseconds: 600) { connection in
                    try await self.scalar("SELECT count(*) FROM rf68_limits.lock_target", as: Int64.self, on: connection)
                }
                XCTFail("The locked table returned before the held lock was released.")
            } catch let error as PSQLError {
                XCTAssertEqual(error.serverInfo?[.sqlState], "55P03")
            }
            let locked = PivotRequest(datasetId: try XCTUnwrap(ids["lock_target"]), rows: [], columns: [],
                                      measures: ["row-count"], filters: [], inputs: [])
            let lockedID = try await startLimitPivot(locked, app: app, headers: headers)
            let lockedPID = try await waitForReportBackend(database, waitEventType: "Lock")
            let timed = try await completedPivot(lockedID, app: app, headers: headers)
            XCTAssertEqual(timed.error?.code, "query_timeout")
            XCTAssertNil(timed.result)
            try await waitForBackendExit(lockedPID, database: database)
            try await checkUnrelatedPostgresRead(app, ids: ids, headers: headers)
        }
        for (relation, measure, code) in [("bad_value", "sum." + DiscoveredDatasetID.encode("n"), "query_failed"),
                                           ("revoked_source", "row-count", "dataset_source_changed")] {
            let request = PivotRequest(datasetId: try XCTUnwrap(ids[relation]), rows: [], columns: [],
                                       measures: [measure], filters: [], inputs: [])
            let query = try await startLimitPivot(request, app: app, headers: headers)
            let failed = try await completedPivot(query, app: app, headers: headers)
            XCTAssertEqual(failed.status, .failed)
            XCTAssertEqual(failed.error?.code, code)
            XCTAssertNil(failed.resultProof)
        }
    }

    private func checkPivotResultBudgets(_ app: Application, ids: [String: String], headers: HTTPHeaders) async throws {
        let dataset = try XCTUnwrap(ids["axes"])
        let n = "field." + DiscoveredDatasetID.encode("n")
        let lane = "field." + DiscoveredDatasetID.encode("lane")
        let sum = "sum." + DiscoveredDatasetID.encode("n")
        let dimensions = (1...44).map { "field." + DiscoveredDatasetID.encode("dimension_\($0)") }
        let plan = PivotRequest(datasetId: dataset, rows: Array(dimensions.prefix(22)), columns: Array(dimensions.suffix(22)),
                                measures: ["row-count"], filters: [], inputs: [])
        let rejected = try await sendJoinFixture(.POST, "/api/v1/pivots", body: plan, app: app, headers: headers)
        XCTAssertEqual(rejected.status, .unprocessableEntity)
        let rejectedBody = try rejected.content.decode(APIErrorBody.self)
        XCTAssertEqual(rejectedBody.code, "result_too_large")
        XCTAssertEqual(rejectedBody.budget?.phase, .plan)
        XCTAssertEqual(rejectedBody.budget?.resource, .groups)
        XCTAssertEqual(rejectedBody.budget?.minimum, 529)

        func run(_ limit: Int, rows: [String], columns: [String], measures: [String]) async throws -> PivotJobStatus {
            let request = try PivotRequest(datasetId: dataset, rows: rows, columns: columns, measures: measures,
                filters: [JSONDecoder().decode(PivotRequest.Filter.self, from: Data("""
                    {"fieldId":"\(n)","operator":"lessThanOrEqual","value":{"type":"integer","value":"\(limit)"}}
                    """.utf8))], inputs: [])
            let id = try await startLimitPivot(request, app: app, headers: headers)
            return try await completedPivot(id, app: app, headers: headers)
        }
        let cases: [([String], [String], [String], Int, PivotBudgetFailure.Resource, Int, Int)] = [
            ([n], [lane], ["row-count"], 170, .groups, 500, 501),
            ([n], [], ["row-count"], 100, .rowPaths, 100, 101),
            ([], [lane], ["row-count"], 100, .columnPaths, 100, 101),
            ([n], [lane], ["row-count", sum], 79, .logicalCells, 10_000, 12_800),
        ]
        for (rows, columns, measures, limit, resource, maximum, minimum) in cases {
            let failed = try await run(limit, rows: rows, columns: columns, measures: measures)
            XCTAssertEqual(failed.status, .failed)
            XCTAssertEqual(failed.error?.code, "result_too_large")
            XCTAssertEqual(failed.error?.budget?.phase, .result)
            XCTAssertEqual(failed.error?.budget?.resource, resource)
            XCTAssertEqual(failed.error?.budget?.limit, maximum)
            XCTAssertEqual(failed.error?.budget?.minimum, minimum)
            XCTAssertNil(failed.result)
            XCTAssertNil(failed.resultProof)
        }
        let boundary = try await run(99, rows: [n], columns: [], measures: ["row-count"])
        XCTAssertEqual(boundary.status, .completed)
        XCTAssertEqual(boundary.result?.rows.count, 99)
    }

    private func checkLatePostgresCompletion(_ app: Application, ids: [String: String], headers: HTTPHeaders,
                                             fixture: Fixture, profiles: WorkspaceConnectionProfiles,
                                             workspace: FixtureWorkspace) async throws {
        let request = PivotRequest(datasetId: try XCTUnwrap(ids["delayed_read"]), rows: [], columns: [],
                                   measures: ["row-count"], filters: [], inputs: [])
        let job = try await startLimitPivot(request, app: app, headers: headers)
        let database = try fixture.connection()
        let pid = try await waitForReportBackend(database, waitEvent: "PgSleep")
        let old = try profiles.activeConnectionProfile(for: workspace.id)
        var replacement = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(old)) as? [String: Any])
        replacement["host"] = "127.0.0.1"
        let alternate = try JSONDecoder().decode(WorkspaceConnectionProfile.self, from: JSONSerialization.data(withJSONObject: replacement))
        try profiles.persist(alternate, for: workspace.id)
        try await waitForBackendExit(pid, database: database)
        // Never poll this job after changing the source. The harness checks the worker's terminal record.
        print("RF68 source-change query \(job)")
        let refreshed = try await datasetPage(app, headers: headers)
        let current = Dictionary(uniqueKeysWithValues: refreshed.datasets.filter { $0.source.schema == "rf68_limits" }.map { ($0.source.name, $0.id) })
        XCTAssertNotEqual(ids["redaction"], current["redaction"])
        try await checkUnrelatedPostgresRead(app, ids: current, headers: headers)
    }

    private func checkUnrelatedPostgresRead(_ app: Application, ids: [String: String], headers: HTTPHeaders) async throws {
        let dataset = try XCTUnwrap(ids["redaction"])
        let label = "field." + DiscoveredDatasetID.encode("label")
        let scope = "field." + DiscoveredDatasetID.encode("scope")
        let accepted = try await postJSON("""
            {"datasetId":"\(dataset)","rows":["\(label)"],"columns":[],"measures":["row-count"],"inputs":[],
             "filters":[{"fieldId":"\(scope)","operator":"equals","value":{"type":"text","value":"rf68-private-filter-e42d"}}]}
            """, to: "/api/v1/pivots", app: app, headers: headers)
        let receipt = try accepted.content.decode(PivotJobStatus.self)
        let job = try await completedPivot(receipt.queryId, app: app, headers: headers)
        XCTAssertEqual(job.status, .completed)
        XCTAssertTrue(job.result?.rows.first?.members.first?.label == "rf68-private-result-78a2")
        XCTAssertEqual((job.result?.cells.first?.values.first ?? nil)?.value, "1")
    }

    private func startLimitPivot(_ pivot: PivotRequest, app: Application, headers: HTTPHeaders,
                                  route: String = "/api/v1/pivots") async throws -> String {
        let accepted = try await sendJoinFixture(.POST, route, body: pivot, app: app, headers: headers)
        XCTAssertEqual(accepted.status, .accepted)
        return try accepted.content.decode(PivotJobStatus.self).queryId
    }

    private func waitForReportBackend(_ database: LocalPostgres, waitEvent: String? = nil,
                                      waitEventType: String? = nil) async throws -> Int32 {
        try await database.withConnection(on: loop) { observer in
            let deadline = ContinuousClock.now + .seconds(2)
            repeat {
                let rows = try await observer.query("""
                    SELECT pid FROM pg_catalog.pg_stat_activity
                    WHERE application_name = 'rowframe-report-read' AND state = 'active'
                      AND (\(waitEvent)::text IS NULL OR wait_event = \(waitEvent))
                      AND (\(waitEventType)::text IS NULL OR wait_event_type = \(waitEventType))
                    """, logger: self.logger).collect()
                if let row = rows.first { return try row.decode(Int32.self) }
                try await Task.sleep(for: .milliseconds(15))
            } while ContinuousClock.now < deadline
            throw FixtureFailure.sleepDidNotStart
        }
    }

    private func waitForBackendExit(_ pid: Int32, database: LocalPostgres, budget: Duration = .seconds(2)) async throws {
        try await database.withConnection(on: loop) { observer in
            let deadline = ContinuousClock.now + budget
            repeat {
                let gone = try await self.scalar("""
                    SELECT NOT EXISTS (SELECT FROM pg_catalog.pg_stat_activity WHERE pid = \(pid))
                    """, as: Bool.self, on: observer)
                if gone { return }
                try await Task.sleep(for: .milliseconds(20))
            } while ContinuousClock.now < deadline
            throw FixtureFailure.backendDidNotExit
        }
    }

    private func connectionFailure(_ database: LocalPostgres) async throws -> any Error {
        do {
            try await database.withConnection(on: loop) { _ in }
        } catch {
            return error
        }
        throw FixtureFailure.unexpectedConnection
    }

    private func scalar<T: PostgresDecodable>(_ query: PostgresQuery, as type: T.Type,
                                              on connection: PostgresConnection) async throws -> T {
        let rows = try await connection.query(query, logger: logger).collect()
        return try XCTUnwrap(rows.first).decode(type)
    }

    private enum FixtureFailure: Error { case unexpectedConnection, sleepDidNotStart, pivotDidNotComplete, probeDidNotPause, backendDidNotExit, mysqlAdminQueryFailed }

    private typealias RowCounts = (broad: String, restricted: String, narrowed: String, empty: String)

    private struct Fixture {
        let directory: String
        let port: Int
        let password: String

        init() throws {
            let environment = ProcessInfo.processInfo.environment
            guard let directory = environment["ROWFRAME_TEST_POSTGRES_FIXTURE"] else {
                throw XCTSkip("Run Database/check-postgres-fixture.sh --driver.")
            }
            self.directory = directory
            port = try XCTUnwrap(environment["ROWFRAME_TEST_POSTGRES_PORT"].flatMap(Int.init))
            password = try String(contentsOfFile: "\(directory)/reporting-password", encoding: .utf8)
                .trimmingCharacters(in: .newlines)
        }

        func path(_ relative: String) -> String { "\(directory)/\(relative)" }

        func adminSQL(_ sql: String) throws {
            let binary = try XCTUnwrap(ProcessInfo.processInfo.environment["ROWFRAME_TEST_POSTGRES_PSQL"])
            let process = Process()
            let errors = Pipe()
            process.executableURL = URL(fileURLWithPath: binary)
            process.arguments = ["-X", "-w", "-q", "-v", "ON_ERROR_STOP=1", "-h", directory, "-p", String(port),
                                 "-U", "rowframe_fixture_admin", "-d", "rowframe_fixture", "-c", "SET lock_timeout = '2s'", "-c", sql]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = errors
            try process.run()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0, String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
        }

        func mysqlSQL(_ sql: String) throws -> Data {
            let environment = ProcessInfo.processInfo.environment
            let binary = try XCTUnwrap(environment["MYSQL_BIN"])
            let credentials = try XCTUnwrap(environment["ROWFRAME_MYSQL_TEST_ADMIN_CNF"])
            let process = Process()
            let output = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = [binary, "--defaults-file=\(credentials)", "--batch", "--skip-column-names", "--raw", "--execute", sql]
            process.standardOutput = output
            try process.run()
            let bytes = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw FixtureFailure.mysqlAdminQueryFailed }
            return bytes
        }

        func withLimitTableLock(_ run: () async throws -> Void) async throws {
            let binary = try XCTUnwrap(ProcessInfo.processInfo.environment["ROWFRAME_TEST_POSTGRES_PSQL"])
            let process = Process()
            let commands = Pipe()
            process.executableURL = URL(fileURLWithPath: binary)
            process.arguments = ["-X", "-w", "-q", "-v", "ON_ERROR_STOP=1", "-h", directory, "-p", String(port),
                                 "-U", "rowframe_fixture_admin", "-d", "rowframe_fixture"]
            process.standardInput = commands
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            let exited = MultiThreadedEventLoopGroup.singleton.next().makePromise(of: Void.self)
            process.terminationHandler = { _ in exited.succeed(()) }
            try process.run()
            let result: Result<Void, any Error>
            do {
                try commands.fileHandleForWriting.write(contentsOf: Data("""
                    BEGIN;
                    SET LOCAL lock_timeout = '2s';
                    LOCK TABLE rf68_limits.lock_target IN ACCESS EXCLUSIVE MODE;

                    """.utf8))
                try await run()
                result = .success(())
            } catch {
                result = .failure(error)
            }
            // EOF rolls back the transaction. Await exit without blocking the Swift executor.
            try? commands.fileHandleForWriting.close()
            try await exited.futureResult.get()
            try result.get()
        }

        func rowCounts() throws -> RowCounts {
            let values = try String(contentsOfFile: path("row-counts"), encoding: .utf8)
                .trimmingCharacters(in: .newlines).split(separator: "|").map(String.init)
            let counts = try XCTUnwrap(values.count == 4 ? values : nil)
            return (counts[0], counts[1], counts[2], counts[3])
        }

        func savedPostgresProfile(
            for workspace: FixtureWorkspace, schema: String = "rowframe_fixture", allowedSchemas: [String] = [],
            additionalViews: [DatasetSourceName] = []
        ) throws -> WorkspaceConnectionProfiles {
            let config = URL(fileURLWithPath: path("saved-profiles-\(UUID().uuidString)"), isDirectory: true)
            try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
            let network = config.appendingPathComponent("network.json")
            let resources = config.appendingPathComponent("resources.json")
            var environment = ProcessInfo.processInfo.environment
            let mysqlPort = environment["ROWFRAME_MYSQL_PORT"].flatMap(Int.init) ?? 3306
            let postgresTargets: [[String: Any]] = ["localhost", "127.0.0.1"].map { host in
                ["engine": "postgresql", "host": host, "port": port, "address": "127.0.0.1",
                 "workspaceProfiles": [workspace.rawValue: [["tlsTrust": "pg-ca", "secretRef": "pg-reader"]]]]
            }
            let mysqlTarget: [String: Any] = ["host": "127.0.0.1", "port": mysqlPort, "address": "127.0.0.1"]
            try JSONSerialization.data(withJSONObject: postgresTargets + [mysqlTarget]).write(to: network)
            try JSONSerialization.data(withJSONObject: [
                "secrets": ["pg-reader": ["username": "rowframe_query", "passwordFile": path("reporting-password")]],
                "trust": ["pg-ca": path("tls/ca.pem")],
            ]).write(to: resources)
            environment.merge([
                "ROWFRAME_MYSQL_HOST": "127.0.0.1", "ROWFRAME_MYSQL_PORT": String(mysqlPort),
                "ROWFRAME_MYSQL_PROFILE_DIR": config.path,
                "ROWFRAME_MYSQL_NETWORK_POLICY_FILE": network.path,
                "ROWFRAME_MYSQL_PROFILE_RESOURCES_FILE": resources.path,
            ]) { _, fixture in fixture }
            let profiles = WorkspaceConnectionProfiles(environment: environment)
            let views = ([PostgresWorkspaceDatasets.fixtureView] + additionalViews).map { ["schema": $0.schema, "view": $0.name] }
            let profileData = try JSONSerialization.data(withJSONObject: [
                "engine": "postgresql", "name": "PostgreSQL fixture", "host": "localhost", "port": port,
                "database": "rowframe_fixture", "schema": schema, "tlsTrust": "pg-ca", "secretRef": "pg-reader",
                "allowedSchemas": allowedSchemas, "allowedViews": views,
            ])
            let profile = try JSONDecoder().decode(WorkspaceConnectionProfile.self, from: profileData)
            try profiles.persist(profile, for: workspace.id)
            return profiles
        }

        func connection(hostname: String = "localhost", address: SocketAddress? = nil, caSubdirectory: String = "tls",
                        timeout: TimeAmount = .seconds(2)) throws -> LocalPostgres {
            try LocalPostgres(hostname: hostname, address: address ?? SocketAddress(ipAddress: "127.0.0.1", port: port),
                              username: "rowframe_query", database: "rowframe_fixture", password: password,
                              caPath: path("\(caSubdirectory)/ca.pem"), connectTimeout: timeout)
        }
    }
}

private struct EngineRoutingTestProof: Content {
    let proof: String
    let definition: PivotRequest
}

private struct FixtureConnectionSettings: Content, Equatable {
    let profile: WorkspaceConnectionProfile
    let selections: [WorkspaceConnectionSelection]
}

private extension Array where Element == URLQueryItem {
    var query: String {
        var components = URLComponents()
        components.queryItems = filter { $0.value != nil }
        return (components.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B")
    }
}

private extension URLQueryItem {
    var query: String { [self].query }
}

private struct EngineRoutingTestSession: AsyncMiddleware {
    var administrator = false
    var fixedSession: BrowserSession? = nil

    func respond(to request: Request, chainingTo next: any AsyncResponder) async throws -> Response {
        guard let raw = request.headers.first(name: "X-Test-Workspace"), let workspace = FixtureWorkspace(rawValue: raw) else {
            throw Abort(.unauthorized)
        }
        let identity = OIDCIdentity(issuer: workspace.provider.issuer, subject: FixtureAccount.analyst.rawValue)
        let role: WorkspaceRole = request.headers.first(name: "X-Test-Restricted") != nil ? .restrictedAnalyst
            : administrator ? .administrator : .broadAnalyst
        let access = WorkspaceAccess(workspace: workspace.id, identity: identity, displayName: "Fixture analyst",
                                     role: role, summary: workspace.summary)
        request.auth.login(access)
        request.auth.login(fixedSession ?? BrowserSession(id: raw, identity: identity, workspace: workspace.id,
                                                          expiresAt: ContinuousClock.now + .seconds(30), expiry: Task {}))
        return try await next.respond(to: request)
    }
}

private actor ProfileSaveTestGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false
    var isPaused: Bool { continuation != nil }

    func pause() async {
        guard !released else { return }
        await withCheckedContinuation { continuation = $0 }
    }

    func resume() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}

// A local peer confirms the driver reaches each startup stage and closes its connection on failure.
private final class StartupPeer: ChannelInboundHandler {
    enum Phase: CaseIterable { case plaintext, missingALPN, tlsHandshake, authentication }
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    let phase: Phase
    let closed: EventLoopPromise<Bool>
    private var reachedPhase = false
    private var input = ByteBuffer()

    init(phase: Phase, closed: EventLoopPromise<Bool>) {
        self.phase = phase
        self.closed = closed
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var bytes = unwrapInboundIn(data)
        input.writeBuffer(&bytes)
        switch phase {
        case .plaintext:
            guard !reachedPhase, input.getInteger(at: 0, as: UInt8.self) == 22 else { return }
            reachedPhase = true
            let response = context.channel.allocator.buffer(string: "HTTP/1.1 400 Bad Request\r\n\r\n")
            context.writeAndFlush(wrapOutboundOut(response), promise: nil)
        case .missingALPN:
            reachedPhase = false // A server without PostgreSQL ALPN must receive no startup bytes.
        case .tlsHandshake:
            reachedPhase = input.getInteger(at: 0, as: UInt8.self) == 22
        case .authentication:
            reachedPhase = input.getInteger(at: 4, as: UInt32.self) == 196608
        }
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if phase == .missingALPN, let tlsEvent = event as? TLSUserEvent, case .handshakeCompleted = tlsEvent {
            reachedPhase = true
        }
        context.fireUserInboundEventTriggered(event)
    }

    func channelInactive(context: ChannelHandlerContext) {
        closed.succeed(reachedPhase)
        context.fireChannelInactive()
    }
}
