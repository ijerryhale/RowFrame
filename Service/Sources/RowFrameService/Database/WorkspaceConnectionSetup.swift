//
//  WorkspaceConnectionSetup.swift
//  RowFrame
//
//  Copyright (c) 2026 Jerry Hale.
//
//  This file is part of RowFrame and is licensed under the GNU Affero
//  General Public License, version 3 only. See LICENSE for the full text.
//
//  SPDX-License-Identifier: AGPL-3.0-only
//

import Vapor

actor WorkspaceConnectionSetup {
    typealias Probe = @Sendable (WorkspaceConnectionCandidate, WorkspaceID, any EventLoop) async throws -> ConnectionReading

    private struct Settings: Content {
        let profile: WorkspaceConnectionProfile
        let selections: [WorkspaceConnectionSelection]
    }

    private let profiles: WorkspaceConnectionProfiles
    private let probe: Probe
    private var saveGenerations: [WorkspaceID: UInt64] = [:]
    private static let changed = APIProblem(.conflict, code: "profile_changed",
        message: "The connection settings changed. Reload setup and try again.")

    init(profiles: WorkspaceConnectionProfiles, probe: Probe? = nil) {
        self.profiles = profiles
        self.probe = probe ?? { try await profiles.test($0, for: $1, on: $2) }
    }

    nonisolated func register(on signedIn: any RoutesBuilder) {
        let workspace = signedIn.grouped("workspaces", ":workspaceId")
        workspace.get("catalog", use: catalog)
        let routes = workspace.grouped("connection")
        routes.get(use: read)
        routes.on(.POST, "test", body: .collect(maxSize: "16kb"), use: test)
        routes.on(.PUT, body: .collect(maxSize: "16kb"), use: save)
    }

    private func catalog(_ request: Request) async throws -> MySQLCatalogDiscovery.Page {
        let (workspace, session) = try authorize(request)
        guard let parameters = try? request.query.decode(MySQLCatalogDiscovery.Parameters.self) else {
            throw MySQLCatalogDiscovery.invalidParameters
        }
        do {
            let active = try profiles.activeProfile(for: workspace)
            let connection = try profiles.connection(for: active)
            let discovery = try MySQLCatalogDiscovery(mysql: profiles.reportingDatabase(for: connection), profile: active)
            let page = try await discovery.read(parameters, on: request.eventLoop)
            try session.requireActive()
            let current = try profiles.activeProfile(for: workspace)
            guard try profiles.connection(for: current).revision == connection.revision else { throw Self.changed }
            return page
        } catch MySQLProfileError.connectionTimedOut {
            try session.requireActive()
            throw APIProblem(.gatewayTimeout, code: "catalog_timeout", message: "The MySQL catalog read timed out. Narrow the request and try again.")
        } catch let problem as APIProblem {
            try session.requireActive()
            throw problem
        } catch {
            try session.requireActive()
            throw APIProblem(.serviceUnavailable, code: "catalog_unavailable",
                             message: "The workspace MySQL catalog could not be read. Check the active connection and grants.")
        }
    }

    private func read(_ request: Request) async throws -> Settings {
        let (workspace, _) = try authorize(request)
        do {
            let profile = try profiles.activeConnectionProfile(for: workspace)
            return settings(for: workspace, profile: profile)
        } catch let error as MySQLProfileError {
            throw Self.problem(error)
        }
    }

    private func test(_ request: Request) async throws -> ConnectionReading {
        let (workspace, session) = try authorize(request)
        let proposed = try decode(request)
        do {
            let current = try profiles.activeConnectionProfile(for: workspace)
            let candidate = try profiles.setupCandidate(proposed, for: workspace, current: current)
            let result = try await probe(candidate, workspace, request.eventLoop)
            try session.requireActive()
            return result
        } catch let error as MySQLProfileError {
            try session.requireActive()
            throw Self.problem(error, engine: proposed.selection.engine)
        }
    }

    private func save(_ request: Request) async throws -> Settings {
        let (workspace, session) = try authorize(request)
        let profile = try decode(request)
        let generation = saveGenerations[workspace, default: 0]
        do {
            let current = try profiles.activeConnectionProfile(for: workspace)
            let candidate = try profiles.setupCandidate(profile, for: workspace, current: current)
            _ = try await probe(candidate, workspace, request.eventLoop)
            try session.requireActive()
            // Actor isolation keeps the final comparison and activation together across browser saves.
            guard saveGenerations[workspace, default: 0] == generation,
                  (try? profiles.activeConnectionProfile(for: workspace)) == current,
                  (try? profiles.setupCandidate(profile, for: workspace, current: current).revision) == candidate.revision else {
                throw Self.changed
            }
            try profiles.persist(profile, for: workspace)
            saveGenerations[workspace, default: 0] &+= 1
            return settings(for: workspace, profile: profile)
        } catch let error as MySQLProfileError {
            try session.requireActive()
            throw Self.problem(error, engine: profile.selection.engine)
        }
    }

    private func settings(for workspace: WorkspaceID, profile: WorkspaceConnectionProfile) -> Settings {
        Settings(profile: profile, selections: profiles.setupSelections(for: workspace, current: profile))
    }

    private func authorize(_ request: Request) throws -> (WorkspaceID, BrowserSession) {
        let access = try request.auth.require(WorkspaceAccess.self)
        let session = try request.auth.require(BrowserSession.self)
        try session.requireActive()
        guard access.canManageConnection, request.parameters.get("workspaceId") == access.workspace.rawValue else {
            throw APIProblem(.forbidden, code: "connection_setup_forbidden",
                             message: "Connection setup requires administrator access in this workspace.")
        }
        return (access.workspace, session)
    }

    private func decode(_ request: Request) throws -> WorkspaceConnectionProfile {
        guard let profile = try? request.content.decode(WorkspaceConnectionProfile.self) else {
            throw Self.problem(.invalidProfile)
        }
        if case .postgresql(let postgres) = profile {
            do { try WorkspaceConnectionProfiles.validate(postgres) }
            catch { throw Self.problem(.invalidProfile) }
        }
        return profile
    }

    private static func problem(_ error: MySQLProfileError, engine: ConnectionEngine = .mysql) -> APIProblem {
        let status: HTTPResponseStatus
        switch error {
        case .profileStorageUnavailable, .networkPolicyUnavailable: status = .serviceUnavailable
        case .connectionTimedOut: status = .gatewayTimeout
        default: status = .unprocessableEntity
        }
        let message: String
        switch (engine, error) {
        case (.postgresql, .targetNotAllowed): message = "The PostgreSQL host and port are outside the approved network policy."
        case (.postgresql, .trustUnavailable): message = "Check the server-side PostgreSQL CA reference."
        case (.postgresql, .tlsVerificationFailed): message = "Verify the PostgreSQL certificate chain and hostname."
        case (.postgresql, .connectionTimedOut): message = "PostgreSQL did not respond within the connection test limit."
        case (.postgresql, .connectionFailed): message = "Check that PostgreSQL is reachable and accepts the reporting credentials."
        case (.postgresql, .sourceUnavailable): message = "Check that the reporting account can use the selected PostgreSQL schema and read the approved sources."
        default: message = error.message
        }
        return APIProblem(status, code: error.rawValue, message: message)
    }
}
