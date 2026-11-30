//
//  WorkspaceMemberships.swift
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

struct WorkspaceMemberships: Sendable {
    struct RestrictedSource: Decodable, Sendable {
        let source: MySQLCatalogDiscovery.SourceName
        let customerColumn: String
        let restrictedColumns: [String]

        var isValid: Bool {
            MySQLCatalogView.isIdentifier(source.schema) && MySQLCatalogView.isIdentifier(source.name) &&
                MySQLCatalogView.isIdentifier(customerColumn) && !restrictedColumns.isEmpty &&
                restrictedColumns.allSatisfy(MySQLCatalogView.isIdentifier) &&
                Set(restrictedColumns).count == restrictedColumns.count
        }
    }

    struct Workspace: Decodable, Sendable {
        let id: String
        let label: String
        let environment: WorkspaceSummary.Environment
        let restrictedSources: [RestrictedSource]?

        var summary: WorkspaceSummary { .init(id: id, label: label, environment: environment) }
    }

    private struct Member: Decodable {
        let workspace: String
        let issuer: String
        let subject: String
        let displayName: String
        let role: WorkspaceRole
        let customerIDs: [String]?

        var scope: WorkspaceRowScope? {
            guard role == .restrictedAnalyst else { return customerIDs == nil ? .all : nil }
            guard let customerIDs else { return nil }
            let ids = customerIDs.compactMap(UInt64.init)
            guard zip(ids, customerIDs).allSatisfy({ String($0.0) == $0.1 }),
                  ids.count == customerIDs.count, Set(ids).count == ids.count else { return nil }
            return .customers(ids.sorted())
        }
    }

    struct Membership: Sendable {
        let displayName: String
        let role: WorkspaceRole
        let scope: WorkspaceRowScope
    }

    let workspaces: [WorkspaceID: Workspace]
    private let file: URL
    private let issuer: String

    init(workspaces: [Workspace], file: String, issuer: String) throws {
        var byID: [WorkspaceID: Workspace] = [:]
        guard !workspaces.isEmpty else { throw Self.invalid }
        for workspace in workspaces {
            let restricted = workspace.restrictedSources ?? []
            guard let id = WorkspaceID(rawValue: workspace.id), id.fixture == nil, byID[id] == nil,
                  Self.validLabel(workspace.label), restricted.allSatisfy(\.isValid),
                  Set(restricted.map(\.source)).count == restricted.count else { throw Self.invalid }
            byID[id] = workspace
        }
        self.workspaces = byID
        self.file = URL(fileURLWithPath: file)
        self.issuer = issuer
        _ = try load()
    }

    func membership(for identity: OIDCIdentity, in workspace: WorkspaceID) throws -> Membership? {
        guard identity.issuer.utf8.elementsEqual(issuer.utf8), Self.validSubject(identity.subject) else { return nil }
        return try load()[workspace]?[identity.subject]
    }

    private func load() throws -> [WorkspaceID: [String: Membership]] {
        guard let members = try? readMySQLSettings([Member].self, from: file) else { throw Self.invalid }
        var indexed: [WorkspaceID: [String: Membership]] = [:]
        for member in members {
            guard let workspace = WorkspaceID(rawValue: member.workspace), workspaces[workspace] != nil,
                  member.issuer.utf8.elementsEqual(issuer.utf8), Self.validSubject(member.subject),
                  Self.validLabel(member.displayName), let scope = member.scope,
                  indexed[workspace]?[member.subject] == nil else { throw Self.invalid }
            indexed[workspace, default: [:]][member.subject] = .init(displayName: member.displayName,
                                                                     role: member.role, scope: scope)
        }
        return indexed
    }

    private static func validSubject(_ value: String) -> Bool {
        (1...255).contains(value.utf8.count) && value.utf8.allSatisfy { (33...126).contains($0) }
    }

    private static func validLabel(_ value: String) -> Bool {
        value.utf8.count <= 120 && !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private static let invalid = StartupError("Invalid workspace or membership configuration. See the local development guide.")
}
