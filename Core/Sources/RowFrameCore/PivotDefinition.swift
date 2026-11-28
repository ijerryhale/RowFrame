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
    case text, integer, decimal, boolean, date, member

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

    public init(id: FieldID, label: String, valueType: ValueType, format: DisplayFormat? = nil,
                allowedPlacements: Set<FieldPlacement>) {
        self.id = id
        self.label = label
        self.valueType = valueType
        self.format = format ?? DisplayFormat(valueType)
        self.allowedPlacements = allowedPlacements
    }
}

public enum MeasureAggregation: Equatable, Sendable {
    case sum(FieldID)
    case rowCount
}

public enum MeasureRollup: String, CaseIterable, Sendable {
    case rowTotal, columnTotal, grandTotal
}

public struct MeasureDefinition: Sendable {
    public let id: MeasureID
    public let label: String
    public let aggregation: MeasureAggregation
    public let format: DisplayFormat
    public let unit: String
    public let validRollups: Set<MeasureRollup>

    public init(id: MeasureID, label: String, aggregation: MeasureAggregation, format: DisplayFormat,
                unit: String, validRollups: Set<MeasureRollup>) {
        self.id = id
        self.label = label
        self.aggregation = aggregation
        self.format = format
        self.unit = unit
        self.validRollups = validRollups
    }
}

public struct InputDefinition: Sendable {
    public let id: InputID
    public let label: String
    public let valueType: ValueType
    public let isRequired: Bool

    public init(id: InputID, label: String, valueType: ValueType, isRequired: Bool) {
        self.id = id
        self.label = label
        self.valueType = valueType
        self.isRequired = isRequired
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
    public enum Predicate: Equatable, Sendable {
        case equals(PivotValue)
        case oneOf([PivotValue])
    }

    public let fieldID: FieldID
    public let predicate: Predicate

    public init(fieldID: FieldID, predicate: Predicate) {
        self.fieldID = fieldID
        self.predicate = predicate
    }
}

public struct PivotInput: Equatable, Sendable {
    public let inputID: InputID
    public let value: PivotValue

    public init(inputID: InputID, value: PivotValue) {
        self.inputID = inputID
        self.value = value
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
