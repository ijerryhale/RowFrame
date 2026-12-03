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
import NIOCore
import NIOPosix
import NIOSSL
import NIOTLS
import PostgresNIO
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
            XCTAssertThrowsError(try profiles.activeProfile(for: workspace.id)) { error in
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
        XCTAssertEqual(try datasets.content.decode(DatasetList.self).datasets.map(\.id), ["postgres-order-details"])
        let pivot = try await send(.POST, "/api/v1/pivots", proposal: [
            "datasetId": "postgres-order-details", "rows": [], "columns": [], "measures": ["row-count"], "filters": [], "inputs": [],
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
        let postgres = try Fixture().connection()
        let rowPolicy = WorkspaceRowPolicy(file: nil, memberships: nil)
        let backend = PostgresWorkspaceDatasets(rowPolicy: rowPolicy, connection: postgres,
                                               sourceRevision: "postgres:rf57-fixture")
        let datasets = WorkspaceDatasets(rowPolicy: rowPolicy, profiles: WorkspaceConnectionProfiles(),
                                         overrides: [FixtureWorkspace.test.id: backend])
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
        let dataset = "postgres-order-details"
        let mysqlList = try await app.sendRequest(.GET, "/api/v1/datasets", headers: mysql)
        XCTAssertEqual(mysqlList.status, .ok)
        XCTAssertEqual(try mysqlList.content.decode(DatasetList.self).datasets.map(\.id), ["order-details", "orders"])
        let postgresList = try await app.sendRequest(.GET, "/api/v1/datasets", headers: postgres)
        XCTAssertEqual(postgresList.status, .ok)
        let summary = try XCTUnwrap(postgresList.content.decode(DatasetList.self).datasets.first)
        XCTAssertEqual(summary.id, dataset)
        XCTAssertEqual(summary.source, .init(schema: "rowframe_fixture", name: "approved_order_details"))

        let detail = try await app.sendRequest(.GET, "/api/v1/datasets/\(dataset)", headers: postgres)
        XCTAssertEqual(detail.status, .ok)
        XCTAssertEqual(try detail.content.get(String.self, at: "measures", 0, "id"), "row-count")
        let wrongPostgres = try await app.sendRequest(.GET, "/api/v1/datasets/order-details", headers: postgres)
        let wrongMySQL = try await app.sendRequest(.GET, "/api/v1/datasets/\(dataset)", headers: mysql)
        XCTAssertEqual(wrongPostgres.status, .notFound)
        XCTAssertEqual(wrongMySQL.status, .notFound)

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
                policy: policy, expected: fixture.rowCounts())
            try await app.asyncShutdown()
        } catch {
            try? await app.asyncShutdown()
            throw error
        }
    }

    private func checkPostgresScope(_ app: Application, broad: HTTPHeaders, restricted: HTTPHeaders, viewer: HTTPHeaders,
                                   nonmember: HTTPHeaders, policy: URL, expected: RowCounts) async throws {
        struct Field: Decodable {
            let id: String
            let allowedPlacements: [String]
        }
        let listPath = "/api/v1/datasets"
        let dataset = "postgres-order-details"
        let detailPath = "\(listPath)/\(dataset)"
        for (headers, fields) in [(broad, ["customer", "product-line"]), (restricted, ["customer"])] {
            let list = try await app.sendRequest(.GET, listPath, headers: headers)
            XCTAssertEqual(list.status, .ok)
            XCTAssertEqual(try list.content.decode(DatasetList.self).datasets.map(\.id), [dataset])
            let detail = try await app.sendRequest(.GET, detailPath, headers: headers)
            XCTAssertEqual(detail.status, .ok)
            let granted = try detail.content.get([Field].self, at: "fields")
            XCTAssertEqual(granted.map(\.id), fields)
            XCTAssertTrue(granted.allSatisfy(\.allowedPlacements.isEmpty))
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
        let unsupportedField = try await app.sendRequest(.GET, detailPath + "/fields/product-line/members", headers: broad)
        XCTAssertEqual(unsupportedField.status, .badRequest)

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
        let verified = try await verifyInitialCount()
        XCTAssertEqual(verified, .noContent)
        // Customer 145 is outside the account's original grant.
        try Data(#"{"fixture":{"fixture-restricted":["141","145"]}}"#.utf8).write(to: policy, options: .atomic)
        let revoked = try await verifyInitialCount()
        XCTAssertEqual(revoked, .notFound)
        let priorCount = try await app.sendRequest(.GET, "/api/v1/pivots/\(initial.queryId)", headers: restricted)
        XCTAssertEqual(priorCount.status, .notFound)
        _ = try await runCount(restricted, matches: expected.narrowed)
        try Data(#"{"fixture":{"fixture-restricted":["145"]}}"#.utf8).write(to: policy, options: .atomic)
        _ = try await runCount(restricted, matches: expected.empty)
    }

    private func completedPivot(_ id: String, app: Application, headers: HTTPHeaders) async throws -> PivotJobStatus {
        let deadline = ContinuousClock.now + .seconds(5)
        repeat {
            let response = try await app.sendRequest(.GET, "/api/v1/pivots/\(id)", headers: headers)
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
        XCTAssertEqual(page1.datasets.first?.id, "postgres-order-details")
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
        XCTAssertTrue(discovered.allSatisfy { $0.kind == "discovered" && $0.metadataOnly == true })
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
        let tooWide = try await app.sendRequest(.GET, "\(route)/\(PostgresCatalogDiscovery.encode(wide))", headers: headers)
        XCTAssertEqual(tooWide.status, .unprocessableEntity)
        XCTAssertEqual(try tooWide.content.decode(APIErrorBody.self).code, "catalog_too_large")
        let unsupportedDetail = try await app.sendRequest(.GET, "\(route)/\(PostgresCatalogDiscovery.encode(unsupported))", headers: headers)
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
            let response = try await app.sendRequest(.GET, "\(route)/\(PostgresCatalogDiscovery.encode(name))", headers: headers)
            XCTAssertEqual(response.status, .notFound, "\(name)")
        }

        var restricted = headers
        restricted.add(name: "X-Test-Restricted", value: "1")
        let scoped = try await app.sendRequest(.GET, route, headers: restricted)
        XCTAssertEqual(try scoped.content.decode(DatasetList.self).datasets.map(\.id), ["postgres-order-details"])
        let scopedDetail = try await app.sendRequest(.GET, "\(route)/\(summary.id)", headers: restricted)
        XCTAssertEqual(scopedDetail.status, .notFound)
        let count = PivotRequest(datasetId: summary.id, rows: [], columns: [], measures: ["row-count"], filters: [], inputs: [])
        let pivot = try await app.sendRequest(.POST, "/api/v1/pivots", headers: headers) { request async throws in
            try request.content.encode(count)
        }
        XCTAssertEqual(pivot.status, .unprocessableEntity)
    }

    private struct CatalogField: Decodable {
        let valueType: String
        let sourceColumn: DatasetSourceColumn
    }

    private func checkPostgresColumns(_ app: Application, headers: HTTPHeaders, table: DatasetSummary, view: DatasetSummary) async throws {
        let detail = try await app.sendRequest(.GET, "/api/v1/datasets/\(table.id)", headers: headers)
        XCTAssertEqual(detail.status, .ok)
        XCTAssertEqual(try detail.content.get(String.self, at: "source", "name"), table.source.name)
        XCTAssertEqual(try detail.content.get(String.self, at: "sourceType"), "table")
        XCTAssertEqual(try detail.content.get(String.self, at: "description"), table.description)
        let fields = try detail.content.get([CatalogField].self, at: "fields")
        XCTAssertEqual(fields.map(\.sourceColumn.name), ["Order ID", "Amount", "label", "is_paid", "shipped_on"])
        XCTAssertEqual(fields.map(\.sourceColumn.position), [1, 2, 3, 4, 5])
        XCTAssertEqual(fields.map(\.valueType), ["integer", "decimal", "text", "boolean", "date"])
        XCTAssertEqual(fields.map(\.sourceColumn.nullable), [false, true, true, false, true])
        XCTAssertEqual(fields.map(\.sourceColumn.dataType), ["bigint", "numeric(12,2)", "character varying(40)", "boolean", "date"])
        XCTAssertEqual(fields.dropFirst().first?.sourceColumn.description, "Amount before tax.")
        let unsupported = try detail.content.get([DatasetSourceColumn].self, at: "unsupportedColumns")
        XCTAssertEqual(unsupported.map(\.name), ["metadata"])
        XCTAssertEqual(unsupported.map(\.dataType), ["jsonb"])
        let viewDetail = try await app.sendRequest(.GET, "/api/v1/datasets/\(view.id)", headers: headers)
        XCTAssertEqual(viewDetail.status, .ok)
        XCTAssertEqual(try viewDetail.content.get(String.self, at: "sourceType"), "view")
        XCTAssertEqual(try viewDetail.content.get([CatalogField].self, at: "fields").map(\.sourceColumn.name), ["Order ID"])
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

    func testCancelsAnActiveServerQueryAndConnectionRecovers() async throws {
        let database = try Fixture().connection()
        let logger = LocalPostgres.driverLogger
        try await database.withConnection(on: loop) { query in
            let backend = try await LocalPostgres.backendIdentity(on: query)
            _ = try await query.query("SET statement_timeout = '8s'", logger: logger).collect()
            async let sleeping: [PostgresRow] = query.query("SELECT pg_catalog.pg_sleep(20)", logger: logger).collect()

            try await database.withConnection(on: loop) { observer in
                let deadline = ContinuousClock.now + .seconds(3)
                while true {
                    let active = try await scalar("""
                        SELECT EXISTS (SELECT 1 FROM pg_catalog.pg_stat_activity
                            WHERE pid = \(backend.pid) AND state = 'active' AND wait_event = 'PgSleep')
                        """, as: Bool.self, on: observer)
                    if active { break }
                    guard ContinuousClock.now < deadline else { throw FixtureFailure.sleepDidNotStart }
                    try await Task.sleep(for: .milliseconds(20))
                }
            }

            let start = ContinuousClock.now
            let signalled = try await database.cancelQuery(backend, on: loop)
            XCTAssertTrue(signalled)
            do {
                _ = try await sleeping
                XCTFail("The sleeping query returned instead of being canceled.")
            } catch let error as PSQLError {
                XCTAssertEqual(error.serverInfo?[.sqlState], "57014")
            }
            XCTAssertLessThan(start.duration(to: .now), .seconds(3))
            let idle = try await database.withConnection(on: loop) { observer in
                try await scalar("SELECT state = 'idle' FROM pg_catalog.pg_stat_activity WHERE pid = \(backend.pid)",
                                 as: Bool.self, on: observer)
            }
            XCTAssertTrue(idle)
            let signalledIdleSession = try await database.cancelQuery(backend, on: loop)
            XCTAssertFalse(signalledIdleSession)
            let recovered = try await scalar("SELECT 1", as: Int32.self, on: query)
            XCTAssertEqual(recovered, 1)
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

    private enum FixtureFailure: Error { case unexpectedConnection, sleepDidNotStart, pivotDidNotComplete, probeDidNotPause }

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
            try JSONSerialization.data(withJSONObject: [[
                "engine": "postgresql", "host": "localhost", "port": port, "address": "127.0.0.1",
                "workspaceProfiles": [workspace.rawValue: [["tlsTrust": "pg-ca", "secretRef": "pg-reader"]]],
            ]]).write(to: network)
            try JSONSerialization.data(withJSONObject: [
                "secrets": ["pg-reader": ["username": "rowframe_query", "passwordFile": path("reporting-password")]],
                "trust": ["pg-ca": path("tls/ca.pem")],
            ]).write(to: resources)
            let profiles = WorkspaceConnectionProfiles(environment: [
                "ROWFRAME_MYSQL_PROFILE_DIR": config.path,
                "ROWFRAME_MYSQL_NETWORK_POLICY_FILE": network.path,
                "ROWFRAME_MYSQL_PROFILE_RESOURCES_FILE": resources.path,
            ])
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
