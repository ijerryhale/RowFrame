//
//  WorkspaceRowPolicy.swift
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
import Vapor

enum WorkspaceRowScope: Codable, Equatable, Sendable {
    case all
    case customers([UInt64])
}

struct PivotPermissions: Codable, Equatable, Sendable {
    let workspace: String
    let dataset: String
    let definitionRevision: String
    let sourceRevision: String
    let role: WorkspaceRole
    let rows: WorkspaceRowScope
    let policyRevision: String?
}

struct WorkspaceRowPolicy: Sendable {
    private static let restrictedCustomers: [UInt64] = [124, 141]
    // Fixed accounts and the generated retailer ID range in Database/fixture.sql.
    static let fixtureCustomers = Set<UInt64>(1000...1047).union([124, 141, 145])

    let file: String?
    let memberships: WorkspaceMemberships?

    struct Scope: Sendable {
        let rows: WorkspaceRowScope
        let revision: String?
    }

    func scope(for access: WorkspaceAccess) throws -> Scope {
        if let memberships {
            let current: WorkspaceMemberships.Membership?
            do {
                current = try memberships.membership(for: access.identity, in: access.workspace)
            } catch {
                throw Self.unavailable
            }
            guard let current, current.role == access.role else { throw WorkspaceDatasets.sourceUnavailable }
            return Scope(rows: current.scope, revision: nil)
        }
        let assignedCustomers = access.role == .restrictedAnalyst ? Self.restrictedCustomers : nil
        var customers = assignedCustomers
        var revision: String?
        if let file {
            do {
                let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: file))
                defer { try? handle.close() }
                let limit = 16_384
                let attributes = try FileManager.default.attributesOfItem(atPath: file)
                guard let modified = attributes[.modificationDate] as? Date,
                      let data = try handle.read(upToCount: limit + 1), data.count <= limit else { throw Self.unavailable }
                let grants = try JSONDecoder().decode([String: [String: [String]]].self, from: data)
                if let override = grants[access.workspace.rawValue]?[access.identity.subject] {
                    let allowed = try Set(override.map { text in
                        guard let id = UInt64(text), String(id) == text else { throw Self.unavailable }
                        return id
                    })
                    customers = assignedCustomers.map { $0.filter(allowed.contains) } ?? allowed.sorted()
                }
                let digest = Data(SHA256.hash(data: data)).base64EncodedString()
                revision = "\(modified.timeIntervalSince1970):\(digest)"
            } catch {
                throw Self.unavailable
            }
        }
        return Scope(rows: customers.map(WorkspaceRowScope.customers) ?? .all, revision: revision)
    }

    func permissions(for access: WorkspaceAccess, dataset: DatasetBinding, sourceRevision: String) throws -> PivotPermissions {
        let scope = try scope(for: access)
        switch dataset.rowPolicy {
        case .customers:
            guard dataset.customerColumn != nil else { throw Self.unavailable }
        case .unrestricted:
            guard scope.rows == .all else { throw WorkspaceDatasets.sourceUnavailable }
        }
        return PivotPermissions(workspace: access.workspace.rawValue, dataset: dataset.id, definitionRevision: dataset.revision,
                                sourceRevision: sourceRevision, role: access.role, rows: scope.rows, policyRevision: scope.revision)
    }

    private static let unavailable = APIProblem(.serviceUnavailable, code: "row_policy_unavailable",
                                                message: "Row permissions are unavailable. Try again.")
}
