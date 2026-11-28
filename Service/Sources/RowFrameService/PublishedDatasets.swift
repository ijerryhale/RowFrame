import RowFrameCore
import Vapor

enum MySQLFieldBinding: Sendable {
    case unsignedMember(id: String, label: String)
    case decimal(column: String, precision: Int, scale: Int)

    var valueColumn: String {
        switch self {
        case .unsignedMember(let id, _): id
        case .decimal(let column, _, _): column
        }
    }

    var columns: [String] {
        switch self {
        case .unsignedMember(let id, let label): [id, label]
        case .decimal(let column, _, _): [column]
        }
    }
}

struct PublishedDataset: Sendable {
    struct MemberInput: Sendable {
        let field: FieldID
        let approvedIDs: Set<UInt64>
    }

    let definition: DatasetDefinition
    // Increment when a published definition or its bindings change.
    let revision: String
    let viewName: String
    let fields: [FieldID: MySQLFieldBinding]
    let inputs: [InputID: MemberInput]
    let rowPolicyField: FieldID?
    let fieldGrants: [FixtureRole: Set<FieldID>]

    var id: String { definition.id.rawValue }

    func view(in schema: String) -> MySQLCatalogView {
        .init(schema: schema, view: viewName)
    }

    func catalog(for role: FixtureRole) -> DatasetDefinition? {
        guard let granted = fieldGrants[role] else { return nil }
        let grantedInputs = definition.inputs.filter { input in
            inputs[input.id].map { granted.contains($0.field) } ?? false
        }
        guard definition.inputs.filter(\.isRequired).allSatisfy({ input in
            grantedInputs.contains { $0.id == input.id }
        }) else { return nil }
        return DatasetDefinition(
            id: definition.id, label: definition.label, grain: definition.grain,
            fields: definition.fields.filter { granted.contains($0.id) },
            measures: definition.measures.filter {
                switch $0.aggregation {
                case .sum(let source): granted.contains(source)
                case .rowCount: true
                }
            },
            inputs: grantedInputs
        )
    }

    private static let region = FieldID("region")
    private static let channel = FieldID("channel")
    private static let amount = FieldID("line-amount")
    private static let eventType = FieldID("event-type")
    private static let regionInput = InputID("selected-region")
    private static let rollups = Set(MeasureRollup.allCases)
    private static let rowCount = MeasureDefinition(
        id: MeasureID("row-count"), label: "Row count", aggregation: .rowCount, format: .integer,
        unit: "rows", validRollups: rollups
    )

    static let orderLines = PublishedDataset(
        definition: .init(
            id: DatasetID("order-lines"), label: "Order lines", grain: "One row per order line",
            fields: [
                .init(id: region, label: "Region", valueType: .member, allowedPlacements: [.rows, .columns, .filters]),
                .init(id: channel, label: "Channel", valueType: .member, allowedPlacements: [.rows, .columns, .filters]),
                .init(id: amount, label: "Line amount", valueType: .decimal, allowedPlacements: [.filters]),
            ],
            measures: [
                .init(id: MeasureID("sum-line-amount"), label: "Line amount", aggregation: .sum(amount),
                      format: .decimal, unit: "fixture currency", validRollups: rollups),
                rowCount,
            ]
        ),
        revision: "1", viewName: "approved_order_lines",
        fields: [
            region: .unsignedMember(id: "region_id", label: "region_label"),
            channel: .unsignedMember(id: "channel_id", label: "channel_label"),
            amount: .decimal(column: "line_amount", precision: 24, scale: 2),
        ],
        inputs: [:], rowPolicyField: region,
        fieldGrants: [.administrator: [region, channel, amount], .broadAnalyst: [region, channel, amount],
                      .restrictedAnalyst: [region]]
    )

    static let orderEvents = PublishedDataset(
        definition: .init(
            id: DatasetID("order-events"), label: "Order events", grain: "One row per order event",
            fields: [
                .init(id: region, label: "Region", valueType: .member, allowedPlacements: [.rows, .columns, .filters]),
                .init(id: eventType, label: "Event type", valueType: .member, allowedPlacements: [.rows, .columns, .filters]),
            ],
            measures: [rowCount],
            inputs: [.init(id: regionInput, label: "Region", valueType: .member, isRequired: true)]
        ),
        revision: "1", viewName: "approved_order_events",
        fields: [
            region: .unsignedMember(id: "territory_id", label: "territory_name"),
            eventType: .unsignedMember(id: "event_type_id", label: "event_type_name"),
        ],
        inputs: [regionInput: MemberInput(field: region, approvedIDs: FixtureRowPolicy.fixtureRegions)],
        rowPolicyField: region,
        fieldGrants: [.administrator: [region, eventType], .broadAnalyst: [region, eventType],
                      .restrictedAnalyst: [region, eventType]]
    )
}

extension FixtureWorkspace {
    var publishedDatasets: [PublishedDataset] {
        switch self {
        case .development, .test: [.orderLines, .orderEvents]
        }
    }
}

struct AuthorizedDataset: Sendable {
    let catalog: DatasetDefinition
    let published: PublishedDataset
    let source: WorkspaceMySQLSource
    let permissions: PivotPermissions
}

struct WorkspaceDatasets: Sendable {
    let rowPolicy: FixtureRowPolicy
    let profiles: WorkspaceMySQLProfiles

    func hasDatasetGrant(_ access: WorkspaceAccess) -> Bool {
        access.workspace.publishedDatasets.contains { $0.fieldGrants[access.role] != nil }
    }

    func list(for access: WorkspaceAccess) throws -> [AuthorizedDataset] {
        guard hasDatasetGrant(access) else { return [] }
        let profile = try activeProfile(for: access)
        return try access.workspace.publishedDatasets.compactMap { published in
            guard let catalog = published.catalog(for: access.role),
                  profile.allows(published.view(in: profile.database)) else { return nil }
            return try authorize(published, catalog: catalog, profile: profile, access: access)
        }
    }

    func resolve(_ id: String?, for access: WorkspaceAccess) throws -> AuthorizedDataset {
        guard hasDatasetGrant(access) else {
            throw APIProblem(.forbidden, code: "dataset_forbidden", message: "This account cannot read the dataset.")
        }
        guard let published = access.workspace.publishedDatasets.first(where: { $0.id == id }),
              let catalog = published.catalog(for: access.role) else { throw Self.notFound }
        let profile = try activeProfile(for: access)
        guard profile.allows(published.view(in: profile.database)) else { throw Self.notFound }
        return try authorize(published, catalog: catalog, profile: profile, access: access)
    }

    private func activeProfile(for access: WorkspaceAccess) throws -> MySQLConnectionProfile {
        do {
            return try profiles.activeProfile(for: access.workspace)
        } catch {
            throw MySQLProfileError.queryUnavailable
        }
    }

    private func authorize(
        _ published: PublishedDataset, catalog: DatasetDefinition, profile: MySQLConnectionProfile, access: WorkspaceAccess
    ) throws -> AuthorizedDataset {
        let source: WorkspaceMySQLSource
        do {
            source = try profiles.source(for: profile, dataset: published)
        } catch {
            throw MySQLProfileError.queryUnavailable
        }
        let permissions = try rowPolicy.permissions(for: access, dataset: published, sourceRevision: source.revision)
        return AuthorizedDataset(catalog: catalog, published: published, source: source, permissions: permissions)
    }

    static let notFound = APIProblem(.notFound, code: "dataset_not_found", message: "Dataset not found.")
}
