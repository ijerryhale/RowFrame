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

struct WorkspaceID: RawRepresentable, Hashable, Sendable {
    let rawValue: String

    init?(rawValue: String) {
        guard (1...64).contains(rawValue.utf8.count), rawValue.utf8.first != 45,
              rawValue.utf8.allSatisfy({ (48...57).contains($0) || (97...122).contains($0) || $0 == 45 }) else { return nil }
        self.rawValue = rawValue
    }

    var fixture: FixtureWorkspace? { FixtureWorkspace(rawValue: rawValue) }
}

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

enum WorkspaceRole: String, Codable, Sendable {
    case administrator, broadAnalyst, restrictedAnalyst, viewer
}

struct WorkspaceAccess: Authenticatable, Sendable {
    let workspace: WorkspaceID
    let identity: OIDCIdentity
    let displayName: String
    let role: WorkspaceRole
    let summary: WorkspaceSummary

    var canManageConnection: Bool { role == .administrator }
}

enum FixtureWorkspace: String, CaseIterable, Sendable {
    case development = "fixture"
    case test = "fixture-test"

    var id: WorkspaceID { WorkspaceID(rawValue: rawValue)! }

    var summary: WorkspaceSummary {
        switch self {
        case .development: .init(id: rawValue, label: "Fixture workspace", environment: .development)
        case .test: .init(id: rawValue, label: "Fixture verification workspace", environment: .test)
        }
    }

    var provider: BrowserOIDC.Provider {
        let port: Int
        let clientID: String
        switch self {
        case .development: (port, clientID) = (8444, "rowframe-local")
        case .test: (port, clientID) = (8445, "rowframe-test")
        }
        let issuer = "https://127.0.0.1:\(port)"
        return .init(issuer: issuer, clientID: clientID, authorizationEndpoint: issuer + "/auth",
                     tokenEndpoint: issuer + "/token", jwksURI: issuer + "/jwks", requireCallbackIssuer: true)
    }

    func access(for identity: OIDCIdentity) -> WorkspaceAccess? {
        guard identity.issuer == provider.issuer, let account = FixtureAccount(rawValue: identity.subject) else { return nil }
        let role: WorkspaceRole
        switch (self, account) {
        case (.development, .developmentAdmin), (.test, .testAdmin): role = .administrator
        case (_, .analyst), (.development, .peer): role = .broadAnalyst
        case (.development, .restricted): role = .restrictedAnalyst
        case (.development, .viewer): role = .viewer
        default: return nil
        }
        return WorkspaceAccess(workspace: id, identity: identity, displayName: account.displayName, role: role, summary: summary)
    }
}

struct WorkspaceSummary: Content {
    enum Environment: String, Codable, Sendable { case development, test, production }

    let id: String
    let label: String
    let environment: Environment
}
