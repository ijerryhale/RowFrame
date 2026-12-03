//
//  MySQLWorkspaceQuery.swift
//  RowFrame
//
//  Copyright (c) 2026 Jerry Hale.
//
//  This file is part of RowFrame and is licensed under the GNU Affero
//  General Public License, version 3 only. See LICENSE for the full text.
//
//  SPDX-License-Identifier: AGPL-3.0-only
//

import RowFrameCore
import Vapor

struct MySQLWorkspaceQuery: WorkspaceQueries {
    let source: WorkspaceMySQLSource
    let profiles: WorkspaceConnectionProfiles

    func pivot(_ definition: PivotDefinition, dataset: AuthorizedDataset) throws -> WorkspacePivotPlan {
        let plan = try MySQLPivotPlan(definition, dataset: dataset)
        let budget: PivotBudgetFailure?
        if case .overBudget(let failure) = plan.execution { budget = failure } else { budget = nil }
        return .init(permissions: plan.permissions, budgetFailure: budget, proofColumns: plan.fixtureReadColumns) {
            let database = try database()
            return { control, loop, logger in
                let reading = try await database.read(plan, on: loop, logger: logger, control: control)
                return PivotReading(result: reading.result, counts: reading.counts)
            }
        }
    }

    func search(field: FieldID, query: String, cursor: String?, limit: Int, owner: String, dataset: AuthorizedDataset,
                inputs: [PivotInput], transport: [PivotRequest.Input]?) throws -> WorkspaceMemberSearch {
        if transport != nil { try dataset.catalog.validateInputs(inputs) }
        let scope = try MySQLPivotSQL.predicates(for: dataset, inputs: inputs)
        let plan: MySQLMemberSearch
        do {
            plan = try MySQLMemberSearch(field: field, query: query, cursor: cursor, limit: limit, owner: owner,
                                         dataset: dataset, scope: scope, inputs: transport)
        } catch {
            throw WorkspaceMemberSearch.invalidParameters
        }
        let database = try database()
        return .init(permissions: plan.permissions) { control, loop, logger in
            try await database.search(plan, on: loop, logger: logger, control: control)
        }
    }

    func profile(_ fields: [String], inputs: [PivotInput], dataset: AuthorizedDataset) throws -> WorkspaceFieldProfile {
        try dataset.catalog.validateInputs(inputs)
        let scope = try MySQLPivotSQL.predicates(for: dataset, inputs: inputs)
        let plan = try MySQLFieldProfile(ids: fields, dataset: dataset, scope: scope)
        let read: WorkspaceRead<FieldProfileResponse>?
        if let database = try? database() {
            read = { control, loop, logger in
                try await database.profile(plan, on: loop, logger: logger, control: control)
            }
        } else {
            read = nil
        }
        return .init(permissions: plan.permissions, statementMilliseconds: MySQLFieldProfile.statementMilliseconds, read: read)
    }

    func canStillRead(_ columns: [String], on loop: any EventLoop) async throws -> Bool {
        let parameters = MySQLCatalogDiscovery.Parameters(schema: source.view.schema, source: source.view.view, cursor: nil, limit: 1)
        let page = try await Self.discover(source.connection, profiles: profiles) {
            try await $0.read(parameters, includeKeys: false, on: loop)
        }
        guard let metadata = page.sources.first, metadata.kind == .view else { return false }
        return Set(columns).isSubset(of: Set(metadata.columns.map(\.name)))
    }

    static func discover<Result>(_ connection: WorkspaceMySQLConnection, profiles: WorkspaceConnectionProfiles,
                                 cursorScope: String? = nil,
                                 _ read: (MySQLCatalogDiscovery) async throws -> Result) async throws -> Result {
        do {
            let discovery = try MySQLCatalogDiscovery(mysql: profiles.reportingDatabase(for: connection), profile: connection.profile,
                                                       cursorScope: cursorScope)
            return try await read(discovery)
        } catch let problem as APIProblem {
            throw problem
        } catch MySQLProfileError.connectionTimedOut {
            throw APIProblem(.gatewayTimeout, code: "catalog_timeout", message: "MySQL could not read the source metadata in time. Try again.")
        } catch {
            throw MySQLProfileError.queryUnavailable
        }
    }

    private func database() throws -> MySQLFixtureDatabase {
        do {
            return try profiles.database(for: source)
        } catch {
            throw MySQLProfileError.queryUnavailable
        }
    }
}
