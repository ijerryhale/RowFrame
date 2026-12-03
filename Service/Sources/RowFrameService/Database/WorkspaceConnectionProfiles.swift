//
//  WorkspaceConnectionProfiles.swift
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
import NIOSSL
import Vapor

struct WorkspaceMySQLConnection: Sendable {
    let profile: MySQLConnectionProfile
    let address: SocketAddress
    let revision: String
    var activation: UUID? = nil

    var workRevision: String { "mysql.\(revision).\(activation?.uuidString ?? "legacy")" }
}

struct WorkspaceMySQLSource: Sendable {
    let connection: WorkspaceMySQLConnection
    let view: MySQLCatalogView

    var revision: String { connection.workRevision }
}

struct WorkspacePostgresConnection: Sendable {
    let profile: PostgresConnectionProfile
    let database: LocalPostgres
    let sourceID: String
    let revision: String
    var activation: UUID? = nil

    var workRevision: String { "postgresql.\(revision).\(activation?.uuidString ?? "legacy")" }
}

struct WorkspaceConnectionActivation: Codable, Equatable, Sendable {
    let profile: WorkspaceConnectionProfile
    let activation: UUID?

    private enum Key: String, CodingKey { case activation }

    init(profile: WorkspaceConnectionProfile, activation: UUID? = nil) {
        self.profile = profile
        self.activation = activation
    }

    init(from decoder: any Decoder) throws {
        profile = try WorkspaceConnectionProfile(from: decoder)
        activation = try decoder.container(keyedBy: Key.self).decodeIfPresent(UUID.self, forKey: .activation)
    }

    func encode(to encoder: any Encoder) throws {
        try profile.encode(to: encoder)
        var fields = encoder.container(keyedBy: Key.self)
        try fields.encodeIfPresent(activation, forKey: .activation)
    }
}

enum WorkspaceConnectionCandidate: Sendable {
    case mysql(WorkspaceMySQLConnection)
    case postgresql(WorkspacePostgresConnection)

    var revision: String {
        switch self {
        case .mysql(let connection): connection.revision
        case .postgresql(let connection): connection.revision
        }
    }
}

struct WorkspaceConnectionProfiles: Sendable {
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
    private let network: WorkspaceNetworkPolicy
    private let resourcesFile: String?
    private let postgresActivationEnabled: Bool
    var curatedDirectory: URL { directory.appendingPathComponent("datasets", isDirectory: true) }
    private var resources: Resources? {
        resourcesFile.flatMap { try? readMySQLSettings(Resources.self, from: URL(fileURLWithPath: $0)) }
    }

    init(environment: [String: String] = ProcessInfo.processInfo.environment) {
        let host = environment["ROWFRAME_MYSQL_HOST"] ?? "127.0.0.1"
        let port = Int(environment["ROWFRAME_MYSQL_PORT"] ?? "3306") ?? 0
        directory = URL(fileURLWithPath: environment["ROWFRAME_MYSQL_PROFILE_DIR"] ?? ".mysql/profiles", isDirectory: true)
        fixtureHost = host
        fixturePort = port
        network = .init(file: environment["ROWFRAME_MYSQL_NETWORK_POLICY_FILE"], fixtureHost: host, fixturePort: port)
        resourcesFile = environment["ROWFRAME_MYSQL_PROFILE_RESOURCES_FILE"]
        postgresActivationEnabled = environment["ROWFRAME_POSTGRES_ACTIVATION_ENABLED"] != "0"
    }

    func activeMySQLConnection(for workspace: WorkspaceID) throws -> WorkspaceMySQLConnection {
        let active = try activeActivation(for: workspace)
        guard case .mysql(let profile) = active.profile else {
            throw MySQLProfileError.engineUnavailable
        }
        return try connection(for: profile, activation: active.activation)
    }

    func activeConnectionProfile(for workspace: WorkspaceID) throws -> WorkspaceConnectionProfile {
        try activeActivation(for: workspace).profile
    }

    func activeActivation(for workspace: WorkspaceID) throws -> WorkspaceConnectionActivation {
        let active: WorkspaceConnectionActivation
        do {
            active = try readMySQLSettings(WorkspaceConnectionActivation.self, from: profileURL(workspace))
            if case .postgresql(let postgres) = active.profile { try Self.validate(postgres) }
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            guard let fixture = workspace.fixture else { throw MySQLProfileError.profileStorageUnavailable }
            return .init(profile: .mysql(fixtureProfile(for: fixture)))
        } catch {
            throw MySQLProfileError.profileStorageUnavailable
        }
        try requireConfiguredSelection(active.profile, for: workspace)
        return active
    }

    func setupSelections(for workspace: WorkspaceID, current: WorkspaceConnectionProfile) -> [WorkspaceConnectionSelection] {
        let configured = (try? network.setupSelections(for: workspace)) ?? []
        var unique: Set<WorkspaceConnectionSelection> = []
        var fixture = workspace.fixture.map { [fixtureProfile(for: $0).selection] } ?? []
        if workspace.fixture != nil, case .mysql = current { fixture.append(current.selection) }
        return (fixture + configured).filter {
            ($0.engine != .postgresql || postgresActivationEnabled) &&
                Self.isReference($0.tlsTrust) && Self.isReference($0.secretRef) && unique.insert($0).inserted
        }
    }

    private func fixtureProfile(for workspace: FixtureWorkspace) -> MySQLConnectionProfile {
        MySQLConnectionProfile(name: "\(workspace.summary.label) MySQL", host: fixtureHost, port: fixturePort,
            database: "rowframe_fixture", tlsTrust: "fixture-ca", secretRef: "fixture-reporting", allowedSchemas: [],
            allowedViews: workspace.id.publishedDatasets.map { $0.view(in: "rowframe_fixture") })
    }

    func source(for workspace: WorkspaceID, dataset: DatasetBinding) throws -> WorkspaceMySQLSource {
        try source(for: activeMySQLConnection(for: workspace), dataset: dataset)
    }

    func source(for connection: WorkspaceMySQLConnection, dataset: DatasetBinding) throws -> WorkspaceMySQLSource {
        let profile = connection.profile
        let view = dataset.view(in: profile.database)
        guard profile.allows(view) else {
            throw MySQLProfileError.sourceNotAllowed
        }
        return WorkspaceMySQLSource(connection: connection, view: view)
    }

    func connection(for profile: MySQLConnectionProfile, activation: UUID? = nil) throws -> WorkspaceMySQLConnection {
        try Self.validate(profile)
        let address = try network.address(for: profile.selection)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        // Saved MySQL join approvals fingerprint the engine-specific profile, without the API envelope.
        let revision = Data(SHA256.hash(data: try encoder.encode(profile) + Data(address.description.utf8))).base64EncodedString()
        return WorkspaceMySQLConnection(profile: profile, address: address, revision: revision, activation: activation)
    }

    func database(for source: WorkspaceMySQLSource) throws -> MySQLFixtureDatabase {
        try MySQLFixtureDatabase(mysql: reportingDatabase(for: source.connection), source: source.view)
    }

    func reportingDatabase(for connection: WorkspaceMySQLConnection) throws -> LocalMySQL {
        let profile = connection.profile
        let resources = self.resources
        let secret = profile.secretRef == "fixture-reporting"
            ? ReportingSecret(username: "rowframe_query", passwordFile: Environment.get("ROWFRAME_MYSQL_QUERY_PASSWORD_FILE") ?? ".mysql/query-password")
            : resources?.secrets[profile.secretRef]
        guard let secret, !secret.username.isEmpty, secret.username != ReportStoreConfiguration.username,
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

    func postgresConnection(_ profile: PostgresConnectionProfile, for workspace: WorkspaceID,
                            activation: UUID? = nil) throws -> WorkspacePostgresConnection {
        try Self.validate(profile)
        guard !profile.allowedSchemas.isEmpty || !profile.allowedViews.isEmpty else { throw MySQLProfileError.sourceNotAllowed }
        let address = try network.address(for: profile.selection)
        try requireConfiguredSelection(.postgresql(profile), for: workspace)
        let resources = self.resources
        guard let secret = resources?.secrets[profile.secretRef], !secret.username.isEmpty,
              secret.username != ReportStoreConfiguration.username, let password = try? LocalMySQL.password(from: secret.passwordFile) else {
            throw MySQLProfileError.credentialsUnavailable
        }
        guard let caPath = resources?.trust[profile.tlsTrust],
              let caData = try? Data(contentsOf: URL(fileURLWithPath: caPath)),
              let trustRoots = try? NIOSSLCertificate.fromPEMBytes(Array(caData)),
              let connection = try? LocalPostgres(hostname: profile.host, address: address, username: secret.username,
                                                  database: profile.database, password: password, trustRoots: trustRoots) else {
            throw MySQLProfileError.trustUnavailable
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        var digest = SHA256()
        digest.update(data: try encoder.encode(WorkspaceConnectionProfile.postgresql(profile)))
        digest.update(data: try encoder.encode([address.description, secret.username, password]))
        digest.update(data: caData)
        // The dataset identity follows the endpoint and database through changes to grants and credentials.
        let endpoint = try encoder.encode(["postgresql", profile.host.lowercased(), String(profile.port),
                                           address.ipAddress ?? address.description, profile.database])
        let sourceID = DiscoveredDatasetID.encode(Data(SHA256.hash(data: endpoint)))
        return .init(profile: profile, database: connection, sourceID: sourceID,
                     revision: Data(digest.finalize()).base64EncodedString(), activation: activation)
    }

    func test(_ profile: MySQLConnectionProfile, for workspace: WorkspaceID, on loop: any EventLoop) async throws -> ConnectionReading {
        try requireConfiguredSelection(.mysql(profile), for: workspace)
        return try await test(probeConnection(for: profile), for: workspace, on: loop)
    }

    func test(_ connection: WorkspaceMySQLConnection, for workspace: WorkspaceID, on loop: any EventLoop) async throws -> ConnectionReading {
        let profile = connection.profile
        let definitions = try await fixtureDatasets(for: workspace, connection: connection, on: loop)
        guard let first = definitions.first else {
            return try await MySQLCatalogDiscovery(mysql: reportingDatabase(for: connection), profile: profile).checkAccess(on: loop)
        }
        let source = WorkspaceMySQLSource(connection: connection, view: first.view(in: profile.database))
        return try await database(for: source).test(definitions, schema: profile.database, on: loop)
    }

    func save(_ profile: MySQLConnectionProfile, for workspace: WorkspaceID, on loop: any EventLoop) async throws -> ConnectionReading {
        let reading = try await test(profile, for: workspace, on: loop)
        try persist(.mysql(profile), for: workspace)
        return reading
    }

    func setupCandidate(_ profile: WorkspaceConnectionProfile, for workspace: WorkspaceID,
                        current: WorkspaceConnectionProfile) throws -> WorkspaceConnectionCandidate {
        switch profile {
        case .mysql(let mysql):
            try requireConfiguredSelection(profile, for: workspace)
            let connection = try probeConnection(for: mysql)
            guard setupSelections(for: workspace, current: current).contains(profile.selection) else {
                throw MySQLProfileError.selectionNotAllowed
            }
            return .mysql(connection)
        case .postgresql(let postgres):
            guard postgresActivationEnabled else { throw MySQLProfileError.engineUnavailable }
            return .postgresql(try postgresConnection(postgres, for: workspace))
        }
    }

    func test(_ candidate: WorkspaceConnectionCandidate, for workspace: WorkspaceID, on loop: any EventLoop) async throws -> ConnectionReading {
        switch candidate {
        case .mysql(let connection): try await test(connection, for: workspace, on: loop)
        case .postgresql(let connection): try await connection.database.probeCatalog(connection.profile, on: loop)
        }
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

    func persist(_ profile: WorkspaceConnectionProfile, for workspace: WorkspaceID) throws {
        try requireConfiguredSelection(profile, for: workspace)
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(WorkspaceConnectionActivation(profile: profile, activation: UUID()))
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

    private func requireConfiguredSelection(_ profile: WorkspaceConnectionProfile, for workspace: WorkspaceID) throws {
        let selection = profile.selection
        if selection.engine == .mysql && workspace.fixture != nil { return }
        guard selection.secretRef != "fixture-reporting", selection.tlsTrust != "fixture-ca",
              try network.setupSelections(for: workspace).contains(selection) else {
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

    static func validate(_ profile: PostgresConnectionProfile) throws {
        let identifiers = [profile.database, profile.schema] + profile.allowedSchemas + profile.allowedViews.flatMap { [$0.schema, $0.view] }
        guard !profile.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, profile.name.utf8.count <= 120,
              isHost(profile.host), (1 ... 65_535).contains(profile.port), isReference(profile.tlsTrust), isReference(profile.secretRef),
              identifiers.allSatisfy(PostgresConnectionProfile.isIdentifier) else {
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
