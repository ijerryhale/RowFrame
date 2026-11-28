import RowFrameCore
import Vapor

struct PivotRequest: Content {
    struct Input: Codable, Sendable {
        let inputId: String
        let value: Value

        var definition: PivotInput { PivotInput(inputID: InputID(inputId), value: value.scalar) }
    }

    struct Filter: Codable, Sendable {
        enum Operator: String, Codable, Sendable { case equals, oneOf }
        let fieldId: String
        let `operator`: Operator
        let value: Value?
        let values: [Value]?

        func definition() throws -> PivotFilter {
            let predicate: PivotFilter.Predicate
            switch self.operator {
            case .equals:
                guard let value, values == nil else { throw InvalidShape.filter }
                predicate = .equals(value.scalar)
            case .oneOf:
                guard let values, value == nil else { throw InvalidShape.filter }
                predicate = .oneOf(values.map(\.scalar))
            }
            return PivotFilter(fieldID: FieldID(fieldId), predicate: predicate)
        }
    }

    struct Value: Codable, Sendable {
        enum CodingKeys: String, CodingKey { case type, value }
        let scalar: PivotValue

        init(_ scalar: PivotValue) { self.scalar = scalar }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let tag = try container.decode(String.self, forKey: .type)
            guard let type = ValueType(rawValue: tag) else {
                throw DecodingError.dataCorruptedError(forKey: .type, in: container, debugDescription: "Unknown pivot value type")
            }
            switch type {
            case .text: scalar = .text(try container.decode(String.self, forKey: .value))
            case .integer: scalar = .integer(try container.decode(String.self, forKey: .value))
            case .decimal: scalar = .decimal(try container.decode(String.self, forKey: .value))
            case .boolean: scalar = .boolean(try container.decode(Bool.self, forKey: .value))
            case .date: scalar = .date(try container.decode(String.self, forKey: .value))
            case .member: scalar = .member(MemberID(try container.decode(String.self, forKey: .value)))
            }
        }

        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(scalar.type.rawValue, forKey: .type)
            switch scalar {
            case .text(let text), .integer(let text), .decimal(let text), .date(let text):
                try container.encode(text, forKey: .value)
            case .boolean(let flag):
                try container.encode(flag, forKey: .value)
            case .member(let memberID):
                try container.encode(memberID.rawValue, forKey: .value)
            }
        }
    }

    private enum InvalidShape: Error { case filter }

    let datasetId: String
    let rows: [String]
    let columns: [String]
    let measures: [String]
    let filters: [Filter]
    let inputs: [Input]

    func definition() throws -> PivotDefinition {
        let valueCount = filters.reduce(0) { $0 + ($1.values?.count ?? 1) }
        guard filters.count <= 16, valueCount <= 128 else {
            throw APIProblem(.unprocessableEntity, code: "invalid_pivot", message: "A pivot supports up to 16 filters and 128 filter values.")
        }
        do {
            return try PivotDefinition(
                datasetID: DatasetID(datasetId),
                rows: rows.map(FieldID.init),
                columns: columns.map(FieldID.init),
                measures: measures.map(MeasureID.init),
                filters: filters.map { try $0.definition() },
                inputs: inputs.map(\.definition)
            )
        } catch {
            throw APIProblem(.unprocessableEntity, code: "invalid_pivot", message: "Check the filter operator and its values.")
        }
    }
}

struct PivotResult: Content {
    struct Member: Codable, Hashable, Sendable {
        let fieldId: String
        let memberId: String?
        let label: String

        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(fieldId, forKey: .fieldId)
            try container.encode(memberId, forKey: .memberId)
            try container.encode(label, forKey: .label)
        }
    }
    struct Axis: Codable, Sendable {
        let members: [Member]
    }
    struct Measure: Codable, Sendable {
        enum Kind: String, Codable, Sendable { case integer, decimal }
        let id: String
        let label: String
        let valueType: Kind
        let format: String
        var unit: String
        let decimalScale: Int?
        var currencyCode: String?
    }
    struct Value: Codable, Sendable {
        let type: Measure.Kind
        let value: String
    }
    struct Cell: Codable, Sendable {
        let row: Int
        let column: Int
        let values: [Value?]
    }
    struct Total: Codable, Sendable {
        let rowLevel: Int
        let columnLevel: Int
        let row: Int?
        let column: Int?
        let values: [Value?]
    }

    let rows: [Axis]
    let columns: [Axis]
    let measures: [Measure]
    let cells: [Cell]
    let totals: [Total]
}

struct MemberPage: Content {
    struct Member: Codable, Sendable {
        let id: String
        let label: String
        let value: PivotRequest.Value?
    }
    let members: [Member]
    let nextCursor: String?
}
