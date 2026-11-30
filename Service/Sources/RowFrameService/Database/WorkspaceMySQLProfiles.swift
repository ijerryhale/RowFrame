//
//  WorkspaceMySQLProfiles.swift
//  RowFrame
//
//  Copyright (c) 2026 Jerry Hale.
//
//  This file is part of RowFrame and is licensed under the GNU Affero
//  General Public License, version 3 only. See LICENSE for the full text.
//
//  SPDX-License-Identifier: AGPL-3.0-only
//

import Crypto
import Foundation
import NIOCore
import Vapor

struct WorkspaceMySQLConnection: Sendable {
    let profile: MySQLConnectionProfile
    let address: SocketAddress
    let revision: String
}

struct WorkspaceMySQLSource: Sendable {
    let connection: WorkspaceMySQLConnection
    let view: MySQLCatalogView

    var revision: String { connection.revision }
}

struct WorkspaceMySQLProfiles: Sendable {
    private struct ReportingSecret: Decodable {
        let username: String
        let passwordFile: String
    }

    private struct Resources: Decodable {
        let secrets: [String: ReportingSecret]
        let trust: [String: String]
    }

    private let directory: URL
    private let fixtureHost: String
    private let fixturePort: Int
    private let network: MySQLNetworkPolicy
    private let resourcesFile: String?
    var curatedDirectory: URL { directory.appendingPathComponent("datasets", isDirectory: true) }

    init() {
        let host = Environment.get("ROWFRAME_MYSQL_HOST") ?? "127.0.0.1"
        let port = Int(Environment.get("ROWFRAME_MYSQL_PORT") ?? "3306") ?? 0
        directory = URL(fileURLWithPath: Environment.get("ROWFRAME_MYSQL_PROFILE_DIR") ?? ".mysql/profiles", isDirectory: true)
        fixtureHost = host
        fixturePort = port
        network = .init(file: Environment.get("ROWFRAME_MYSQL_NETWORK_POLICY_FILE"), fixtureHost: host, fixturePort: port)
        resourcesFile = Environment.get("ROWFRAME_MYSQL_PROFILE_RESOURCES_FILE")
    }

    func activeProfile(for workspace: WorkspaceID) throws -> MySQLConnectionProfile {
        let profile: MySQLConnectionProfile
        do {
            profile = try readMySQLSettings(MySQLConnectionProfile.self, from: profileURL(workspace))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            guard let fixture = workspace.fixture else { throw MySQLProfileError.profileStorageUnavailable }
            return fixtureProfile(for: fixture)
        } catch {
            throw MySQLProfileError.profileStorageUnavailable
        }
        try requireConfiguredSelection(profile, for: workspace)
        return profile
    }

    func setupSelections(for workspace: WorkspaceID, current: MySQLConnectionProfile) -> [MySQLProfileSelection] {
        let configured = (try? network.setupSelections(for: workspace)) ?? []
        var unique: Set<MySQLProfileSelection> = []
        let fixture = workspace.fixture.map { [fixtureProfile(for: $0).selection, current.selection] } ?? []
        return (fixture + configured).filter {
            Self.isReference($0.tlsTrust) && Self.isReference($0.secretRef) && unique.insert($0).inserted
        }
    }

    private func fixtureProfile(for workspace: FixtureWorkspace) -> MySQLConnectionProfile {
        MySQLConnectionProfile(name: "\(workspace.summary.label) MySQL", host: fixtureHost, port: fixturePort,
            database: "rowframe_fixture", tlsTrust: "fixture-ca", secretRef: "fixture-reporting", allowedSchemas: [],
            allowedViews: workspace.id.publishedDatasets.map { $0.view(in: "rowframe_fixture") })
    }

    func source(for workspace: WorkspaceID, dataset: DatasetBinding) throws -> WorkspaceMySQLSource {
        try source(for: activeProfile(for: workspace), dataset: dataset)
    }

    func source(for profile: MySQLConnectionProfile, dataset: DatasetBinding) throws -> WorkspaceMySQLSource {
        let connection = try connection(for: profile)
        let view = dataset.view(in: profile.database)
        guard profile.allows(view) else {
            throw MySQLProfileError.sourceNotAllowed
        }
        return WorkspaceMySQLSource(connection: connection, view: view)
    }

    func connection(for profile: MySQLConnectionProfile) throws -> WorkspaceMySQLConnection {
        try Self.validate(profile)
        let address = try network.address(for: profile)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let revision = Data(SHA256.hash(data: try encoder.encode(profile) + Data(address.description.utf8))).base64EncodedString()
        return WorkspaceMySQLConnection(profile: profile, address: address, revision: revision)
    }

    func database(for source: WorkspaceMySQLSource) throws -> MySQLFixtureDatabase {
        try MySQLFixtureDatabase(mysql: reportingDatabase(for: source.connection), source: source.view)
    }

    func reportingDatabase(for connection: WorkspaceMySQLConnection) throws -> LocalMySQL {
        let profile = connection.profile
        let resources = resourcesFile.flatMap { try? readMySQLSettings(Resources.self, from: URL(fileURLWithPath: $0)) }
        let secret = profile.secretRef == "fixture-reporting"
            ? ReportingSecret(username: "rowframe_query", passwordFile: Environment.get("ROWFRAME_MYSQL_QUERY_PASSWORD_FILE") ?? ".mysql/query-password")
            : resources?.secrets[profile.secretRef]
        guard let secret, !secret.username.isEmpty, secret.username != MySQLReportStore.username,
              let password = try? LocalMySQL.password(from: secret.passwordFile) else {
            throw MySQLProfileError.credentialsUnavailable
        }
        let caPath = profile.tlsTrust == "fixture-ca"
            ? (Environment.get("ROWFRAME_MYSQL_CA") ?? ".mysql/tls/ca.pem")
            : resources?.trust[profile.tlsTrust]
        guard let caPath, let tls = try? LocalMySQL.verifiedTLS(caPath: caPath) else {
            throw MySQLProfileError.trustUnavailable
        }
        return LocalMySQL(host: profile.host, port: profile.port, username: secret.username, database: profile.database,
                          password: password, tls: tls, address: connection.address)
    }

    func test(_ profile: MySQLConnectionProfile, for workspace: WorkspaceID, on loop: any EventLoop) async throws -> MySQLConnectionReading {
        try requireConfiguredSelection(profile, for: workspace)
        return try await test(probeConnection(for: profile), for: workspace, on: loop)
    }

    func test(_ connection: WorkspaceMySQLConnection, for workspace: WorkspaceID, on loop: any EventLoop) async throws -> MySQLConnectionReading {
        let profile = connection.profile
        let definitions = try await fixtureDatasets(for: workspace, connection: connection, on: loop)
        guard let first = definitions.first else {
            return try await MySQLCatalogDiscovery(mysql: reportingDatabase(for: connection), profile: profile).checkAccess(on: loop)
        }
        let source = WorkspaceMySQLSource(connection: connection, view: first.view(in: profile.database))
        return try await database(for: source).test(definitions, schema: profile.database, on: loop)
    }

    func save(_ profile: MySQLConnectionProfile, for workspace: WorkspaceID, on loop: any EventLoop) async throws -> MySQLConnectionReading {
        let reading = try await test(profile, for: workspace, on: loop)
        try persist(profile, for: workspace)
        return reading
    }

    func setupCandidate(_ profile: MySQLConnectionProfile, for workspace: WorkspaceID,
                        current: MySQLConnectionProfile) throws -> WorkspaceMySQLConnection {
        try requireConfiguredSelection(profile, for: workspace)
        let connection = try probeConnection(for: profile)
        guard setupSelections(for: workspace, current: current).contains(profile.selection) else {
            throw MySQLProfileError.selectionNotAllowed
        }
        return connection
    }

    func fixtureDatasets(
        for workspace: WorkspaceID, connection: WorkspaceMySQLConnection, on loop: any EventLoop
    ) async throws -> [DatasetBinding] {
        let profile = connection.profile
        let definitions = workspace.publishedDatasets
        let implicit = definitions.filter { !profile.allowedViews.contains($0.view(in: profile.database)) }
        guard profile.allowedSchemas.contains(profile.database), !implicit.isEmpty else {
            return definitions.filter { profile.allowedViews.contains($0.view(in: profile.database)) }
        }
        let discovery = try MySQLCatalogDiscovery(mysql: reportingDatabase(for: connection), profile: profile)
        let sources = implicit.map { MySQLCatalogDiscovery.SourceName(schema: profile.database, name: $0.viewName) }
        let settings = MySQLCatalogDiscovery.Parameters(schema: profile.database, source: nil, cursor: nil, limit: sources.count)
        let page = try await discovery.read(settings, includeKeys: false, only: sources, on: loop)
        let visible = Set(page.sources.filter { $0.kind == .view }.map(\.name))
        return definitions.filter {
            profile.allowedViews.contains($0.view(in: profile.database)) || visible.contains($0.viewName)
        }
    }

    private func probeConnection(for profile: MySQLConnectionProfile) throws -> WorkspaceMySQLConnection {
        guard !profile.allowedSchemas.isEmpty || !profile.allowedViews.isEmpty else {
            try Self.validate(profile)
            throw MySQLProfileError.sourceNotAllowed
        }
        return try connection(for: profile)
    }

    func persist(_ profile: MySQLConnectionProfile, for workspace: WorkspaceID) throws {
        try requireConfiguredSelection(profile, for: workspace)
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(profile)
            guard data.count <= 16_384 else { throw MySQLProfileError.invalidProfile }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try data.write(to: profileURL(workspace), options: .atomic)
        } catch let error as MySQLProfileError {
            throw error
        } catch {
            throw MySQLProfileError.profileStorageUnavailable
        }
    }

    private func profileURL(_ workspace: WorkspaceID) -> URL {
        directory.appendingPathComponent(workspace.rawValue + ".json", isDirectory: false)
    }

    private func requireConfiguredSelection(_ profile: MySQLConnectionProfile, for workspace: WorkspaceID) throws {
        guard workspace.fixture == nil else { return }
        guard profile.secretRef != "fixture-reporting", profile.tlsTrust != "fixture-ca",
              try network.setupSelections(for: workspace).contains(profile.selection) else {
            throw MySQLProfileError.selectionNotAllowed
        }
    }

    private static func validate(_ profile: MySQLConnectionProfile) throws {
        guard !profile.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, profile.name.utf8.count <= 120,
              isHost(profile.host), (1 ... 65_535).contains(profile.port),
              MySQLCatalogView.isIdentifier(profile.database), isReference(profile.tlsTrust), isReference(profile.secretRef),
              profile.allowedSchemas.allSatisfy(MySQLCatalogView.isIdentifier),
              profile.allowedViews.allSatisfy({ MySQLCatalogView.isIdentifier($0.schema) && MySQLCatalogView.isIdentifier($0.view) }) else {
            throw MySQLProfileError.invalidProfile
        }
    }

    private static func isReference(_ value: String) -> Bool {
        MySQLCatalogView.isIdentifier(value.replacingOccurrences(of: "-", with: "_"))
    }

    private static func isHost(_ value: String) -> Bool {
        guard (1 ... 253).contains(value.utf8.count) else { return false }
        if (try? SocketAddress(ipAddress: value, port: 0)) != nil { return true }
        return value.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { label in
            (1 ... 63).contains(label.utf8.count) && label.first != "-" && label.last != "-" && label.utf8.allSatisfy {
                (48 ... 57).contains($0) || (65 ... 90).contains($0) || (97 ... 122).contains($0) || $0 == 45
            }
        }
    }
}
