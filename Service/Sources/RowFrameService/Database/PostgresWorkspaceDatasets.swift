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

import Crypto
import NIOCore
import PostgresNIO
import RowFrameCore
import Vapor

struct PostgresWorkspaceDatasets: WorkspaceDatasetBackend {
    static let fixtureView = DatasetSourceName(schema: "rowframe_fixture", name: "approved_order_details")
    private static let customer = FieldID("customer")
    private static let productLine = FieldID("product-line")
    private func fixtureBinding() -> DatasetBinding {
        DatasetBinding(
            definition: .init(id: DatasetID(fixtureID), label: "PostgreSQL order details",
                              grain: "One row per order and product",
                              fields: [
                                  .init(id: Self.customer, label: "Customer", valueType: .member, allowedPlacements: []),
                                  .init(id: Self.productLine, label: "Product line", valueType: .member, allowedPlacements: []),
                              ], measures: [DatasetBinding.rowCount]),
            revision: "2", viewName: Self.fixtureView.name,
            fields: [
                Self.customer: .unsignedMember(id: "customer_number", label: "customer_name"),
                Self.productLine: .unsignedMember(id: "product_line_id", label: "product_line"),
            ],
            inputs: [:], rowPolicy: .customers(Self.customer),
            fieldGrants: [.administrator: [Self.customer, Self.productLine], .broadAnalyst: [Self.customer, Self.productLine],
                          .restrictedAnalyst: [Self.customer]]
        )
    }

    let rowPolicy: WorkspaceRowPolicy
    let allowsFixture: Bool
    let discovery: PostgresCatalogDiscovery

    private var sourceID: String { discovery.active.sourceID }
    private var sourceRevision: String { discovery.active.workRevision }
    private var fixtureID: String { PostgresDatasetID(kind: .published, sourceID: sourceID, name: Self.fixtureView).value }
    private var reservedSource: DatasetSourceName? { allowsFixture ? Self.fixtureView : nil }

    func publishedList(for access: WorkspaceAccess, on loop: any EventLoop) async throws -> [AuthorizedDataset] {
        guard allowsFixture, access.role != .viewer else { return [] }
        return [try fixture(for: access)]
    }

    func list(for access: WorkspaceAccess, cursor: String?, on loop: any EventLoop) async throws -> DatasetList {
        var datasets = cursor == nil ? try await publishedList(for: access, on: loop).map(DatasetSummary.init) : []
        guard access.role != .viewer, try rowPolicy.scope(for: access, postgresSourceID: sourceID).rows == .all else {
            guard cursor == nil else { throw PostgresCatalogDiscovery.invalidCursor }
            return DatasetList(datasets: datasets, nextCursor: nil)
        }
        let page = try await discovery.list(cursor: cursor, excluding: reservedSource, on: loop)
        guard try rowPolicy.scope(for: access, postgresSourceID: sourceID).rows == .all else { throw WorkspaceDatasets.sourceUnavailable }
        datasets += page.candidates.map { candidate in
            DatasetSummary(id: PostgresDatasetID(kind: .discovered, sourceID: sourceID, name: candidate.name).value,
                           label: Self.label(candidate.name),
                           grain: DiscoveredDatasetFactory.grain, kind: "discovered", candidate: candidate, metadataOnly: true)
        }
        return DatasetList(datasets: datasets, nextCursor: page.nextCursor)
    }

    func resolve(_ id: String?, for access: WorkspaceAccess, on loop: any EventLoop) async throws -> AuthorizedDataset {
        guard access.role != .viewer else {
            throw APIProblem(.forbidden, code: "dataset_forbidden", message: "This account cannot read the dataset.")
        }
        guard let id else { throw WorkspaceDatasets.notFound }
        if DiscoveredDatasetID(id) != nil || access.workspace.publishedDatasets.contains(where: { $0.id == id }) {
            throw WorkspaceDatasets.inactiveSource
        }
        guard let binding = PostgresDatasetID(id) else { throw WorkspaceDatasets.notFound }
        guard binding.sourceID == sourceID else { throw WorkspaceDatasets.inactiveSource }
        if allowsFixture, id == fixtureID { return try fixture(for: access) }
        guard binding.kind == .discovered, try rowPolicy.scope(for: access, postgresSourceID: sourceID).rows == .all else {
            throw WorkspaceDatasets.sourceUnavailable
        }
        let source = try await discovery.read(binding.name, excluding: reservedSource, on: loop)
        return try discovered(source, id: id, access: access)
    }

    private static func label(_ source: DatasetSourceName) -> String { "\(source.schema).\(source.name)" }

    private func discovered(_ source: PostgresCatalogDiscovery.Source, id: String, access: WorkspaceAccess) throws -> AuthorizedDataset {
        var fields: [FieldDefinition] = []
        var metadata: [FieldID: DatasetSourceColumn] = [:]
        var unsupported: [DatasetSourceColumn] = []
        for column in source.columns {
            guard let type = column.valueType else {
                unsupported.append(column.metadata)
                continue
            }
            let id = FieldID("field." + DiscoveredDatasetID.encode(column.metadata.name))
            fields.append(.init(id: id, label: column.metadata.name, valueType: type, allowedPlacements: []))
            metadata[id] = column.metadata
        }
        let name = source.candidate.name
        let catalog = DatasetDefinition(id: DatasetID(id), label: Self.label(name), grain: DiscoveredDatasetFactory.grain,
                                        fields: fields, measures: [])
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let fingerprint = SHA256.hash(data: try encoder.encode(source.columns.map(\.metadata)))
        let binding = DatasetBinding(definition: catalog, revision: Data(fingerprint).base64EncodedString(),
                                     viewName: name.name, fields: [:], inputs: [:], rowPolicy: .unrestricted,
                                     fieldGrants: [access.role: Set(metadata.keys)], schema: name.schema)
        let permissions = try rowPolicy.permissions(for: access, dataset: binding, sourceRevision: sourceRevision, postgresSourceID: sourceID)
        let datasetSource = DatasetSource(name: name, queries: PostgresCatalogQueries(),
            metadata: .init(candidate: source.candidate, fields: metadata, unsupportedColumns: unsupported))
        return AuthorizedDataset(catalog: catalog, published: binding, source: datasetSource, permissions: permissions)
    }

    private func fixture(for access: WorkspaceAccess) throws -> AuthorizedDataset {
        let published = fixtureBinding()
        guard let catalog = published.catalog(for: access.role) else { throw WorkspaceDatasets.notFound }
        let permissions = try rowPolicy.permissions(for: access, dataset: published, sourceRevision: sourceRevision, postgresSourceID: sourceID)
        let source = DatasetSource(name: Self.fixtureView, queries: PostgresFixtureQuery(
            database: discovery.active.database, source: Self.fixtureView, rows: permissions.rows, customerColumn: published.customerColumn
        ))
        return AuthorizedDataset(catalog: catalog, published: published, source: source, permissions: permissions)
    }
}

private struct PostgresCatalogQueries: WorkspaceQueries {
    func pivot(_ definition: PivotDefinition, dataset: AuthorizedDataset) throws -> WorkspacePivotPlan {
        try definition.validate(against: dataset.catalog)
        throw DatasetReadFailure.invalidPlan
    }

    func search(field: FieldID, query: String, cursor: String?, limit: Int, owner: String, dataset: AuthorizedDataset,
                inputs: [PivotInput], transport: [PivotRequest.Input]?) throws -> WorkspaceMemberSearch {
        throw WorkspaceMemberSearch.invalidParameters
    }

    func profile(_ fields: [String], inputs: [PivotInput], dataset: AuthorizedDataset) throws -> WorkspaceFieldProfile {
        throw FieldProfileResponse.invalidFields
    }

    func canStillRead(_ columns: [String], on loop: any EventLoop) async throws -> Bool { false }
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
