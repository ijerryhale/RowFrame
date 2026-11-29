//
//  PivotDefinition.swift
//  RowFrame
//
//  Copyright (c) 2026 Jerry Hale.
//
//  This file is part of RowFrame and is licensed under the GNU Affero
//  General Public License, version 3 only. See LICENSE for the full text.
//
//  SPDX-License-Identifier: AGPL-3.0-only
//

public struct DatasetID: Hashable, Sendable {
    public let rawValue: String
    public init(_ rawValue: String) { self.rawValue = rawValue }
}

public struct FieldID: Hashable, Sendable {
    public let rawValue: String
    public init(_ rawValue: String) { self.rawValue = rawValue }
}

public struct MeasureID: Hashable, Sendable {
    public let rawValue: String
    public init(_ rawValue: String) { self.rawValue = rawValue }
}

public struct InputID: Hashable, Sendable {
    public let rawValue: String
    public init(_ rawValue: String) { self.rawValue = rawValue }
}

public struct MemberID: Hashable, Sendable {
    public let rawValue: String
    public init(_ rawValue: String) { self.rawValue = rawValue }
}

public enum ValueType: String, Sendable {
    case text, integer, decimal, boolean, date, member

    public var isOrdered: Bool { self == .integer || self == .decimal || self == .date }
}

public enum PivotValue: Equatable, Sendable {
    case text(String)
    case integer(String)
    case decimal(String)
    case boolean(Bool)
    case date(String)
    case member(MemberID)

    public var type: ValueType {
        switch self {
        case .text: .text
        case .integer: .integer
        case .decimal: .decimal
        case .boolean: .boolean
        case .date: .date
        case .member: .member
        }
    }

    var isWellFormed: Bool {
        switch self {
        case .text, .boolean:
            return true
        case .integer(let value):
            return Self.isNumber(value, allowsFraction: false)
        case .decimal(let value):
            return Self.isNumber(value, allowsFraction: true)
        case .date(let value):
            return Self.isCalendarDate(value)
        case .member(let id):
            return !id.rawValue.isEmpty
        }
    }

    private static func isNumber(_ value: String, allowsFraction: Bool) -> Bool {
        let unsigned = value.first == "-" ? value.dropFirst() : value[...]
        let parts = unsigned.split(separator: ".", omittingEmptySubsequences: false)
        return (1...(allowsFraction ? 2 : 1)).contains(parts.count) && parts.allSatisfy(isDigits)
    }

    private static func isDigits(_ value: Substring) -> Bool {
        !value.isEmpty && value.utf8.allSatisfy { (48...57).contains($0) }
    }

    private static func isCalendarDate(_ value: String) -> Bool {
        let parts = value.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.map({ $0.utf8.count }) == [4, 2, 2], parts.allSatisfy(isDigits),
              let year = Int(parts[0]), year > 0,
              let month = Int(parts[1]), (1...12).contains(month),
              let day = Int(parts[2]), day > 0 else {
            return false
        }
        let isLeapYear = year.isMultiple(of: 400) || (year.isMultiple(of: 4) && !year.isMultiple(of: 100))
        let daysPerMonth = [31, isLeapYear ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
        return day <= daysPerMonth[month - 1]
    }
}

public enum FieldPlacement: String, Sendable {
    case rows, columns, filters
}

public enum DisplayFormat: String, Sendable {
    case text, integer, decimal, boolean, date, member, currency, percentage, rate

    fileprivate init(_ type: ValueType) {
        switch type {
        case .text: self = .text
        case .integer: self = .integer
        case .decimal: self = .decimal
        case .boolean: self = .boolean
        case .date: self = .date
        case .member: self = .member
        }
    }
}

public struct FieldDefinition: Sendable {
    public let id: FieldID
    public let label: String
    public let valueType: ValueType
    public let format: DisplayFormat
    public let allowedPlacements: Set<FieldPlacement>
    public let supportsBlankSelection: Bool

    public init(id: FieldID, label: String, valueType: ValueType, format: DisplayFormat? = nil,
                allowedPlacements: Set<FieldPlacement>, supportsBlankSelection: Bool = false) {
        self.id = id
        self.label = label
        self.valueType = valueType
        self.format = format ?? DisplayFormat(valueType)
        self.allowedPlacements = allowedPlacements
        self.supportsBlankSelection = valueType == .text || supportsBlankSelection
    }

    public var filterOperators: [PivotFilter.Operator] {
        guard allowedPlacements.contains(.filters) else { return [] }
        return PivotFilter.Operator.allCases.filter { operation in
            switch operation {
            case .between, .lessThan, .lessThanOrEqual, .greaterThan, .greaterThanOrEqual: valueType.isOrdered
            case .isBlank: supportsBlankSelection
            default: true
            }
        }
    }
}

public struct WeightedRatio: Equatable, Sendable {
    public enum EligibleRows: String, Codable, Sendable { case pairedNonNull }
    public enum Rounding: String, Codable, Sendable { case halfAwayFromZero }
    public enum ZeroDenominator: String, Codable, Sendable { case null }

    public let numerator: FieldID
    public let denominator: FieldID
    public let eligibleRows: EligibleRows
    public let rounding: Rounding
    public let zeroDenominator: ZeroDenominator

    public init(numerator: FieldID, denominator: FieldID, eligibleRows: EligibleRows, rounding: Rounding,
                zeroDenominator: ZeroDenominator) {
        self.numerator = numerator
        self.denominator = denominator
        self.eligibleRows = eligibleRows
        self.rounding = rounding
        self.zeroDenominator = zeroDenominator
    }
}

public struct PercentOfTotal: Equatable, Sendable {
    public enum Denominator: String, Codable, Sendable { case grandTotal, rowTotal, columnTotal }

    public let baseMeasureID: MeasureID
    public let denominator: Denominator

    public init(baseMeasureID: MeasureID, denominator: Denominator) {
        self.baseMeasureID = baseMeasureID
        self.denominator = denominator
    }
}

public enum MeasureAggregation: Equatable, Sendable {
    public enum Kind: String, Sendable {
        case sum, min, max, average, distinctCount, rowCount, weightedRatio, percentOfTotal

        public var isNumericAggregate: Bool {
            switch self {
            case .sum, .min, .max, .average, .weightedRatio, .percentOfTotal: true
            case .distinctCount, .rowCount: false
            }
        }
    }

    case sum(FieldID)
    case min(FieldID)
    case max(FieldID)
    case average(FieldID)
    case distinctCount(FieldID)
    case rowCount
    case weightedRatio(WeightedRatio)
    case percentOfTotal(PercentOfTotal)

    public var kind: Kind {
        switch self {
        case .sum: .sum
        case .min: .min
        case .max: .max
        case .average: .average
        case .distinctCount: .distinctCount
        case .rowCount: .rowCount
        case .weightedRatio: .weightedRatio
        case .percentOfTotal: .percentOfTotal
        }
    }

    public var fieldID: FieldID? {
        switch self {
        case .sum(let field), .min(let field), .max(let field), .average(let field), .distinctCount(let field): field
        case .rowCount, .weightedRatio, .percentOfTotal: nil
        }
    }

    public var fieldIDs: [FieldID] {
        if case .weightedRatio(let ratio) = self { return [ratio.numerator, ratio.denominator] }
        return fieldID.map { [$0] } ?? []
    }

    public func resultType(operand: ValueType?) -> ValueType {
        switch self {
        case .rowCount, .distinctCount: .integer
        case .min, .max: operand == .integer ? .integer : .decimal
        case .sum, .average, .weightedRatio, .percentOfTotal: .decimal
        }
    }
}

public enum MeasureCurrency: Equatable, Sendable {
    case scoped(FieldID)
    case fixed(String)
    case unresolved

    public static func isCode(_ code: String) -> Bool {
        code.utf8.count == 3 && code.utf8.allSatisfy { (65...90).contains($0) }
    }
}

public enum MeasureRollup: String, CaseIterable, Codable, Sendable {
    case rowTotal, columnTotal, grandTotal

    public static func required(rowLevel: Int, columnLevel: Int, rowDepth: Int, columnDepth: Int) -> Set<Self> {
        if rowLevel == rowDepth && columnLevel == columnDepth { return [] }
        if rowLevel == 0 && columnLevel == 0 { return [.grandTotal] }
        var rollups: Set<Self> = []
        if columnLevel < columnDepth { rollups.insert(.rowTotal) }
        if rowLevel < rowDepth { rollups.insert(.columnTotal) }
        return rollups
    }
}

public struct MeasureDefinition: Sendable {
    public let id: MeasureID
    public let label: String
    public let aggregation: MeasureAggregation
    public let format: DisplayFormat
    public let unit: String
    public let validRollups: Set<MeasureRollup>
    public let decimalScale: Int?
    public let currency: MeasureCurrency?

    public init(id: MeasureID, label: String, aggregation: MeasureAggregation, format: DisplayFormat,
                unit: String, validRollups: Set<MeasureRollup>, decimalScale: Int? = nil, currency: MeasureCurrency? = nil) {
        self.id = id
        self.label = label
        self.aggregation = aggregation
        self.format = format
        self.unit = unit
        self.validRollups = validRollups
        self.decimalScale = decimalScale
        self.currency = currency
    }
}

public struct InputDefinition: Sendable {
    public enum Kind: String, Codable, Sendable { case scalar, members, range }

    public let id: InputID
    public let label: String
    public let valueType: ValueType
    public let isRequired: Bool
    public let kind: Kind

    public init(id: InputID, label: String, valueType: ValueType, isRequired: Bool, kind: Kind = .scalar) {
        self.id = id
        self.label = label
        self.valueType = valueType
        self.isRequired = isRequired
        self.kind = kind
    }
}

public struct DatasetDefinition: Sendable {
    public let id: DatasetID
    public let label: String
    public let grain: String
    public let fields: [FieldDefinition]
    public let measures: [MeasureDefinition]
    public let inputs: [InputDefinition]

    public init(
        id: DatasetID,
        label: String,
        grain: String,
        fields: [FieldDefinition],
        measures: [MeasureDefinition],
        inputs: [InputDefinition] = []
    ) {
        self.id = id
        self.label = label
        self.grain = grain
        self.fields = fields
        self.measures = measures
        self.inputs = inputs
    }
}

public struct PivotFilter: Equatable, Sendable {
    public enum Operator: String, Codable, CaseIterable, Sendable {
        case equals, oneOf, notEquals, lessThan, lessThanOrEqual, greaterThan, greaterThanOrEqual, between, isNull, isBlank
    }

    public enum Comparison: String, Sendable { case notEquals, lessThan, lessThanOrEqual, greaterThan, greaterThanOrEqual }

    public enum Predicate: Equatable, Sendable {
        case equals(PivotValue)
        case oneOf([PivotValue])
        case compare(Comparison, PivotValue)
        case between(lower: PivotValue, upper: PivotValue)
        case isNull
        case isBlank

        public var operation: Operator {
            switch self {
            case .equals: .equals
            case .oneOf: .oneOf
            case .compare(let comparison, _):
                switch comparison {
                case .notEquals: .notEquals
                case .lessThan: .lessThan
                case .lessThanOrEqual: .lessThanOrEqual
                case .greaterThan: .greaterThan
                case .greaterThanOrEqual: .greaterThanOrEqual
                }
            case .between: .between
            case .isNull: .isNull
            case .isBlank: .isBlank
            }
        }

        public var operands: [PivotValue] {
            switch self {
            case .equals(let value), .compare(_, let value): [value]
            case .oneOf(let values): values
            case .between(let lower, let upper): [lower, upper]
            case .isNull, .isBlank: []
            }
        }
    }

    public let fieldID: FieldID
    public let predicate: Predicate

    public init(fieldID: FieldID, predicate: Predicate) {
        self.fieldID = fieldID
        self.predicate = predicate
    }
}

public struct PivotInput: Equatable, Sendable {
    public enum Selection: Equatable, Sendable {
        case scalar(PivotValue)
        case members([MemberID])
        case range(lower: PivotValue, upper: PivotValue)

        public var predicate: PivotFilter.Predicate {
            switch self {
            case .scalar(let value): .equals(value)
            case .members(let ids): .oneOf(ids.map(PivotValue.member))
            case .range(let lower, let upper): .between(lower: lower, upper: upper)
            }
        }
    }

    public let inputID: InputID
    public let selection: Selection

    public init(inputID: InputID, value: PivotValue) {
        self.init(inputID: inputID, selection: .scalar(value))
    }

    public init(inputID: InputID, selection: Selection) {
        self.inputID = inputID
        self.selection = selection
    }
}

public struct PivotDefinition: Equatable, Sendable {
    public let datasetID: DatasetID
    public let rows: [FieldID]
    public let columns: [FieldID]
    public let measures: [MeasureID]
    public let filters: [PivotFilter]
    public let inputs: [PivotInput]

    public init(
        datasetID: DatasetID,
        rows: [FieldID],
        columns: [FieldID],
        measures: [MeasureID],
        filters: [PivotFilter] = [],
        inputs: [PivotInput] = []
    ) {
        self.datasetID = datasetID
        self.rows = rows
        self.columns = columns
        self.measures = measures
        self.filters = filters
        self.inputs = inputs
    }
}
