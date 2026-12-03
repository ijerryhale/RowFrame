//
//  DatasetBindings.swift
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
import NIOCore
import Vapor

enum MySQLFieldBinding: Sendable {
    case unsignedMember(id: String, label: String)
    case integer(column: String, unsigned: Bool)
    case decimal(column: String, precision: Int, scale: Int)
    case text(column: String)
    case date(column: String)
    case dateBucket(MySQLDateBucket)
    case joinedDimension(column: String, missing: String)

    var valueColumn: String {
        switch self {
        case .unsignedMember(let id, _): id
        case .integer(let column, _), .decimal(let column, _, _), .text(let column), .date(let column): column
        case .dateBucket(let bucket): bucket.sourceColumn
        case .joinedDimension(let column, _): column
        }
    }

    var columns: [String] {
        switch self {
        case .unsignedMember(let id, let label): [id, label]
        case .joinedDimension(let column, let missing): [column, missing]
        default: [valueColumn]
        }
    }

    var valueType: ValueType {
        switch self {
        case .unsignedMember, .dateBucket, .joinedDimension: .member
        case .integer: .integer
        case .decimal: .decimal
        case .text: .text
        case .date: .date
        }
    }

    var numericScale: Int? {
        switch self {
        case .integer: 0
        case .decimal(_, _, let scale): scale
        default: nil
        }
    }
}

struct DatasetBinding: Sendable {
    enum Input: Sendable {
        case member(FieldID, approvedIDs: Set<UInt64>)
        case scalar(FieldID)

        var field: FieldID {
            switch self {
            case .member(let field, _), .scalar(let field): field
            }
        }
    }

    enum RowPolicy: Sendable {
        case customers(FieldID)
        case unrestricted
    }

    let definition: DatasetDefinition
    // Increment when a published definition or its bindings change.
    let revision: String
    let viewName: String
    let fields: [FieldID: MySQLFieldBinding]
    let inputs: [InputID: Input]
    let rowPolicy: RowPolicy
    let fieldGrants: [WorkspaceRole: Set<FieldID>]
    var schema: String? = nil
    var suggestedMeasures: Set<MeasureID> = []
    var joinPaths: [AttachedJoin] = []
    var baseMeasureFields: Set<FieldID>? = nil

    var id: String { definition.id.rawValue }

    var customerColumn: String? {
        guard case .customers(let field) = rowPolicy, let binding = fields[field] else { return nil }
        switch binding {
        case .unsignedMember(let column, _), .integer(let column, true): return column
        default: return nil
        }
    }

    struct MeasureScope {
        let sourceGrain: String
        let allowedJoinPathIds: [String]
    }

    func measureScope(for measure: MeasureDefinition) -> MeasureScope? {
        if case .percentOfTotal(let percent) = measure.aggregation {
            guard let base = definition.additiveBase(for: percent) else { return nil }
            return measureScope(for: base)
        }
        var operands = measure.aggregation.fieldIDs
        if case .scoped(let currency) = measure.currency { operands.append(currency) }
        // These measures are defined over base rows. A target dimension never becomes an operand.
        guard operands.allSatisfy({ field in
            if let baseMeasureFields { return baseMeasureFields.contains(field) }
            guard let binding = fields[field] else { return false }
            if case .joinedDimension = binding { return false }
            return true
        }) else { return nil }
        return .init(sourceGrain: definition.grain,
                     allowedJoinPathIds: joinPaths.filter { $0.approval.baseGrain == definition.grain }.map(\.id))
    }

    var namedBucketTimeZone: String? {
        fields.values.lazy.compactMap { binding in
            if case .dateBucket(let bucket) = binding { return bucket.namedTimeZone }
            return nil
        }.first
    }

    func view(in schema: String) -> MySQLCatalogView {
        .init(schema: self.schema ?? schema, view: viewName)
    }

    func catalog(for role: WorkspaceRole) -> DatasetDefinition? {
        guard let granted = fieldGrants[role] else { return nil }
        let grantedInputs = definition.inputs.filter { input in
            inputs[input.id].map { granted.contains($0.field) } ?? false
        }
        guard definition.inputs.filter(\.isRequired).allSatisfy({ input in
            grantedInputs.contains { $0.id == input.id }
        }) else { return nil }
        let permitted = definition.measures.filter { measure in
            guard measureScope(for: measure) != nil,
                  measure.aggregation.fieldIDs.allSatisfy(granted.contains) else { return false }
            if case .scoped(let currency) = measure.currency {
                return granted.contains(currency)
            }
            return true
        }
        let permittedIDs = Set(permitted.map(\.id))
        return DatasetDefinition(
            id: definition.id, label: definition.label, grain: definition.grain,
            fields: definition.fields.filter { granted.contains($0.id) },
            measures: permitted.filter { measure in
                if case .percentOfTotal(let percent) = measure.aggregation { return permittedIDs.contains(percent.baseMeasureID) }
                return true
            },
            inputs: grantedInputs
        )
    }

    private static let customer = FieldID("customer")
    private static let productLine = FieldID("product-line")
    private static let amount = FieldID("line-amount")
    private static let quantity = FieldID("quantity-ordered")
    private static let status = FieldID("status")
    private static let orderNumber = FieldID("order-number")
    private static let customerName = FieldID("customer-name")
    private static let customerCountry = FieldID("customer-country")
    private static let orderDate = FieldID("order-date")
    private static let customerInput = InputID("selected-customer")
    static let rollups = Set(MeasureRollup.allCases)
    static let rowCount = MeasureDefinition(
        id: MeasureID("row-count"), label: "Row count", aggregation: .rowCount, format: .integer,
        unit: "rows", validRollups: rollups
    )
    static let rowCountShare = MeasureDefinition(
        id: MeasureID("percent.row-count"), label: "Row count as % of grand total",
        aggregation: .percentOfTotal(.init(baseMeasureID: rowCount.id, denominator: .grandTotal)),
        format: .percentage, unit: "%", validRollups: rollups, decimalScale: 4
    )

    static let orderDetails = DatasetBinding(
        definition: .init(
            id: DatasetID("order-details"), label: "Order details", grain: "One row per order and product",
            fields: [
                .init(id: customer, label: "Customer", valueType: .member, allowedPlacements: [.rows, .columns, .filters]),
                .init(id: productLine, label: "Product line", valueType: .member, allowedPlacements: [.rows, .columns, .filters]),
                .init(id: amount, label: "Line amount", valueType: .decimal, allowedPlacements: [.filters]),
                .init(id: quantity, label: "Quantity ordered", valueType: .integer, allowedPlacements: [.filters]),
                .init(id: customerCountry, label: "Customer country", valueType: .text, allowedPlacements: [.rows, .columns, .filters]),
                .init(id: orderDate, label: "Order date", valueType: .date, allowedPlacements: [.rows, .columns, .filters]),
            ],
            measures: [
                numericMeasure("sum-line-amount", label: "Line amount", aggregation: .sum(amount), operand: .decimal, scale: 2, currency: .fixed("USD")),
                rowCount,
                rowCountShare,
                numericMeasure("min-line-amount", label: "Line amount", aggregation: .min(amount), operand: .decimal, scale: 2, currency: .fixed("USD")),
                numericMeasure("max-line-amount", label: "Line amount", aggregation: .max(amount), operand: .decimal, scale: 2, currency: .fixed("USD")),
                numericMeasure("average-line-amount", label: "Line amount", aggregation: .average(amount), operand: .decimal, scale: 2, currency: .fixed("USD")),
                distinctMeasure("distinct-count-customer", field: customer, label: "Customer"),
                distinctMeasure("distinct-count-product-line", field: productLine, label: "Product line"),
                numericMeasure("sum-quantity-ordered", label: "Quantity ordered", aggregation: .sum(quantity),
                               operand: .integer, scale: 0, unit: "units"),
            ]
        ),
        revision: "1", viewName: "approved_order_details",
        fields: [
            customer: .unsignedMember(id: "customer_number", label: "customer_name"),
            productLine: .unsignedMember(id: "product_line_id", label: "product_line"),
            amount: .decimal(column: "line_amount", precision: 24, scale: 2),
            quantity: .integer(column: "quantity_ordered", unsigned: false),
            customerCountry: .text(column: "customer_country"),
            orderDate: .date(column: "order_date"),
        ],
        inputs: [:], rowPolicy: .customers(customer),
        fieldGrants: [.administrator: [customer, productLine, amount, quantity, customerCountry, orderDate],
                      .broadAnalyst: [customer, productLine, amount, quantity, customerCountry, orderDate],
                      .restrictedAnalyst: [customer]]
    )

    static let orders = DatasetBinding(
        definition: .init(
            id: DatasetID("orders"), label: "Orders", grain: "One row per order",
            fields: [
                .init(id: customer, label: "Customer", valueType: .member, allowedPlacements: [.rows, .columns, .filters]),
                .init(id: status, label: "Status", valueType: .member, allowedPlacements: [.rows, .columns, .filters]),
                .init(id: orderNumber, label: "Order number", valueType: .integer, allowedPlacements: [.rows, .columns, .filters]),
                .init(id: customerName, label: "Customer name", valueType: .text, allowedPlacements: [.rows, .columns, .filters]),
                .init(id: orderDate, label: "Order date", valueType: .date, allowedPlacements: [.rows, .columns, .filters]),
            ],
            measures: [rowCount],
            inputs: [.init(id: customerInput, label: "Customer", valueType: .member, isRequired: true, kind: .members)]
        ),
        revision: "1", viewName: "approved_orders",
        fields: [
            customer: .unsignedMember(id: "customer_number", label: "customer_name"),
            status: .unsignedMember(id: "status_id", label: "status_name"),
            orderNumber: .integer(column: "order_number", unsigned: true),
            customerName: .text(column: "customer_name"),
            orderDate: .date(column: "order_date"),
        ],
        inputs: [customerInput: .member(customer, approvedIDs: WorkspaceRowPolicy.fixtureCustomers)],
        rowPolicy: .customers(customer),
        fieldGrants: [.administrator: [customer, status, orderNumber, customerName, orderDate],
                      .broadAnalyst: [customer, status, orderNumber, customerName, orderDate],
                      .restrictedAnalyst: [customer, status, orderNumber, customerName, orderDate]]
    )

    static func numericMeasure(
        _ id: String, label: String, aggregation: MeasureAggregation, operand: ValueType, scale: Int?,
        currency: MeasureCurrency? = nil, unit: String = "source units"
    ) -> MeasureDefinition {
        let result = aggregation.resultType(operand: operand)
        let format: DisplayFormat = currency != nil ? .currency : (result == .integer ? .integer : .decimal)
        let resultScale = aggregation.kind == .average
            ? min(30, max(0, scale ?? 0) + 4)
            : scale.flatMap { (0...30).contains($0) ? $0 : nil }
        let resultUnit: String
        switch currency {
        case .fixed(let code): resultUnit = code
        case .scoped, .unresolved: resultUnit = "currency"
        case nil: resultUnit = unit
        }
        return MeasureDefinition(id: MeasureID(id), label: label, aggregation: aggregation, format: format,
                                 unit: resultUnit, validRollups: rollups, decimalScale: result == .decimal ? resultScale : nil,
                                 currency: currency)
    }

    static func distinctMeasure(_ id: String, field: FieldID, label: String) -> MeasureDefinition {
        .init(id: MeasureID(id), label: label, aggregation: .distinctCount(field), format: .integer,
              unit: "distinct values", validRollups: rollups)
    }
}

extension WorkspaceID {
    var publishedDatasets: [DatasetBinding] {
        fixture == nil ? [] : [.orderDetails, .orders]
    }
}

struct AuthorizedDataset: Sendable {
    let catalog: DatasetDefinition
    let published: DatasetBinding
    let source: DatasetSource
    let permissions: PivotPermissions
    var isDiscovered: Bool { published.schema != nil }
}

protocol WorkspaceDatasetBackend: Sendable {
    func publishedList(for access: WorkspaceAccess, on loop: any EventLoop) async throws -> [AuthorizedDataset]
    func list(for access: WorkspaceAccess, cursor: String?, on loop: any EventLoop) async throws -> DatasetList
    func resolve(_ id: String?, for access: WorkspaceAccess, on loop: any EventLoop) async throws -> AuthorizedDataset
}

struct WorkspaceDatasets: Sendable {
    private let mysql: MySQLWorkspaceDatasets

    init(rowPolicy: WorkspaceRowPolicy, profiles: WorkspaceConnectionProfiles) {
        mysql = MySQLWorkspaceDatasets(rowPolicy: rowPolicy, profiles: profiles)
    }

    func connectionActivation(for workspace: WorkspaceID) throws -> WorkspaceConnectionActivation {
        try mysql.profiles.activeActivation(for: workspace)
    }

    private func backend(for workspace: WorkspaceID) throws -> any WorkspaceDatasetBackend {
        guard let activation = try? mysql.profiles.activeActivation(for: workspace),
              case .postgresql(let profile) = activation.profile else { return mysql }
        do {
            let active = try mysql.profiles.postgresConnection(profile, for: workspace, activation: activation.activation)
            return PostgresWorkspaceDatasets(rowPolicy: mysql.rowPolicy,
                allowsFixture: workspace.fixture != nil && profile.database == "rowframe_fixture"
                    && profile.allows(PostgresWorkspaceDatasets.fixtureView),
                discovery: .init(active: active, profiles: mysql.profiles, workspace: workspace),
                curated: mysql.curated, joins: mysql.joins)
        } catch {
            throw APIProblem(.serviceUnavailable, code: "database_unavailable", message: "The workspace PostgreSQL connection is unavailable.")
        }
    }

    func mysqlCuration(for workspace: WorkspaceID) throws -> MySQLWorkspaceDatasets {
        if case .postgresql = try? mysql.profiles.activeConnectionProfile(for: workspace) { throw Self.sourceUnavailable }
        return mysql
    }

    func postgresCuration(for workspace: WorkspaceID) throws -> PostgresWorkspaceDatasets {
        guard let postgres = try backend(for: workspace) as? PostgresWorkspaceDatasets else { throw Self.inactiveSource }
        return postgres
    }

    func hasDatasetGrant(_ access: WorkspaceAccess) -> Bool { access.role != .viewer }

    func publishedList(for access: WorkspaceAccess, on loop: any EventLoop) async throws -> [AuthorizedDataset] {
        guard hasDatasetGrant(access) else { return [] }
        return try await backend(for: access.workspace).publishedList(for: access, on: loop)
    }

    func list(for access: WorkspaceAccess, cursor: String?, on loop: any EventLoop) async throws -> DatasetList {
        guard hasDatasetGrant(access) else { return DatasetList(datasets: [], nextCursor: nil) }
        return try await backend(for: access.workspace).list(for: access, cursor: cursor, on: loop)
    }

    func resolve(_ id: String?, for access: WorkspaceAccess, on loop: any EventLoop) async throws -> AuthorizedDataset {
        guard hasDatasetGrant(access) else {
            throw APIProblem(.forbidden, code: "dataset_forbidden", message: "This account cannot read the dataset.")
        }
        let backend = try backend(for: access.workspace)
        if let id, PostgresDatasetID.isLegacy(id) { throw Self.legacyPostgresSource }
        if let id, PostgresDatasetID(id) != nil, backend is MySQLWorkspaceDatasets { throw Self.inactiveSource }
        return try await backend.resolve(id, for: access, on: loop)
    }

    static let notFound = APIProblem(.notFound, code: "dataset_not_found", message: "Dataset not found.")
    static let sourceUnavailable = APIProblem(.notFound, code: "dataset_source_unavailable",
                                               message: "The source is no longer available. Choose an authorized source or ask your administrator to check its grants.")
    static let inactiveSource = APIProblem(.notFound, code: "dataset_source_inactive",
                                           message: "This dataset belongs to a different workspace connection. Activate that connection to use it again.")
    private static let legacyPostgresSource = APIProblem(.notFound, code: "dataset_source_inactive",
        message: "This PostgreSQL dataset ID predates connection binding. Open the dataset from the current catalog.")
}

struct MySQLWorkspaceDatasets: WorkspaceDatasetBackend {
    let rowPolicy: WorkspaceRowPolicy
    let profiles: WorkspaceConnectionProfiles
    let curated: CuratedDatasetStore
    let joins: JoinReviewStore

    init(rowPolicy: WorkspaceRowPolicy, profiles: WorkspaceConnectionProfiles) {
        self.rowPolicy = rowPolicy
        self.profiles = profiles
        curated = CuratedDatasetStore(directory: profiles.curatedDirectory)
        joins = JoinReviewStore(directory: profiles.curatedDirectory.deletingLastPathComponent().appendingPathComponent("joins", isDirectory: true))
    }

    func hasDatasetGrant(_ access: WorkspaceAccess) -> Bool {
        access.role != .viewer
    }

    func publishedList(for access: WorkspaceAccess, on loop: any EventLoop) async throws -> [AuthorizedDataset] {
        guard hasDatasetGrant(access), !access.workspace.publishedDatasets.isEmpty else { return [] }
        return try await publishedList(for: access, connection: activeConnection(for: access), on: loop)
    }

    private func publishedList(for access: WorkspaceAccess, connection: WorkspaceMySQLConnection,
                               on loop: any EventLoop) async throws -> [AuthorizedDataset] {
        let profile = connection.profile
        let definitions = try await fixtureDatasets(for: access, connection: connection, on: loop)
        return try definitions.compactMap { published in
            guard let catalog = published.catalog(for: access.role),
                  profile.allows(published.view(in: profile.database)) else { return nil }
            return try authorize(published, catalog: catalog, connection: connection, access: access)
        }
    }

    func list(for access: WorkspaceAccess, cursor: String?, on loop: any EventLoop) async throws -> DatasetList {
        guard hasDatasetGrant(access) else { return DatasetList(datasets: [], nextCursor: nil) }
        let connection = try activeConnection(for: access)
        var summaries = cursor == nil ? try await publishedList(for: access, connection: connection, on: loop).map(DatasetSummary.init) : []
        if try rowPolicy.scope(for: access).rows != .all {
            guard cursor == nil else { throw MySQLCatalogDiscovery.invalidParameters }
            summaries += try await restrictedList(for: access, on: loop)
            try requireCurrentConnection(connection, access: access)
            return DatasetList(datasets: summaries, nextCursor: nil)
        }
        let profile = connection.profile
        let reserved = access.workspace.publishedDatasets.map { $0.view(in: profile.database) }
        guard !profile.allowedSchemas.isEmpty || profile.allowedViews.contains(where: { !reserved.contains($0) }) else {
            guard cursor == nil else { throw MySQLCatalogDiscovery.invalidParameters }
            return DatasetList(datasets: summaries, nextCursor: nil)
        }
        let parameters = MySQLCatalogDiscovery.Parameters(schema: nil, source: nil, cursor: cursor, limit: 50)
        let excluded = reserved.map { MySQLCatalogDiscovery.SourceName(schema: $0.schema, name: $0.view) }
        let cursorScope = "\(access.workspace.rawValue).\(connection.workRevision)"
        let page = try await MySQLWorkspaceQuery.discover(connection, profiles: profiles, cursorScope: cursorScope) {
            try await $0.list(parameters, excluding: excluded, on: loop)
        }
        for candidate in page.sources {
            let id = DiscoveredDatasetID(kind: .discovered, name: candidate.name)
            let curatedID = DiscoveredDatasetID(kind: .curated, name: candidate.name)
            summaries.append(DatasetSummary(id: id, label: "\(id.name.schema).\(id.name.name)",
                                            grain: DiscoveredDatasetFactory.grain, candidate: candidate))
            if let saved = try await curated.read(for: access.workspace, id: curatedID.value) {
                summaries.append(DatasetSummary(id: curatedID, label: saved.definition.label,
                                                grain: saved.definition.grain, candidate: candidate))
            }
        }
        try requireCurrent(connection, access: access)
        return DatasetList(datasets: summaries, nextCursor: page.nextCursor)
    }

    func resolve(_ id: String?, for access: WorkspaceAccess, on loop: any EventLoop) async throws -> AuthorizedDataset {
        guard hasDatasetGrant(access) else {
            throw APIProblem(.forbidden, code: "dataset_forbidden", message: "This account cannot read the dataset.")
        }
        if let id, let dynamic = DiscoveredDatasetID(id) {
            let binding: DatasetBinding
            let connection: WorkspaceMySQLConnection
            let scoped = access.role == .restrictedAnalyst
                ? restrictedSources(for: access).first { $0.source == dynamic.name } : nil
            if dynamic.kind == .curated {
                guard let record = try await curated.read(for: access.workspace, id: dynamic.value) else { throw Self.sourceUnavailable }
                let (metadata, active) = try await discoveredSource(dynamic, for: access,
                    includeKeys: record.definition.joinPaths?.isEmpty == false, on: loop)
                connection = active
                do {
                    let base = try DiscoveredDatasetFactory.binding(for: metadata, id: dynamic, draft: record.definition, revision: record.revision)
                    binding = try await attachJoins(record.definition.joinPaths ?? [], to: base, base: metadata, id: dynamic,
                                                   connection: connection, access: access, publishing: false, on: loop)
                } catch let problem as APIProblem where problem.code == "invalid_dataset_definition" {
                    throw DiscoveredDatasetFactory.changed
                }
            } else {
                let (metadata, active) = try await discoveredSource(dynamic, for: access, scoped: scoped, on: loop)
                connection = active
                binding = try DiscoveredDatasetFactory.binding(for: metadata, id: dynamic, scoped: scoped)
            }
            try await requireBucketTimeZone(for: binding, connection: connection, on: loop)
            try requireCurrentConnection(connection, access: access)
            guard let catalog = binding.catalog(for: access.role) else { throw Self.sourceUnavailable }
            let source = WorkspaceMySQLSource(connection: connection, view: binding.view(in: connection.profile.database))
            let permissions = try rowPolicy.permissions(for: access, dataset: binding, sourceRevision: source.revision)
            return AuthorizedDataset(catalog: catalog, published: binding, source: querySource(source), permissions: permissions)
        }
        guard let published = access.workspace.publishedDatasets.first(where: { $0.id == id }),
              let catalog = published.catalog(for: access.role) else { throw Self.notFound }
        let connection = try activeConnection(for: access)
        let profile = connection.profile
        guard profile.allows(published.view(in: profile.database)) else { throw Self.notFound }
        if !profile.allowedViews.contains(published.view(in: profile.database)) {
            guard try await fixtureDatasets(for: access, connection: connection, on: loop).contains(where: { $0.id == published.id }) else {
                throw Self.notFound
            }
        }
        return try authorize(published, catalog: catalog, connection: connection, access: access)
    }

    func requireBucketTimeZone(for dataset: DatasetBinding, connection: WorkspaceMySQLConnection,
                               on loop: any EventLoop) async throws {
        guard let zone = dataset.namedBucketTimeZone else { return }
        guard try await discover(connection, { try await $0.supportsTimeZone(zone, on: loop) }) else {
            throw APIProblem(.unprocessableEntity, code: "bucket_time_zone_unavailable",
                             message: "MySQL does not have rules for this reporting time zone. Load its time zone data or use UTC.")
        }
    }

    func discoveredSource(
        _ id: DiscoveredDatasetID, for access: WorkspaceAccess, includeKeys: Bool = false,
        scoped: WorkspaceMemberships.RestrictedSource? = nil, on loop: any EventLoop
    ) async throws -> (MySQLCatalogDiscovery.Source, WorkspaceMySQLConnection) {
        let restrictedBinding = access.role == .restrictedAnalyst && id.kind == .discovered && scoped?.source == id.name
        guard hasDatasetGrant(access), try rowPolicy.scope(for: access).rows == .all || restrictedBinding else {
            throw Self.sourceUnavailable
        }
        let connection = try activeConnection(for: access)
        let profile = connection.profile
        let sourceName = MySQLCatalogView(schema: id.name.schema, view: id.name.name)
        guard profile.allows(sourceName) else { throw Self.sourceUnavailable }
        let parameters = MySQLCatalogDiscovery.Parameters(schema: id.name.schema, source: id.name.name, cursor: nil, limit: 1)
        let page = try await discover(connection) { try await $0.read(parameters, includeKeys: includeKeys, on: loop) }
        guard let source = page.sources.first,
              source.kind != .view || !access.workspace.publishedDatasets.contains(where: { $0.view(in: profile.database) == sourceName }) else {
            throw Self.sourceUnavailable
        }
        try requireCurrentConnection(connection, access: access)
        guard try rowPolicy.scope(for: access).rows == .all || restrictedBinding else { throw Self.sourceUnavailable }
        return (source, connection)
    }

    private func restrictedSources(for access: WorkspaceAccess) -> [WorkspaceMemberships.RestrictedSource] {
        rowPolicy.memberships?.workspaces[access.workspace]?.restrictedSources ?? []
    }

    private func restrictedList(for access: WorkspaceAccess, on loop: any EventLoop) async throws -> [DatasetSummary] {
        var summaries: [DatasetSummary] = []
        for scoped in restrictedSources(for: access) {
            let id = DiscoveredDatasetID(kind: .discovered, name: scoped.source)
            do {
                let (metadata, _) = try await discoveredSource(id, for: access, scoped: scoped, on: loop)
                let binding = try DiscoveredDatasetFactory.binding(for: metadata, id: id, scoped: scoped)
                let candidate = MySQLCatalogDiscovery.Candidate(name: scoped.source, kind: metadata.kind, description: nil)
                summaries.append(.init(id: id, label: binding.definition.label, grain: binding.definition.grain, candidate: candidate))
            } catch let problem as APIProblem where problem.status == .notFound {
                continue
            }
        }
        return summaries
    }

    private func fixtureDatasets(
        for access: WorkspaceAccess, connection: WorkspaceMySQLConnection, on loop: any EventLoop
    ) async throws -> [DatasetBinding] {
        do {
            let definitions = try await profiles.fixtureDatasets(for: access.workspace, connection: connection, on: loop)
            try requireCurrentConnection(connection, access: access)
            return definitions
        } catch let problem as APIProblem {
            throw problem
        } catch {
            throw MySQLProfileError.queryUnavailable
        }
    }

    func requireCurrent(_ connection: WorkspaceMySQLConnection, access: WorkspaceAccess) throws {
        guard try rowPolicy.scope(for: access).rows == .all else { throw Self.sourceUnavailable }
        try requireCurrentConnection(connection, access: access)
    }

    private func requireCurrentConnection(_ connection: WorkspaceMySQLConnection, access: WorkspaceAccess) throws {
        let current = try activeConnection(for: access)
        guard current.workRevision == connection.workRevision else {
            throw APIProblem(.conflict, code: "profile_changed", message: "The workspace connection changed. Reload and try again.")
        }
    }

    func discover<T>(_ connection: WorkspaceMySQLConnection, _ read: (MySQLCatalogDiscovery) async throws -> T) async throws -> T {
        try await MySQLWorkspaceQuery.discover(connection, profiles: profiles, read)
    }

    private func activeConnection(for access: WorkspaceAccess) throws -> WorkspaceMySQLConnection {
        do {
            return try profiles.activeMySQLConnection(for: access.workspace)
        } catch {
            throw MySQLProfileError.queryUnavailable
        }
    }

    private func authorize(
        _ published: DatasetBinding, catalog: DatasetDefinition, connection: WorkspaceMySQLConnection, access: WorkspaceAccess
    ) throws -> AuthorizedDataset {
        let source: WorkspaceMySQLSource
        do {
            source = try profiles.source(for: connection, dataset: published)
        } catch {
            throw MySQLProfileError.queryUnavailable
        }
        let permissions = try rowPolicy.permissions(for: access, dataset: published, sourceRevision: source.revision)
        return AuthorizedDataset(catalog: catalog, published: published, source: querySource(source), permissions: permissions)
    }

    private func querySource(_ source: WorkspaceMySQLSource) -> DatasetSource {
        .init(name: .init(schema: source.view.schema, name: source.view.view),
              queries: MySQLWorkspaceQuery(source: source, profiles: profiles))
    }

    private static let notFound = WorkspaceDatasets.notFound
    static let sourceUnavailable = WorkspaceDatasets.sourceUnavailable
}
