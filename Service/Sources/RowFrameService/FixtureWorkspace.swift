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

    func account(for identity: OIDCIdentity) -> FixtureAccount? {
        guard identity.issuer == provider.issuer, let account = FixtureAccount(rawValue: identity.subject) else { return nil }
        switch self {
        case .development: return account == .outsider ? nil : account
        case .test: return account == .analyst ? account : nil
        }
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

    static func register(on routes: any RoutesBuilder) {
        routes.get("datasets") { request in
            let session = try request.auth.require(BrowserSession.self)
            return DatasetList(datasets: canReadDataset(session) ? [DatasetSummary(dataset)] : [])
        }
        routes.get("datasets", ":datasetId") { request in
            DatasetMetadata(try authorizedDataset(request.parameters.get("datasetId"), for: request))
        }
    }

    static func authorizedDataset(_ id: String?, for request: Request) throws -> DatasetDefinition {
        let session = try request.auth.require(BrowserSession.self)
        guard canReadDataset(session) else {
            throw APIProblem(.forbidden, code: "dataset_forbidden", message: "This account cannot read the dataset.")
        }
        guard id == dataset.id.rawValue else {
            throw APIProblem(.notFound, code: "dataset_not_found", message: "Dataset not found.")
        }
        return dataset
    }

    static func canReadDataset(_ session: BrowserSession) -> Bool {
        session.workspace == .development && (session.account == .analyst || session.account == .peer)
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
