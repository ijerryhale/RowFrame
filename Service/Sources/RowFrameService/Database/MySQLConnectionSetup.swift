//
//  MySQLConnectionSetup.swift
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

actor MySQLConnectionSetup {
    private struct Settings: Content {
        let profile: MySQLConnectionProfile
        let selections: [MySQLProfileSelection]
    }

    private let profiles: WorkspaceMySQLProfiles
    private static let changed = APIProblem(.conflict, code: "profile_changed",
        message: "The connection settings changed. Reload setup and try again.")

    init(profiles: WorkspaceMySQLProfiles) {
        self.profiles = profiles
    }

    nonisolated func register(on signedIn: any RoutesBuilder) {
        let workspace = signedIn.grouped("workspaces", ":workspaceId")
        workspace.get("catalog", use: catalog)
        let routes = workspace.grouped("connection")
        routes.get(use: read)
        let writable = routes.grouped(RequireCSRF())
        writable.on(.POST, "test", body: .collect(maxSize: "16kb"), use: test)
        writable.on(.PUT, body: .collect(maxSize: "16kb"), use: save)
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
            let profile = try profiles.activeProfile(for: workspace)
            return settings(for: workspace, profile: profile)
        } catch let error as MySQLProfileError {
            throw Self.problem(error)
        }
    }

    private func test(_ request: Request) async throws -> MySQLConnectionReading {
        let (workspace, session) = try authorize(request)
        let profile = try decode(request)
        do {
            let current = try profiles.activeProfile(for: workspace)
            let candidate = try profiles.setupCandidate(profile, for: workspace, current: current)
            let result = try await profiles.test(candidate, for: workspace, on: request.eventLoop)
            try session.requireActive()
            return result
        } catch let error as MySQLProfileError {
            try session.requireActive()
            throw Self.problem(error)
        }
    }

    private func save(_ request: Request) async throws -> Settings {
        let (workspace, session) = try authorize(request)
        let profile = try decode(request)
        do {
            let current = try profiles.activeProfile(for: workspace)
            let candidate = try profiles.setupCandidate(profile, for: workspace, current: current)
            _ = try await profiles.test(candidate, for: workspace, on: request.eventLoop)
            try session.requireActive()
            // Actor isolation keeps the final comparison and activation together across browser saves.
            guard try profiles.activeProfile(for: workspace) == current,
                  try profiles.setupCandidate(profile, for: workspace, current: current).revision == candidate.revision else {
                throw Self.changed
            }
            try profiles.persist(profile, for: workspace)
            return settings(for: workspace, profile: profile)
        } catch let error as MySQLProfileError {
            try session.requireActive()
            throw Self.problem(error)
        }
    }

    private func settings(for workspace: FixtureWorkspace, profile: MySQLConnectionProfile) -> Settings {
        Settings(profile: profile, selections: profiles.setupSelections(for: workspace, current: profile))
    }

    private func authorize(_ request: Request) throws -> (FixtureWorkspace, BrowserSession) {
        let access = try request.auth.require(WorkspaceAccess.self)
        let session = try request.auth.require(BrowserSession.self)
        try session.requireActive()
        guard access.canManageConnection, request.parameters.get("workspaceId") == access.workspace.rawValue else {
            throw APIProblem(.forbidden, code: "connection_setup_forbidden",
                             message: "Connection setup requires administrator access in this workspace.")
        }
        return (access.workspace, session)
    }

    private func decode(_ request: Request) throws -> MySQLConnectionProfile {
        guard let profile = try? request.content.decode(MySQLConnectionProfile.self) else {
            throw Self.problem(.invalidProfile)
        }
        return profile
    }

    private static func problem(_ error: MySQLProfileError) -> APIProblem {
        let status: HTTPResponseStatus
        switch error {
        case .profileStorageUnavailable, .networkPolicyUnavailable: status = .serviceUnavailable
        case .connectionTimedOut: status = .gatewayTimeout
        default: status = .unprocessableEntity
        }
        return APIProblem(status, code: error.rawValue, message: error.message)
    }
}
