//
//  PostgresWorkspaceDatasets.swift
//  RowFrame
//
//  Copyright (c) 2026 Jerry Hale.
//
//  This file is part of RowFrame and is licensed under the GNU Affero
//  General Public License, version 3 only. See LICENSE for the full text.
//
//  SPDX-License-Identifier: AGPL-3.0-only
//

import NIOCore
import PostgresNIO
import RowFrameCore
import Vapor

struct PostgresWorkspaceDatasets: WorkspaceDatasetBackend {
    static let fixtureView = DatasetSourceName(schema: "rowframe_fixture", name: "approved_order_details")
    private static let customer = FieldID("customer")
    private static let productLine = FieldID("product-line")
    private static let fixture = DatasetBinding(
        definition: .init(id: DatasetID("postgres-order-details"), label: "PostgreSQL order details",
                          grain: "One row per order and product",
                          fields: [
                              .init(id: customer, label: "Customer", valueType: .member, allowedPlacements: []),
                              .init(id: productLine, label: "Product line", valueType: .member, allowedPlacements: []),
                          ], measures: [DatasetBinding.rowCount]),
        revision: "2", viewName: fixtureView.name,
        fields: [
            customer: .unsignedMember(id: "customer_number", label: "customer_name"),
            productLine: .unsignedMember(id: "product_line_id", label: "product_line"),
        ],
        inputs: [:], rowPolicy: .customers(customer),
        fieldGrants: [.administrator: [customer, productLine], .broadAnalyst: [customer, productLine],
                      .restrictedAnalyst: [customer]]
    )

    let rowPolicy: WorkspaceRowPolicy
    let connection: LocalPostgres
    let sourceRevision: String
    var allowsFixture = true

    func publishedList(for access: WorkspaceAccess, on loop: any EventLoop) async throws -> [AuthorizedDataset] {
        guard allowsFixture, Self.fixture.fieldGrants[access.role] != nil else { return [] }
        return [try fixture(for: access)]
    }

    func list(for access: WorkspaceAccess, cursor: String?, on loop: any EventLoop) async throws -> DatasetList {
        let datasets = cursor == nil ? try await publishedList(for: access, on: loop).map(DatasetSummary.init) : []
        return DatasetList(datasets: datasets, nextCursor: nil)
    }

    func resolve(_ id: String?, for access: WorkspaceAccess, on loop: any EventLoop) async throws -> AuthorizedDataset {
        guard access.role != .viewer else {
            throw APIProblem(.forbidden, code: "dataset_forbidden", message: "This account cannot read the dataset.")
        }
        guard allowsFixture, id == Self.fixture.id else { throw WorkspaceDatasets.notFound }
        return try fixture(for: access)
    }

    private func fixture(for access: WorkspaceAccess) throws -> AuthorizedDataset {
        let published = Self.fixture
        guard let catalog = published.catalog(for: access.role) else { throw WorkspaceDatasets.notFound }
        let permissions = try rowPolicy.permissions(for: access, dataset: published, sourceRevision: sourceRevision)
        let source = DatasetSource(name: Self.fixtureView, queries: PostgresFixtureQuery(
            database: connection, source: Self.fixtureView, rows: permissions.rows, customerColumn: published.customerColumn
        ))
        return AuthorizedDataset(catalog: catalog, published: published, source: source, permissions: permissions)
    }
}

private struct PostgresFixtureQuery: WorkspaceQueries {
    private static let logger = LocalPostgres.driverLogger
    let database: LocalPostgres
    let source: DatasetSourceName
    let rows: WorkspaceRowScope
    let customerColumn: String?

    func pivot(_ definition: PivotDefinition, dataset: AuthorizedDataset) throws -> WorkspacePivotPlan {
        try definition.validate(against: dataset.catalog)
        let measure = DatasetBinding.rowCount
        return .init(permissions: dataset.permissions, budgetFailure: nil, proofColumns: []) {
            { control, loop, _ in
                let count = try await rowCount(on: loop, control: control)
                let result = PivotResult(rows: [.init(members: [])], columns: [.init(members: [])],
                    measures: [.init(id: measure.id.rawValue, label: measure.label, valueType: .integer,
                                     format: measure.format.rawValue, unit: measure.unit, decimalScale: nil)],
                    cells: [.init(row: 0, column: 0, values: [.init(type: .integer, value: String(count))])], totals: [], hierarchy: nil)
                return PivotReading(result: result, counts: .init(groups: 1, rowPaths: 1, columnPaths: 1, logicalCells: 1))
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
        guard columns.isEmpty else { return false }
        do {
            let query = try scopedQuery(select: "1", limitZero: true)
            return try await database.withReadOnlyTransaction(on: loop) { connection in
                _ = try await connection.query(query, logger: Self.logger).collect()
                return true
            }
        } catch {
            if case DatasetReadFailure.sourceChanged = Self.failure(error) { return false }
            throw APIProblem(.serviceUnavailable, code: "database_unavailable", message: "The workspace PostgreSQL connection is unavailable.")
        }
    }

    private func rowCount(on loop: any EventLoop, control: DatasetReadControl) async throws -> Int64 {
        try await control.check()
        do {
            let query = try scopedQuery(select: "count(*)")
            return try await database.withReadOnlyTransaction(on: loop) { connection in
                do {
                    let identity = try await LocalPostgres.backendIdentity(on: connection)
                    try await control.install { _ = try? await database.cancelQuery(identity, on: loop) }
                    try await control.check()
                    let rows = try await connection.query(query, logger: Self.logger).collect()
                    guard let row = rows.first else { throw DatasetReadFailure.invalidPlan }
                    let count = try row.decode(Int64.self)
                    await control.finish()
                    return count
                } catch {
                    await control.finish()
                    throw error
                }
            }
        } catch {
            throw Self.failure(error)
        }
    }

    private func scopedQuery(select: String, limitZero: Bool = false) throws -> PostgresQuery {
        let qualifiedName = [source.schema, source.name].map(Self.quote).joined(separator: ".")
        var sql = "SELECT \(select) FROM \(qualifiedName)"
        var binds = PostgresBindings(capacity: 1)
        if case .customers(let customers) = rows {
            guard let customerColumn else { throw DatasetReadFailure.invalidPlan }
            sql += " WHERE \(Self.quote(customerColumn)) = ANY($1::bigint[])"
            // IDs outside the range of PostgreSQL bigint cannot match any fixture row.
            binds.append(customers.compactMap { Int64(exactly: $0) })
        }
        if limitZero { sql += " LIMIT 0" }
        return PostgresQuery(unsafeSQL: sql, binds: binds)
    }

    private static func quote(_ identifier: String) -> String {
        "\"" + identifier.replacingOccurrences(of: "\"", with: "\"\"") + "\""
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
