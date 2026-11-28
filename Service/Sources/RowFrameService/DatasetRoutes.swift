import RowFrameCore
import Vapor

struct DatasetRoutes: Sendable {
    let datasets: WorkspaceDatasets

    func register(on routes: any RoutesBuilder) {
        routes.get("datasets") { request in
            let access = try request.auth.require(WorkspaceAccess.self)
            return DatasetList(datasets: try datasets.list(for: access).map { DatasetSummary($0.catalog) })
        }
        routes.get("datasets", ":datasetId") { request in
            let access = try request.auth.require(WorkspaceAccess.self)
            return DatasetMetadata(try datasets.resolve(request.parameters.get("datasetId"), for: access))
        }
    }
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
        let format: String
        let allowedPlacements: [String]
    }

    struct Measure: Content {
        let id: String
        let label: String
        let aggregation: String
        let fieldId: String?
        let format: String
        let unit: String
        let validRollups: [String]

        init(_ measure: MeasureDefinition) {
            id = measure.id.rawValue
            label = measure.label
            format = measure.format.rawValue
            unit = measure.unit
            validRollups = MeasureRollup.allCases.filter { measure.validRollups.contains($0) }.map(\.rawValue)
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
        let memberFieldId: String?
    }

    let id: String
    let label: String
    let grain: String
    let revision: String
    let fields: [Field]
    let measures: [Measure]
    let inputs: [Input]

    init(_ dataset: AuthorizedDataset) {
        let definition = dataset.catalog
        id = definition.id.rawValue
        label = definition.label
        grain = definition.grain
        revision = dataset.published.revision
        fields = definition.fields.map { field in
            Field(
                id: field.id.rawValue,
                label: field.label,
                valueType: field.valueType.rawValue,
                format: field.format.rawValue,
                allowedPlacements: [FieldPlacement.rows, .columns, .filters]
                    .filter { field.allowedPlacements.contains($0) }.map(\.rawValue)
            )
        }
        measures = definition.measures.map(Measure.init)
        inputs = definition.inputs.map {
            Input(id: $0.id.rawValue, label: $0.label, valueType: $0.valueType.rawValue, required: $0.isRequired,
                  memberFieldId: dataset.published.inputs[$0.id]?.field.rawValue)
        }
    }
}
