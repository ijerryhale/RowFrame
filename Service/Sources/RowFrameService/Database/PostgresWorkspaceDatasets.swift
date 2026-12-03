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
    let curated: CuratedDatasetStore
    let joins: JoinReviewStore

    private var sourceID: String { discovery.active.sourceID }
    private var sourceRevision: String { discovery.active.workRevision }
    private var fixtureID: String { PostgresDatasetID(kind: .published, sourceID: sourceID, name: Self.fixtureView).value }
    var reservedSource: DatasetSourceName? { allowsFixture ? Self.fixtureView : nil }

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
        for candidate in page.candidates {
            let discoveredID = PostgresDatasetID(kind: .discovered, sourceID: sourceID, name: candidate.name)
            let curatedID = PostgresDatasetID(kind: .curated, sourceID: sourceID, name: candidate.name)
            datasets.append(.init(id: discoveredID.value, label: "\(candidate.name.schema).\(candidate.name.name)",
                                  grain: DiscoveredDatasetFactory.grain, kind: "discovered", candidate: candidate, metadataOnly: true))
            if let record = try await curated.read(for: access.workspace, id: curatedID.value) {
                datasets.append(.init(id: curatedID.value, label: record.definition.label, grain: record.definition.grain,
                                      kind: "curated", candidate: candidate, metadataOnly: true))
            }
        }
        try requireCurrent(for: access)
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
        let source = try await visibleSource(binding, for: access, on: loop)
        if binding.kind == .discovered {
            return try authorize(PostgresDatasetDefinition(source, id: binding), for: access)
        }
        guard let record = try await curated.read(for: access.workspace, id: id) else {
            throw WorkspaceDatasets.sourceUnavailable
        }
        let definition: PostgresDatasetDefinition
        do {
            definition = try PostgresDatasetDefinition(source, id: binding, draft: record.definition)
        } catch let problem as APIProblem where problem.status == .unprocessableEntity {
            throw DiscoveredDatasetFactory.changed
        }
        guard definition.sourceBinding == record.sourceBinding else { throw DiscoveredDatasetFactory.changed }
        let attached = try await bindJoins(record.definition.joinPaths ?? [], id: binding, grain: definition.catalog.grain,
                                           access: access, publishing: false, on: loop)
        try requireCurrent(for: access)
        return try authorize(definition, for: access, revision: record.revision, joined: attached)
    }

    func visibleSource(_ id: PostgresDatasetID, for access: WorkspaceAccess, on loop: any EventLoop) async throws
        -> PostgresCatalogDiscovery.Source {
        try requireVisibleSource(id, for: access)
        let source = try await discovery.read(id.name, excluding: reservedSource, on: loop)
        try requireVisibleSource(id, for: access)
        return source
    }

    func requireVisibleSource(_ id: PostgresDatasetID, for access: WorkspaceAccess) throws {
        guard id.sourceID == sourceID else { throw WorkspaceDatasets.inactiveSource }
        guard id.kind != .published, access.role != .viewer,
              try rowPolicy.scope(for: access, postgresSourceID: sourceID).rows == .all else {
            throw WorkspaceDatasets.sourceUnavailable
        }
    }

    func requireCurrent(for access: WorkspaceAccess) throws {
        guard try rowPolicy.scope(for: access, postgresSourceID: sourceID).rows == .all else {
            throw WorkspaceDatasets.sourceUnavailable
        }
        try discovery.requireCurrent()
    }

    private func authorize(_ definition: PostgresDatasetDefinition, for access: WorkspaceAccess,
                           revision: String? = nil, joined: PostgresJoinBindings = .init()) throws -> AuthorizedDataset {
        let name = definition.metadata.candidate.name
        let original = definition.catalog
        let catalog = DatasetDefinition(id: original.id, label: original.label, grain: original.grain,
            fields: original.fields + joined.fields, measures: original.measures, inputs: original.inputs)
        let fieldMetadata = definition.metadata.fields.merging(joined.metadata) { base, _ in base }
        let metadata = DatasetSourceMetadata(candidate: definition.metadata.candidate, fields: fieldMetadata,
                                             unsupportedColumns: definition.metadata.unsupportedColumns)
        let binding = DatasetBinding(definition: catalog, revision: "\(revision ?? "source").\(definition.catalogRevision).\(joined.revision)",
                                     viewName: name.name, fields: [:], inputs: definition.inputBindings, rowPolicy: .unrestricted,
                                     fieldGrants: [access.role: Set(fieldMetadata.keys)], schema: name.schema,
                                     suggestedMeasures: definition.suggestedMeasures, joinPaths: joined.paths)
        let permissions = try rowPolicy.permissions(for: access, dataset: binding, sourceRevision: sourceRevision, postgresSourceID: sourceID)
        let countedSource = joined.paths.isEmpty ? nil : PostgresJoinedSource(base: name, paths: joined.paths, columns: [])
        let queries = PostgresCatalogQueries(database: discovery.active.database, joined: countedSource)
        let datasetSource = DatasetSource(name: name, queries: queries, metadata: metadata)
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
    let database: LocalPostgres
    let joined: PostgresJoinedSource?

    func pivot(_ definition: PivotDefinition, dataset: AuthorizedDataset) throws -> WorkspacePivotPlan {
        try definition.validate(against: dataset.catalog)
        if let joined, dataset.catalog.inputs.isEmpty, definition.rows.isEmpty, definition.columns.isEmpty,
           definition.filters.isEmpty, definition.measures == [DatasetBinding.rowCount.id],
           let measure = dataset.catalog.measures.first(where: { $0.id == DatasetBinding.rowCount.id }) {
            return PostgresCountRead.plan(measure: measure, permissions: dataset.permissions, proofColumns: nil) { control, loop in
                try await PostgresCountRead.read(database, on: loop, control: control) { connection in
                    try await joined.count(using: connection)
                }
            }
        }
        throw APIProblem(.unprocessableEntity, code: "dataset_query_unavailable",
                         message: "This PostgreSQL dataset is available for browsing its definition.")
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
        return PostgresCountRead.plan(measure: DatasetBinding.rowCount, permissions: dataset.permissions, proofColumns: []) { control, loop in
            let query = try scopedQuery(select: "count(*)")
            return try await PostgresCountRead.read(database, on: loop, control: control) { connection in
                let rows = try await connection.query(query, logger: Self.logger).collect()
                guard let row = rows.first else { throw DatasetReadFailure.invalidPlan }
                return try row.decode(Int64.self)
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
            if case DatasetReadFailure.sourceChanged = PostgresCountRead.failure(error) { return false }
            throw APIProblem(.serviceUnavailable, code: "database_unavailable", message: "The workspace PostgreSQL connection is unavailable.")
        }
    }

    private func scopedQuery(select: String, limitZero: Bool = false) throws -> PostgresQuery {
        let qualifiedName = PostgresJoinedSource.qualified(source)
        var sql = "SELECT \(select) FROM \(qualifiedName)"
        var binds = PostgresBindings(capacity: 1)
        if case .customers(let customers) = rows {
            guard let customerColumn else { throw DatasetReadFailure.invalidPlan }
            sql += " WHERE \(PostgresJoinedSource.quote(customerColumn)) = ANY($1::bigint[])"
            // IDs outside the range of PostgreSQL bigint cannot match any fixture row.
            binds.append(customers.compactMap { Int64(exactly: $0) })
        }
        if limitZero { sql += " LIMIT 0" }
        return PostgresQuery(unsafeSQL: sql, binds: binds)
    }
}

private enum PostgresCountRead {
    static func plan(measure: MeasureDefinition, permissions: PivotPermissions, proofColumns: [String]?,
                     count: @escaping @Sendable (DatasetReadControl, any EventLoop) async throws -> Int64) -> WorkspacePivotPlan {
        .init(permissions: permissions, budgetFailure: nil, proofColumns: proofColumns) {
            { control, loop, _ in
                let count = try await count(control, loop)
                let result = PivotResult(rows: [.init(members: [])], columns: [.init(members: [])],
                    measures: [.init(id: measure.id.rawValue, label: measure.label, valueType: .integer,
                                     format: measure.format.rawValue, unit: measure.unit, decimalScale: nil)],
                    cells: [.init(row: 0, column: 0, values: [.init(type: .integer, value: String(count))])], totals: [], hierarchy: nil)
                return PivotReading(result: result, counts: .init(groups: 1, rowPaths: 1, columnPaths: 1, logicalCells: 1))
            }
        }
    }

    static func read(_ database: LocalPostgres, on loop: any EventLoop, control: DatasetReadControl,
                     count: (PostgresConnection) async throws -> Int64) async throws -> Int64 {
        try await control.check()
        do {
            return try await database.withReadOnlyTransaction(on: loop) { connection in
                do {
                    let identity = try await LocalPostgres.backendIdentity(on: connection)
                    try await control.install { _ = try? await database.cancelQuery(identity, on: loop) }
                    try await control.check()
                    let count = try await count(connection)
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

    static func failure(_ error: any Error) -> any Error {
        switch (error as? PSQLError)?.serverInfo?[.sqlState] {
        case "57014", "55P03": return DatasetReadFailure.timedOut
        case "42P01", "42703", "42501": return DatasetReadFailure.sourceChanged
        default:
            if let channelError = error as? ChannelError, case .connectTimeout = channelError { return DatasetReadFailure.timedOut }
            return error
        }
    }
}
