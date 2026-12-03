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
import RowFrameCore
import Vapor

struct PostgresWorkspaceDatasets: WorkspaceDatasetBackend {
    static let fixtureView = DatasetSourceName(schema: "rowframe_fixture", name: "approved_order_details")
    private static let customer = FieldID("customer")
    private static let productLine = FieldID("product-line")
    private static let salesChannel = FieldID("sales-channel")
    private static let orderDate = FieldID("order-date")
    private static let quantity = FieldID("quantity-ordered")
    private static let amount = FieldID("line-amount")
    private static let orderPeriod = InputID("order-period")
    private static let fixtureBuckets = PostgresDateBucket.periods(for: .standard).map {
        PostgresDateBucket(sourceColumn: "order_date", sourceType: .date, period: $0, settings: .standard)
    }

    private static let fixtureFields: [FieldID: PostgresPivotField] = [
        customer: .member(id: "customer_number", label: "customer_name"),
        productLine: .member(id: "product_line_id", label: "product_line"),
        salesChannel: .scalar("sales_channel", .text),
        orderDate: .scalar("order_date", .date),
        quantity: .scalar("quantity_ordered", .integer),
        amount: .scalar("line_amount", .decimal),
    ]

    private static let fixtureMeasures: [MeasureDefinition] = {
        let currency: MeasureCurrency = .fixed("USD")
        let amountMeasures: [MeasureAggregation] = [.sum(amount), .min(amount), .max(amount), .average(amount)]
        let money = amountMeasures.map { aggregation in
            DatasetBinding.numericMeasure(aggregation.kind.rawValue + "-line-amount", label: "Line amount",
                                          aggregation: aggregation, operand: .decimal, scale: 2, currency: currency)
        }
        let shares: [PercentOfTotal.Denominator] = [.grandTotal, .rowTotal, .columnTotal]
        return [DatasetBinding.rowCount,
                DatasetBinding.numericMeasure("sum-quantity-ordered", label: "Quantity ordered",
                                             aggregation: .sum(quantity), operand: .integer, scale: 0, unit: "units"),
                DatasetBinding.numericMeasure("min-quantity-ordered", label: "Quantity ordered",
                                             aggregation: .min(quantity), operand: .integer, scale: 0, unit: "units"),
                DatasetBinding.distinctMeasure("distinct-count-customer", field: customer, label: "Customer"),
                DatasetBinding.distinctMeasure("distinct-count-sales-channel", field: salesChannel, label: "Sales channel"),
                .init(id: MeasureID("ratio.amount-per-unit"), label: "Amount per unit",
                      aggregation: .weightedRatio(.init(numerator: amount, denominator: quantity, eligibleRows: .pairedNonNull,
                                                        rounding: .halfAwayFromZero, zeroDenominator: .null)),
                      format: .rate, unit: "USD per unit", validRollups: DatasetBinding.rollups, decimalScale: 6, currency: currency),
                DatasetBinding.rowCountShare] + money + shares.map { denominator in
            .init(id: MeasureID("percent.amount-" + denominator.rawValue), label: "Line amount as % of " + shareLabel(denominator),
                  aggregation: .percentOfTotal(.init(baseMeasureID: MeasureID("sum-line-amount"), denominator: denominator)),
                  format: .percentage, unit: "%", validRollups: DatasetBinding.rollups, decimalScale: 6, currency: currency)
        }
    }()

    private static func shareLabel(_ denominator: PercentOfTotal.Denominator) -> String {
        switch denominator {
        case .grandTotal: "grand total"
        case .rowTotal: "row total"
        case .columnTotal: "column total"
        }
    }

    private func fixtureBinding() -> DatasetBinding {
        let shared = Set([Self.customer, Self.salesChannel, Self.orderDate, Self.quantity, Self.amount] + Self.fixtureBuckets.map(\.id))
        let broad = shared.union([Self.productLine])
        let placements: Set<FieldPlacement> = [.rows, .columns, .filters]
        return DatasetBinding(
            definition: .init(id: DatasetID(fixtureID), label: "PostgreSQL order details",
                              grain: "One row per order and product",
                              fields: [
                                  .init(id: Self.customer, label: "Customer", valueType: .member, allowedPlacements: placements),
                                  .init(id: Self.productLine, label: "Product line", valueType: .member, allowedPlacements: placements),
                                  .init(id: Self.salesChannel, label: "Sales channel", valueType: .text, allowedPlacements: placements),
                                  .init(id: Self.orderDate, label: "Order date", valueType: .date, allowedPlacements: placements),
                                  .init(id: Self.quantity, label: "Quantity ordered", valueType: .integer, allowedPlacements: [.filters]),
                                  .init(id: Self.amount, label: "Line amount", valueType: .decimal, allowedPlacements: [.filters]),
                              ] + Self.fixtureBuckets.map { $0.definition(label: "Order date") }, measures: Self.fixtureMeasures,
                              inputs: [.init(id: Self.orderPeriod, label: "Order period", valueType: .date,
                                             isRequired: false, kind: .range)]),
            revision: "5", viewName: Self.fixtureView.name,
            fields: [
                Self.customer: .unsignedMember(id: "customer_number", label: "customer_name"),
                Self.productLine: .unsignedMember(id: "product_line_id", label: "product_line"),
                Self.salesChannel: .text(column: "sales_channel"),
                Self.orderDate: .date(column: "order_date"),
                Self.quantity: .integer(column: "quantity_ordered", unsigned: false),
                Self.amount: .decimal(column: "line_amount", precision: 24, scale: 2),
            ],
            inputs: [Self.orderPeriod: .scalar(Self.orderDate)], rowPolicy: .customers(Self.customer),
            fieldGrants: [.administrator: broad, .broadAnalyst: broad, .restrictedAnalyst: shared]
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
                                  grain: DiscoveredDatasetFactory.grain, kind: "discovered", candidate: candidate, metadataOnly: false))
            if let record = try await curated.read(for: access.workspace, id: curatedID.value) {
                datasets.append(.init(id: curatedID.value, label: record.definition.label, grain: record.definition.grain,
                                      kind: "curated", candidate: candidate, metadataOnly: false))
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
                                     fieldGrants: [access.role: Set(catalog.fields.map(\.id))], schema: name.schema,
                                     suggestedMeasures: definition.suggestedMeasures, joinPaths: joined.paths,
                                     baseMeasureFields: Set(original.fields.compactMap { definition.buckets[$0.id] == nil ? $0.id : nil }))
        let permissions = try rowPolicy.permissions(for: access, dataset: binding, sourceRevision: sourceRevision, postgresSourceID: sourceID)
        var fields: [FieldID: PostgresPivotField] = definition.buckets.mapValues(PostgresPivotField.dateBucket)
        for field in original.fields where fields[field.id] == nil {
            guard let column = fieldMetadata[field.id] else { throw DatasetReadFailure.invalidPlan }
            fields[field.id] = .scalar(column.name, field.valueType)
        }
        for path in joined.paths {
            for field in path.fields {
                fields[field.id] = .joined(value: field.alias, missing: path.missing)
            }
        }
        let queries = PostgresWorkspaceQuery(database: discovery.active.database, source: name, fields: fields)
        let fieldIDs = Set(original.fields.map(\.id))
        let bucketMetadata = definition.buckets.mapValues { bucket in
            let sourceField = FieldID("field." + DiscoveredDatasetID.encode(bucket.sourceColumn))
            return bucket.metadata(sourceField: fieldIDs.contains(sourceField) ? sourceField : nil)
        }
        let datasetSource = DatasetSource(name: name, queries: queries, metadata: metadata, dateBuckets: bucketMetadata)
        return AuthorizedDataset(catalog: catalog, published: binding, source: datasetSource, permissions: permissions)
    }

    private func fixture(for access: WorkspaceAccess) throws -> AuthorizedDataset {
        let published = fixtureBinding()
        guard let catalog = published.catalog(for: access.role) else { throw WorkspaceDatasets.notFound }
        let permissions = try rowPolicy.permissions(for: access, dataset: published, sourceRevision: sourceRevision, postgresSourceID: sourceID)
        var fields = Self.fixtureFields
        let buckets = Dictionary(uniqueKeysWithValues: Self.fixtureBuckets.map { ($0.id, $0.metadata(sourceField: Self.orderDate)) })
        for bucket in Self.fixtureBuckets { fields[bucket.id] = .dateBucket(bucket) }
        let queries = PostgresWorkspaceQuery(database: discovery.active.database, source: Self.fixtureView,
                                             fields: fields, verifyColumns: true)
        let source = DatasetSource(name: Self.fixtureView, queries: queries, dateBuckets: buckets)
        return AuthorizedDataset(catalog: catalog, published: published, source: source, permissions: permissions)
    }
}
