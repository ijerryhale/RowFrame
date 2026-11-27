import RowFrameCore
import Vapor

enum FixtureAccount: String, Sendable {
    case analyst = "fixture-analyst"
    case peer = "fixture-peer"
    case viewer = "fixture-viewer"
    case outsider = "fixture-outsider"

    var displayName: String {
        switch self {
        case .analyst: "Fixture analyst"
        case .peer: "Fixture peer analyst"
        case .viewer: "Fixture viewer"
        case .outsider: "Fixture outsider"
        }
    }

    var workspace: WorkspaceSummary? {
        self == .outsider ? nil : FixtureWorkspace.summary
    }

    func canRead(_ datasetID: DatasetID) -> Bool {
        (self == .analyst || self == .peer) && datasetID == FixtureWorkspace.dataset.id
    }
}

enum FixtureWorkspace {
    static let summary = WorkspaceSummary(id: "fixture", label: "Fixture workspace")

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

    static func register(on routes: any RoutesBuilder) {
        routes.get("datasets") { request in
            let account = try workspaceAccount(request)
            let permitted = account.canRead(dataset.id)
            return DatasetList(datasets: permitted ? [DatasetSummary(dataset)] : [])
        }
        routes.get("datasets", ":datasetId") { request in
            DatasetMetadata(try authorizedDataset(request.parameters.get("datasetId"), for: request))
        }
    }

    static func authorizedDataset(_ id: String?, for request: Request) throws -> DatasetDefinition {
        let account = try workspaceAccount(request)
        guard account.canRead(dataset.id) else {
            throw APIProblem(.forbidden, code: "dataset_forbidden", message: "This account cannot read the dataset.")
        }
        guard id == dataset.id.rawValue else {
            throw APIProblem(.notFound, code: "dataset_not_found", message: "Dataset not found.")
        }
        return dataset
    }

    static func workspaceAccount(_ request: Request) throws -> FixtureAccount {
        let account = try request.auth.require(BrowserSession.self).account
        guard account.workspace != nil else {
            throw APIProblem(.forbidden, code: "workspace_forbidden", message: "This account has no workspace access.")
        }
        return account
    }
}

struct WorkspaceSummary: Content {
    let id: String
    let label: String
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
