//
//  PostgresWorkspaceQuery.swift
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
import PostgresNIO
import RowFrameCore
import Vapor

struct PostgresWorkspaceQuery: WorkspaceQueries {
    let database: LocalPostgres
    let source: DatasetSourceName
    let fields: [FieldID: PostgresPivotField]
    var verifyColumns = false

    func pivot(_ definition: PivotDefinition, dataset: AuthorizedDataset) throws -> WorkspacePivotPlan {
        let plan = try PostgresPivotPlan(definition, dataset: dataset, fields: fields)
        return .init(permissions: dataset.permissions, budgetFailure: plan.budgetFailure,
                     proofColumns: verifyColumns ? plan.readColumns : nil) {
            { control, loop, _ in
                try await read(on: loop, control: control, run: plan.read)
            }
        }
    }

    func search(field: FieldID, query: String, cursor: String?, limit: Int, owner: String, dataset: AuthorizedDataset,
                inputs: [PivotInput], transport: [PivotRequest.Input]?) throws -> WorkspaceMemberSearch {
        throw WorkspaceMemberSearch.invalidParameters
    }

    func profile(_ fields: [String], inputs: [PivotInput], dataset: AuthorizedDataset) throws -> WorkspaceFieldProfile {
        try dataset.catalog.validateInputs(inputs)
        throw FieldProfileResponse.invalidFields
    }

    func canStillRead(_ columns: [String], on loop: any EventLoop) async throws -> Bool {
        guard verifyColumns else { return false }
        let known = Set(fields.values.flatMap(\.columns).map { Data($0.utf8) })
        guard columns.allSatisfy({ known.contains(Data($0.utf8)) }) else { return false }
        let selected = columns.isEmpty ? "1" : columns.map(PostgresJoinedSource.quote).joined(separator: ", ")
        let query = PostgresQuery(unsafeSQL: "SELECT \(selected) FROM \(PostgresJoinedSource.qualified(source)) LIMIT 0")
        do {
            return try await database.withReadOnlyTransaction(on: loop) { connection in
                _ = try await connection.query(query, logger: LocalPostgres.driverLogger).collect()
                return true
            }
        } catch {
            if case DatasetReadFailure.sourceChanged = Self.failure(error) { return false }
            throw APIProblem(.serviceUnavailable, code: "database_unavailable", message: "The workspace PostgreSQL connection is unavailable.")
        }
    }

    private func read<Result: Sendable>(on loop: any EventLoop, control: DatasetReadControl,
                                        run: (PostgresConnection) async throws -> Result) async throws -> Result {
        try await control.check()
        do {
            return try await database.withReadOnlyTransaction(on: loop) { connection in
                do {
                    _ = try await connection.query("SET LOCAL search_path TO pg_catalog", logger: LocalPostgres.driverLogger).collect()
                    _ = try await connection.query("SET LOCAL DateStyle TO 'ISO, YMD'", logger: LocalPostgres.driverLogger).collect()
                    let identity = try await LocalPostgres.backendIdentity(on: connection)
                    try await control.install { _ = try? await database.cancelQuery(identity, on: loop) }
                    try await control.check()
                    let result = try await run(connection)
                    await control.finish()
                    return result
                } catch {
                    await control.finish()
                    throw error
                }
            }
        } catch {
            throw Self.failure(error)
        }
    }

    private static func failure(_ error: any Error) -> any Error {
        switch (error as? PSQLError)?.serverInfo?[.sqlState] {
        case "57014", "55P03": return DatasetReadFailure.timedOut
        case "42P01", "42703", "42501": return DatasetReadFailure.sourceChanged
        default:
            if let channelError = error as? ChannelError, case .connectTimeout = channelError { return DatasetReadFailure.timedOut }
            return error
        }
    }
}
