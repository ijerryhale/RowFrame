//
//  FixtureWorkspace.swift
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

enum FixtureAccount: String, Sendable {
    case developmentAdmin = "fixture-admin"
    case testAdmin = "fixture-test-admin"
    case analyst = "fixture-analyst"
    case restricted = "fixture-restricted"
    case peer = "fixture-peer"
    case viewer = "fixture-viewer"
    case outsider = "fixture-outsider"

    var displayName: String {
        switch self {
        case .developmentAdmin: "Fixture Development administrator"
        case .testAdmin: "Fixture Test administrator"
        case .analyst: "Fixture analyst"
        case .restricted: "Fixture restricted analyst"
        case .peer: "Fixture peer analyst"
        case .viewer: "Fixture viewer"
        case .outsider: "Fixture outsider"
        }
    }
}

enum FixtureRole: String, Codable, Sendable {
    case administrator, broadAnalyst, restrictedAnalyst, viewer
}

struct WorkspaceAccess: Authenticatable, Sendable {
    let workspace: FixtureWorkspace
    let identity: OIDCIdentity
    let account: FixtureAccount
    let role: FixtureRole

    var canManageConnection: Bool { role == .administrator }
}

enum FixtureWorkspace: String, CaseIterable, Sendable {
    case development = "fixture"
    case test = "fixture-test"

    var summary: WorkspaceSummary {
        switch self {
        case .development: .init(id: rawValue, label: "Fixture workspace", environment: .development)
        case .test: .init(id: rawValue, label: "Fixture verification workspace", environment: .test)
        }
    }

    var provider: DevelopmentOIDC.Provider {
        switch self {
        case .development: .init(port: 8444, clientID: "rowframe-local")
        case .test: .init(port: 8445, clientID: "rowframe-test")
        }
    }

    func access(for identity: OIDCIdentity) -> WorkspaceAccess? {
        guard identity.issuer == provider.issuer, let account = FixtureAccount(rawValue: identity.subject) else { return nil }
        let role: FixtureRole
        switch (self, account) {
        case (.development, .developmentAdmin), (.test, .testAdmin): role = .administrator
        case (_, .analyst), (.development, .peer): role = .broadAnalyst
        case (.development, .restricted): role = .restrictedAnalyst
        case (.development, .viewer): role = .viewer
        default: return nil
        }
        return WorkspaceAccess(workspace: self, identity: identity, account: account, role: role)
    }
}

struct WorkspaceSummary: Content {
    enum Environment: String, Codable, Sendable { case development, test, production }

    let id: String
    let label: String
    let environment: Environment
}
