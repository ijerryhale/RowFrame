//
//  PivotTransport.swift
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
import Vapor

struct PivotRequest: Content {
    private enum Operands: Codable, Sendable {
        case single(Value), list([Value]), range(Value, Value), none

        private enum CodingKeys: String, CodingKey { case value, values, lower, upper }

        init(from decoder: any Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            switch Set(fields.allKeys) {
            case [.value]: self = .single(try fields.decode(Value.self, forKey: .value))
            case [.values]: self = .list(try fields.decode([Value].self, forKey: .values))
            case [.lower, .upper]:
                self = .range(try fields.decode(Value.self, forKey: .lower), try fields.decode(Value.self, forKey: .upper))
            case []: self = .none
            default: throw InvalidShape.operands
            }
        }

        func encode(to encoder: any Encoder) throws {
            var fields = encoder.container(keyedBy: CodingKeys.self)
            switch self {
            case .single(let value): try fields.encode(value, forKey: .value)
            case .list(let values): try fields.encode(values, forKey: .values)
            case .range(let lower, let upper):
                try fields.encode(lower, forKey: .lower)
                try fields.encode(upper, forKey: .upper)
            case .none: break
            }
        }
    }

    struct Input: Codable, Sendable {
        private enum CodingKeys: String, CodingKey { case inputId }
        let inputId: String
        private let operands: Operands

        init(from decoder: any Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            inputId = try fields.decode(String.self, forKey: .inputId)
            operands = try Operands(from: decoder)
        }

        func encode(to encoder: any Encoder) throws {
            var fields = encoder.container(keyedBy: CodingKeys.self)
            try fields.encode(inputId, forKey: .inputId)
            try operands.encode(to: encoder)
        }

        func definition() throws -> PivotInput {
            let selection: PivotInput.Selection
            switch operands {
            case .single(let value): selection = .scalar(value.scalar)
            case .list(let values):
                selection = .members(try values.map {
                    guard case .member(let id) = $0.scalar else { throw InvalidShape.operands }
                    return id
                })
            case .range(let lower, let upper): selection = .range(lower: lower.scalar, upper: upper.scalar)
            case .none: throw InvalidShape.operands
            }
            return PivotInput(inputID: InputID(inputId), selection: selection)
        }
    }

    struct Filter: Codable, Sendable {
        private enum CodingKeys: String, CodingKey { case fieldId, `operator` }
        let fieldId: String
        let `operator`: PivotFilter.Operator
        private let operands: Operands

        init(from decoder: any Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            fieldId = try fields.decode(String.self, forKey: .fieldId)
            `operator` = try fields.decode(PivotFilter.Operator.self, forKey: .operator)
            operands = try Operands(from: decoder)
        }

        func encode(to encoder: any Encoder) throws {
            var fields = encoder.container(keyedBy: CodingKeys.self)
            try fields.encode(fieldId, forKey: .fieldId)
            try fields.encode(`operator`, forKey: .operator)
            try operands.encode(to: encoder)
        }

        func definition() throws -> PivotFilter {
            let predicate: PivotFilter.Predicate
            switch (self.operator, operands) {
            case (.equals, .single(let value)): predicate = .equals(value.scalar)
            case (.oneOf, .list(let values)): predicate = .oneOf(values.map(\.scalar))
            case (.between, .range(let lower, let upper)): predicate = .between(lower: lower.scalar, upper: upper.scalar)
            case (.isNull, .none): predicate = .isNull
            case (.isBlank, .none): predicate = .isBlank
            case (let operation, .single(let value)):
                guard let comparison = PivotFilter.Comparison(rawValue: operation.rawValue) else { throw InvalidShape.operands }
                predicate = .compare(comparison, value.scalar)
            default: throw InvalidShape.operands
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

    private enum InvalidShape: Error { case operands }

    let datasetId: String
    let rows: [String]
    let columns: [String]
    let measures: [String]
    let filters: [Filter]
    let inputs: [Input]

    func definition() throws -> PivotDefinition {
        let filters: [PivotFilter]
        do {
            filters = try self.filters.map { try $0.definition() }
        } catch {
            throw APIProblem(.unprocessableEntity, code: "invalid_pivot", message: "Check the filter operator and its values.")
        }
        guard filters.count <= 16, filters.reduce(0, { $0 + $1.predicate.operands.count }) <= 128 else {
            throw APIProblem(.unprocessableEntity, code: "invalid_pivot", message: "A pivot supports up to 16 filters and 128 filter values.")
        }
        return try PivotDefinition(datasetID: DatasetID(datasetId), rows: rows.map(FieldID.init), columns: columns.map(FieldID.init),
                                   measures: measures.map(MeasureID.init), filters: filters, inputs: Self.inputDefinitions(inputs))
    }

    static func inputDefinitions(_ inputs: [Input]) throws -> [PivotInput] {
        let definitions = try inputs.enumerated().map { index, input in
            do { return try input.definition() } catch {
                let message = "Check the input selection and its values."
                throw APIProblem(.unprocessableEntity, code: "invalid_pivot", message: message,
                                 details: [.init(path: "/inputs/\(index)", message: message)])
            }
        }
        guard definitions.reduce(0, { $0 + $1.selection.predicate.operands.count }) <= 128 else {
            let message = "A pivot supports up to 128 input values."
            throw APIProblem(.unprocessableEntity, code: "invalid_pivot", message: message,
                             details: [.init(path: "/inputs", message: message)])
        }
        return definitions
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
    struct Hierarchy: Codable, Sendable {
        struct Path: Codable, Sendable {
            let key: String
            let level: Int
            let members: [Member]
            let detailIndex: Int?
        }

        struct Subtotal: Codable, Sendable {
            let rowKey: String
            let columnKey: String
            let rowLevel: Int
            let columnLevel: Int
            let values: [Value?]
        }

        let rowPaths: [Path]
        let columnPaths: [Path]
        let subtotals: [Subtotal]
        let measureRollups: [[MeasureRollup]]
    }

    let rows: [Axis]
    let columns: [Axis]
    let measures: [Measure]
    let cells: [Cell]
    let totals: [Total]
    let hierarchy: Hierarchy?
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
