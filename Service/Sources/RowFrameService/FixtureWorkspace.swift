import RowFrameCore
import Vapor

enum FixtureAccount: String, Sendable {
    case developmentAdmin = "fixture-admin"
    case testAdmin = "fixture-test-admin"
    case analyst = "fixture-analyst"
    case restricted = "fixture-restricted"
    case peer = "fixture-peer"
    case viewer = "fixture-viewer"
    case outsider = "fixture-outsider"

    var displayName: String {
        switch self {
        case .developmentAdmin: "Fixture Development administrator"
        case .testAdmin: "Fixture Test administrator"
        case .analyst: "Fixture analyst"
        case .restricted: "Fixture restricted analyst"
        case .peer: "Fixture peer analyst"
        case .viewer: "Fixture viewer"
        case .outsider: "Fixture outsider"
        }
    }
}

enum FixtureRole: String, Codable, Sendable {
    case administrator, broadAnalyst, restrictedAnalyst, viewer

    var datasets: [DatasetDefinition] {
        switch self {
        case .administrator, .broadAnalyst: [FixtureWorkspace.dataset]
        case .restrictedAnalyst: [FixtureWorkspace.restrictedDataset]
        case .viewer: []
        }
    }
}

struct WorkspaceAccess: Authenticatable, Sendable {
    let workspace: FixtureWorkspace
    let identity: OIDCIdentity
    let account: FixtureAccount
    let role: FixtureRole

    var datasets: [DatasetDefinition] { role.datasets }
    var canManageConnection: Bool { role == .administrator }

    func dataset(_ id: String?) throws -> DatasetDefinition {
        guard !datasets.isEmpty else {
            throw APIProblem(.forbidden, code: "dataset_forbidden", message: "This account cannot read the dataset.")
        }
        guard let dataset = datasets.first(where: { $0.id.rawValue == id }) else {
            throw APIProblem(.notFound, code: "dataset_not_found", message: "Dataset not found.")
        }
        return dataset
    }
}

enum FixtureWorkspace: String, CaseIterable, Sendable {
    case development = "fixture"
    case test = "fixture-test"

    var summary: WorkspaceSummary {
        switch self {
        case .development: .init(id: rawValue, label: "Fixture workspace", environment: .development)
        case .test: .init(id: rawValue, label: "Fixture verification workspace", environment: .test)
        }
    }

    var provider: DevelopmentOIDC.Provider {
        switch self {
        case .development: .init(port: 8444, clientID: "rowframe-local")
        case .test: .init(port: 8445, clientID: "rowframe-test")
        }
    }

    func access(for identity: OIDCIdentity) -> WorkspaceAccess? {
        guard identity.issuer == provider.issuer, let account = FixtureAccount(rawValue: identity.subject) else { return nil }
        let role: FixtureRole
        switch (self, account) {
        case (.development, .developmentAdmin), (.test, .testAdmin): role = .administrator
        case (_, .analyst), (.development, .peer): role = .broadAnalyst
        case (.development, .restricted): role = .restrictedAnalyst
        case (.development, .viewer): role = .viewer
        default: return nil
        }
        return WorkspaceAccess(workspace: self, identity: identity, account: account, role: role)
    }

    static let dataset = DatasetDefinition(
        id: DatasetID("order-lines"),
        label: "Order lines",
        grain: "One row per order line",
        fields: [
            .init(id: FieldID("region"), label: "Region", valueType: .member, allowedPlacements: [.rows, .columns, .filters]),
            .init(id: FieldID("channel"), label: "Channel", valueType: .member, allowedPlacements: [.rows, .columns, .filters]),
            .init(id: FieldID("line-amount"), label: "Line amount", valueType: .decimal, allowedPlacements: [.filters]),
        ],
        measures: [
            .init(id: MeasureID("sum-line-amount"), label: "Line amount", aggregation: .sum(FieldID("line-amount"))),
            .init(id: MeasureID("row-count"), label: "Row count", aggregation: .rowCount),
        ]
    )

    static let restrictedDataset: DatasetDefinition = {
        let fields = dataset.fields.filter { $0.id == FieldID("region") }
        let allowedFields = Set(fields.map(\.id))
        let measures = dataset.measures.filter { measure in
            switch measure.aggregation {
            case .sum(let source): allowedFields.contains(source)
            case .rowCount: true
            }
        }
        return DatasetDefinition(id: dataset.id, label: dataset.label, grain: dataset.grain, fields: fields, measures: measures)
    }()

    static func register(on routes: any RoutesBuilder) {
        routes.get("datasets") { request in
            let access = try request.auth.require(WorkspaceAccess.self)
            return DatasetList(datasets: access.datasets.map(DatasetSummary.init))
        }
        routes.get("datasets", ":datasetId") { request in
            let access = try request.auth.require(WorkspaceAccess.self)
            return DatasetMetadata(try access.dataset(request.parameters.get("datasetId")))
        }
    }
}

struct WorkspaceSummary: Content {
    enum Environment: String, Codable, Sendable { case development, test, production }

    let id: String
    let label: String
    let environment: Environment
}

private struct DatasetList: Content {
    let datasets: [DatasetSummary]
}

private struct DatasetSummary: Content {
    let id: String
    let label: String
    let grain: String

    init(_ definition: DatasetDefinition) {
        id = definition.id.rawValue
        label = definition.label
        grain = definition.grain
    }
}

private struct DatasetMetadata: Content {
    struct Field: Content {
        let id: String
        let label: String
        let valueType: String
        let allowedPlacements: [String]
    }

    struct Measure: Content {
        let id: String
        let label: String
        let aggregation: String
        let fieldId: String?

        init(_ measure: MeasureDefinition) {
            id = measure.id.rawValue
            label = measure.label
            switch measure.aggregation {
            case .sum(let field):
                aggregation = "sum"
                fieldId = field.rawValue
            case .rowCount:
                aggregation = "rowCount"
                fieldId = nil
            }
        }
    }

    struct Input: Content {
        let id: String
        let label: String
        let valueType: String
        let required: Bool
    }

    let id: String
    let label: String
    let grain: String
    let fields: [Field]
    let measures: [Measure]
    let inputs: [Input]

    init(_ definition: DatasetDefinition) {
        id = definition.id.rawValue
        label = definition.label
        grain = definition.grain
        fields = definition.fields.map { field in
            Field(
                id: field.id.rawValue,
                label: field.label,
                valueType: field.valueType.rawValue,
                allowedPlacements: [FieldPlacement.rows, .columns, .filters]
                    .filter { field.allowedPlacements.contains($0) }.map(\.rawValue)
            )
        }
        measures = definition.measures.map(Measure.init)
        inputs = definition.inputs.map {
            Input(id: $0.id.rawValue, label: $0.label, valueType: $0.valueType.rawValue, required: $0.isRequired)
        }
    }
}
