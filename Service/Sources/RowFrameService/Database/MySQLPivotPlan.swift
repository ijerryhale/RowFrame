//
//  MySQLPivotPlan.swift
//  RowFrame
//
//  Copyright (c) 2026 Jerry Hale.
//
//  This file is part of RowFrame and is licensed under the GNU Affero
//  General Public License, version 3 only. See LICENSE for the full text.
//
//  SPDX-License-Identifier: AGPL-3.0-only
//

import Crypto
import Foundation
import MySQLKit
import NIOCore
import RowFrameCore

enum MySQLReadFailure: Error {
    case invalidPlan
    case invalidFilter(FieldID)
    case deniedFilter(FieldID)
    case invalidInput(InputID)
    case deniedInput(InputID)
    case currencyPolicyRequired
    case currencyScopeRequired
    case joinFanOut
    case sourceChanged
    case timedOut
}

enum MySQLPivotSQL {
    static let statementTimeMilliseconds = 2_000
    static let maxGroups = 500
    static let maxAxisPaths = 100
    static let maxLogicalCells = 10_000

    struct Dimension: Sendable {
        let field: String
        let binding: MySQLFieldBinding
        let index: Int

        init?(field: FieldID, binding: MySQLFieldBinding?, index: Int) {
            guard let binding else { return nil }
            self.field = field.rawValue
            self.binding = binding
            self.index = index
        }

        var idColumn: String { MySQLPivotSQL.comparisonColumn(binding) }
        var labelColumn: String {
            switch binding {
            case .unsignedMember(_, let label): return MySQLCatalogView.quote(label)
            case .text: return idColumn
            case .dateBucket(let bucket): return bucket.labelSQL
            case .joinedDimension(let column, let missing): return MySQLJoinedSource.label(column: column, missing: missing)
            default: return "CAST(\(idColumn) AS CHAR CHARACTER SET utf8mb4)"
            }
        }

        var idAlias: String { "dimension_\(index)_id" }
        var labelAlias: String { "dimension_\(index)_label" }
        var selection: String { "\(idColumn) AS \(idAlias), \(labelColumn) AS \(labelAlias)" }
        var groupedSelection: String { "\(idColumn) AS \(idAlias), MIN(\(labelColumn)) AS \(labelAlias)" }
        var rolledUp: String { "NULL AS \(idAlias), NULL AS \(labelAlias)" }

        func member(in row: MySQLRow) throws -> PivotResult.Member {
            guard let raw = row.column(idAlias) else { throw MySQLReadFailure.invalidPlan }
            guard raw.buffer != nil else { return .init(fieldId: field, memberId: nil, label: "NULL") }
            guard let label = row.column(labelAlias)?.string else { throw MySQLReadFailure.invalidPlan }
            let id: String
            switch binding {
            case .unsignedMember: id = try row.exactUnsigned(idAlias)
            case .text: id = "text." + DiscoveredDatasetID.encode(label)
            case .dateBucket:
                guard let key = raw.string else { throw MySQLReadFailure.invalidPlan }
                return .init(fieldId: field, memberId: key.isEmpty ? nil : key, label: label)
            case .joinedDimension:
                guard let key = raw.string else { throw MySQLReadFailure.invalidPlan }
                return .init(fieldId: field, memberId: key == MySQLJoinedSource.nullMember ? nil : key, label: label)
            default: id = label
            }
            return .init(fieldId: field, memberId: id, label: label)
        }

        func filterValue(_ id: String) -> PivotValue? {
            switch binding {
            case .unsignedMember, .dateBucket, .joinedDimension: return .member(MemberID(id))
            case .integer: return .integer(id)
            case .decimal: return .decimal(id)
            case .date: return .date(id)
            case .text:
                guard id.hasPrefix("text."), let decoded = DiscoveredDatasetID.decode(String(id.dropFirst(5))) else { return nil }
                return .text(decoded)
            }
        }

        func cursorParameter(_ id: String) -> (String, MySQLData)? {
            guard let value = filterValue(id) else { return nil }
            return MySQLPivotSQL.parameter(value, binding: binding)
        }
    }

    struct Predicates {
        var conditions: [String] = []
        var binds: [MySQLData] = []
        var columns: Set<String> = []

        mutating func append(_ condition: String, _ values: [MySQLData], columns: [String] = []) {
            conditions.append(condition)
            binds += values
            self.columns.formUnion(columns)
        }

        var whereClause: String {
            conditions.isEmpty ? "" : "WHERE " + conditions.joined(separator: " AND ")
        }
    }

    static var select: String { "SELECT /*+ MAX_EXECUTION_TIME(\(statementTimeMilliseconds)) */" }

    static func predicates(for dataset: AuthorizedDataset, inputs: [PivotInput] = []) throws -> Predicates {
        var predicates = try rowPredicates(for: dataset)
        try addInputs(inputs, dataset: dataset, to: &predicates)
        return predicates
    }

    private static func rowPredicates(for dataset: AuthorizedDataset) throws -> Predicates {
        switch dataset.permissions.rows {
        case .all: return Predicates()
        case .customers(let ids):
            guard let idColumn = dataset.published.customerColumn else {
                throw MySQLReadFailure.invalidPlan
            }
            guard !ids.isEmpty else { return Predicates(conditions: ["FALSE"]) }
            let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ", ")
            return Predicates(conditions: ["\(MySQLCatalogView.quote(idColumn)) IN (\(placeholders))"],
                              binds: ids.map(unsignedParameter), columns: [idColumn])
        }
    }

    private static func addInputs(
        _ inputs: [PivotInput], dataset: AuthorizedDataset, to predicates: inout Predicates
    ) throws {
        for input in inputs {
            guard let mapping = dataset.published.inputs[input.inputID],
                  let binding = dataset.published.fields[mapping.field] else { throw MySQLReadFailure.invalidPlan }
            let condition = input.selection.predicate
            if case .member(let field, let approvedIDs) = mapping {
                for value in condition.operands {
                    guard let id = unsignedMember(value) else { throw MySQLReadFailure.invalidInput(input.inputID) }
                    if excludesMember(id, field: field, dataset: dataset) { throw MySQLReadFailure.deniedInput(input.inputID) }
                    guard approvedIDs.contains(id) else { throw MySQLReadFailure.invalidInput(input.inputID) }
                }
            }
            try append(condition, binding: binding, failure: .invalidInput(input.inputID), to: &predicates)
        }
    }

    static func addFilters(_ filters: [PivotFilter], dataset: AuthorizedDataset, to predicates: inout Predicates) throws {
        for filter in filters {
            guard let binding = dataset.published.fields[filter.fieldID] else { throw MySQLReadFailure.invalidPlan }
            let customerIDs = filter.predicate.operands.compactMap { value -> UInt64? in
                if case .integer(let id) = value, filter.predicate.operation == .equals || filter.predicate.operation == .oneOf {
                    return UInt64(id)
                }
                return unsignedMember(value)
            }
            if customerIDs.contains(where: {
                excludesMember($0, field: filter.fieldID, dataset: dataset)
            }) { throw MySQLReadFailure.deniedFilter(filter.fieldID) }
            try append(filter.predicate, binding: binding, failure: .invalidFilter(filter.fieldID), to: &predicates)
        }
    }

    private static func excludesMember(_ id: UInt64, field: FieldID, dataset: AuthorizedDataset) -> Bool {
        guard case .customers(let policyField) = dataset.published.rowPolicy, field == policyField,
              case .customers(let allowed) = dataset.permissions.rows else { return false }
        return !allowed.contains(id)
    }

    private static func append(
        _ predicate: PivotFilter.Predicate, binding: MySQLFieldBinding, failure: MySQLReadFailure,
        to predicates: inout Predicates
    ) throws {
        let column = comparisonColumn(binding)
        let parameters = try predicate.operands.map { value in
            guard let parameter = parameter(value, binding: binding) else { throw failure }
            return parameter
        }
        let condition: String
        switch predicate {
        case .equals:
            condition = "\(column) = \(parameters[0].0)"
        case .oneOf:
            condition = "\(column) IN (\(parameters.map(\.0).joined(separator: ", ")))"
        case .between:
            condition = "\(column) BETWEEN \(parameters[0].0) AND \(parameters[1].0)"
        case .compare(let comparison, _):
            let symbol: String
            switch comparison {
            case .notEquals: symbol = "<>"
            case .lessThan: symbol = "<"
            case .lessThanOrEqual: symbol = "<="
            case .greaterThan: symbol = ">"
            case .greaterThanOrEqual: symbol = ">="
            }
            let test = "\(column) \(symbol) \(parameters[0].0)"
            condition = comparison == .notEquals ? "(\(test) AND NOT (\(nullTest(binding))))" : test
        case .isNull:
            condition = nullTest(binding)
        case .isBlank:
            switch binding {
            case .text: condition = "OCTET_LENGTH(\(column)) = 0"
            case .joinedDimension(let value, let missing):
                condition = "(NOT \(MySQLCatalogView.quote(missing)) AND OCTET_LENGTH(\(MySQLCatalogView.quote(value))) = 0)"
            default: throw failure
            }
        }
        predicates.append(condition, parameters.map(\.1), columns: binding.columns)
    }

    private static func nullTest(_ binding: MySQLFieldBinding) -> String {
        switch binding {
        case .dateBucket: return "\(comparisonColumn(binding)) = ''"
        case .joinedDimension(let value, let missing):
            return "(NOT \(MySQLCatalogView.quote(missing)) AND \(MySQLCatalogView.quote(value)) IS NULL)"
        default: return "\(comparisonColumn(binding)) IS NULL"
        }
    }

    static func unsignedMember(_ value: PivotValue) -> UInt64? {
        guard case .member(let member) = value, let id = UInt64(member.rawValue),
              String(id) == member.rawValue else { return nil }
        return id
    }
    static func comparisonColumn(_ binding: MySQLFieldBinding) -> String {
        let column = MySQLCatalogView.quote(binding.valueColumn)
        if case .text = binding { return binaryText(column) }
        if case .dateBucket(let bucket) = binding { return bucket.keySQL }
        if case .joinedDimension(let column, let missing) = binding {
            return binaryText(MySQLJoinedSource.key(column: column, missing: missing))
        }
        return column
    }

    private static func binaryText(_ expression: String) -> String {
        "CAST(CONVERT(\(expression) USING utf8mb4) AS BINARY)"
    }

    static func parameter(_ value: PivotValue, binding: MySQLFieldBinding) -> (String, MySQLData)? {
        switch (binding, value) {
        case (.unsignedMember, .member):
            guard let id = unsignedMember(value) else { return nil }
            return ("?", unsignedParameter(id))
        case (.integer(_, true), .integer(let number)):
            guard let id = UInt64(number) else { return nil }
            return ("?", unsignedParameter(id))
        case (.integer(_, false), .integer(let number)):
            guard let id = Int64(number) else { return nil }
            return ("?", .init(int: Int(id)))
        case (.decimal(_, let precision, let scale), .decimal(let decimal)):
            let unsigned = decimal.first == "-" ? decimal.dropFirst() : decimal[...]
            let parts = unsigned.split(separator: ".")
            guard let whole = parts.first, whole.drop(while: { $0 == "0" }).count <= precision - scale,
                  parts.count < 2 || parts[1].dropFirst(scale).allSatisfy({ $0 == "0" }) else { return nil }
            return ("CAST(? AS DECIMAL(\(precision),\(scale)))", .init(string: decimal))
        case (.text, .text(let text)):
            guard text.utf8.count <= 512 else { return nil }
            return (binaryText("?"), .init(string: text))
        case (.date, .date(let date)):
            return ("CAST(? AS DATE)", .init(string: date))
        case (.dateBucket(let bucket), .member(let member)):
            guard let key = bucket.sqlKey(for: member.rawValue) else { return nil }
            return ("?", .init(string: key))
        case (.joinedDimension, .member(let member)):
            let key = member.rawValue
            guard key == MySQLJoinedSource.unmatched || key == MySQLJoinedSource.nullMember ||
                    (key.hasPrefix(MySQLJoinedSource.valuePrefix) && key.utf8.count <= 518) else { return nil }
            return (binaryText("?"), .init(string: key))
        default:
            return nil
        }
    }

    private static func unsignedParameter(_ value: UInt64) -> MySQLData {
        // Send the value in MySQL's binary unsigned integer format to preserve all 64 bits.
        var buffer = ByteBuffer()
        buffer.writeInteger(value, endianness: .little)
        return MySQLData(type: .longlong, format: .binary, buffer: buffer, isUnsigned: true)
    }
}

struct MySQLPivotPlan: Sendable {
    private struct Path {
        let key: String
        let members: [PivotResult.Member]

        var level: Int { members.count }

        static let root = Self(key: DiscoveredDatasetID.encode("[]"), members: [])

        init(members: [PivotResult.Member], encoder: JSONEncoder) throws {
            let identifiers = members.map { [$0.fieldId, $0.memberId] }
            let encoded = try encoder.encode(identifiers)
            self.init(key: DiscoveredDatasetID.encode(String(decoding: encoded, as: UTF8.self)), members: members)
        }

        private init(key: String, members: [PivotResult.Member]) {
            self.key = key
            self.members = members
        }
    }

    private struct AxisPaths {
        let all: [Path]
        let detail: [Path]
        let indices: [String: Int]

        init(all: [Path], detail: [Path]) {
            self.all = Self.unique([.root] + all)
            self.detail = Self.unique(detail)
            indices = Dictionary(uniqueKeysWithValues: self.detail.enumerated().map { ($0.element.key, $0.offset) })
        }

        var hierarchy: [PivotResult.Hierarchy.Path] {
            all.map { .init(key: $0.key, level: $0.level, members: $0.members, detailIndex: indices[$0.key]) }
        }

        func widestField(in dimensions: [MySQLPivotSQL.Dimension]) -> String? {
            let counts = Dictionary(grouping: all, by: \.level).mapValues(\.count)
            func growth(at index: Int) -> Int { (counts[index + 1] ?? 0) - (counts[index] ?? 0) }
            return dimensions.indices.max { growth(at: $0) < growth(at: $1) }.map { dimensions[$0].field }
        }

        private static func unique(_ paths: [Path]) -> [Path] {
            let byKey = Dictionary(paths.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
            return byKey.values.sorted { left, right in
                if axisLess(left.members, right.members) { return true }
                if axisLess(right.members, left.members) { return false }
                return left.key < right.key
            }
        }
    }

    private struct GroupKey: Hashable {
        let row: String
        let column: String
    }

    private struct Group {
        let row: Path
        let column: Path
        let values: [PivotResult.Value?]

        var key: GroupKey { .init(row: row.key, column: column.key) }
    }

    private struct CurrencyScope {
        let fields: [FieldID]
        let cte: String
        let projection: [String]
        let whereClause: String

        init(fields: [FieldID], bindings: [FieldID: MySQLFieldBinding]) throws {
            self.fields = fields
            if fields.isEmpty {
                cte = ""
                projection = []
                whereClause = ""
                return
            }
            let codes = try fields.enumerated().map { index, id in
                guard let binding = bindings[id], case .text = binding else { throw MySQLReadFailure.invalidPlan }
                let column = MySQLPivotSQL.comparisonColumn(binding)
                let code = "MIN(\(column))"
                return """
                    IF(COUNT(*) = COUNT(\(column)) AND COUNT(DISTINCT \(column)) = 1
                       AND REGEXP_LIKE(CONVERT(\(code) USING utf8mb4), '^[A-Z]{3}$', 'c'), \(code), NULL) AS currency_\(index)
                    """
            }
            cte = ", currency_scope AS (SELECT COUNT(*) > 0 AS scope_has_rows, \(codes.joined(separator: ", ")) FROM scoped_rows)"
            let aliases = fields.indices.map { "currency_\($0)" }
            projection = (["scope_has_rows"] + aliases).map { "(SELECT \($0) FROM currency_scope) AS \($0)" }
            let valid = aliases.map { "\($0) IS NOT NULL" }.joined(separator: " AND ")
            // Gate every aggregate on the currency of the same filtered source snapshot.
            whereClause = " WHERE (SELECT scope_has_rows = 0 OR (\(valid)) FROM currency_scope)"
        }

        func codes(from row: MySQLRow?) throws -> [FieldID: String] {
            guard !fields.isEmpty else { return [:] }
            guard let row, let hasRows = row.column("scope_has_rows")?.int else { throw MySQLReadFailure.invalidPlan }
            guard hasRows != 0 else { return [:] }
            var codes: [FieldID: String] = [:]
            for (index, field) in fields.enumerated() {
                guard let code = row.column("currency_\(index)")?.string, MeasureCurrency.isCode(code) else {
                    throw MySQLReadFailure.currencyScopeRequired
                }
                codes[field] = code
            }
            return codes
        }
    }

    struct Grouping: Sendable {
        let scope: String
        let branches: [String]
        let binds: [MySQLData]

        var union: String {
            let selects = branches.enumerated().map { index, branch in
                (index == 0 ? MySQLPivotSQL.select : "SELECT") + branch
            }
            return scope + selects.joined(separator: "\nUNION ALL\n") + "\nLIMIT \(MySQLPivotSQL.maxGroups + 1)"
        }
    }

    enum Execution: Sendable {
        case grouped(Grouping)
        case overBudget(PivotBudgetFailure)
    }

    let execution: Execution
    let permissions: PivotPermissions
    let fixtureReadColumns: [String]?
    private let rows: [MySQLPivotSQL.Dimension]
    private let columns: [MySQLPivotSQL.Dimension]
    private let metrics: [PivotResult.Measure]
    private let measureDefinitions: [MeasureDefinition]
    private let measureColumns: [Int]
    private let aggregateDefinitions: [MeasureDefinition]
    private let aggregateTypes: [PivotResult.Measure.Kind]
    private let currencyScope: CurrencyScope
    private let joined: MySQLJoinedSource

    init(_ definition: PivotDefinition, dataset: AuthorizedDataset) throws {
        let catalog = dataset.catalog
        try definition.validate(against: catalog)
        permissions = dataset.permissions
        let fields = dataset.published.fields
        let rowCount = definition.rows.count
        let columnCount = definition.columns.count
        let grouped = try (definition.rows + definition.columns).enumerated().map { index, field in
            guard let dimension = MySQLPivotSQL.Dimension(field: field, binding: fields[field], index: index) else {
                throw MySQLReadFailure.invalidPlan
            }
            return dimension
        }
        rows = Array(grouped.prefix(rowCount))
        columns = Array(grouped.dropFirst(rowCount))

        let measures = try definition.measures.map { id in
            guard let measure = catalog.measures.first(where: { $0.id == id }),
                  let scope = dataset.published.measureScope(for: measure), scope.sourceGrain == catalog.grain,
                  Set(dataset.published.joinPaths.map(\.id)).isSubset(of: scope.allowedJoinPathIds) else {
                throw MySQLReadFailure.invalidPlan
            }
            return measure
        }
        measureDefinitions = measures
        var aggregateList: [MeasureDefinition] = []
        var aggregateColumns: [MeasureID: Int] = [:]
        measureColumns = try measures.map { measure in
            let aggregate: MeasureDefinition
            if case .percentOfTotal(let percent) = measure.aggregation {
                guard let base = catalog.additiveBase(for: percent) else { throw MySQLReadFailure.invalidPlan }
                aggregate = base
            } else {
                aggregate = measure
            }
            if let column = aggregateColumns[aggregate.id] { return column }
            let column = aggregateList.count
            aggregateList.append(aggregate)
            aggregateColumns[aggregate.id] = column
            return column
        }
        aggregateDefinitions = aggregateList
        func valueType(_ measure: MeasureDefinition) -> PivotResult.Measure.Kind {
            let operand = measure.aggregation.fieldID.flatMap { fields[$0]?.valueType }
            return measure.aggregation.resultType(operand: operand) == .integer ? .integer : .decimal
        }
        aggregateTypes = aggregateList.map(valueType)
        var seenCurrencies: Set<FieldID> = []
        let currencyFields = try measures.compactMap { measure -> FieldID? in
            switch measure.currency {
            case .scoped(let id): return seenCurrencies.insert(id).inserted ? id : nil
            case .unresolved: throw MySQLReadFailure.currencyPolicyRequired
            default: return nil
            }
        }
        let currency = try CurrencyScope(fields: currencyFields, bindings: fields)
        currencyScope = currency
        var readColumns = Set(grouped.flatMap { $0.binding.columns })
        for field in currencyFields {
            guard let binding = fields[field] else { throw MySQLReadFailure.invalidPlan }
            readColumns.insert(binding.valueColumn)
        }
        // Leave room for MySQL's internal decimal digits, sign, and point across UNION branches.
        let decimalTextType = "CHAR(90) CHARACTER SET ascii"
        var needsSortedGrouping = false
        let expressions: [[String]] = try aggregateList.map { measure in
            let kind = measure.aggregation.kind
            let operands = try measure.aggregation.fieldIDs.map { field in
                guard let binding = fields[field] else { throw MySQLReadFailure.invalidPlan }
                readColumns.insert(binding.valueColumn)
                // A temporary DECIMAL accumulator has 65 digits. A row count can add up to 20.
                if case .decimal(_, let precision, _) = binding, precision > 65 - 20,
                   kind == .sum || kind == .average || kind == .weightedRatio {
                    needsSortedGrouping = true
                }
                return MySQLPivotSQL.comparisonColumn(binding)
            }
            let operand = operands.first ?? ""
            switch kind {
            case .sum: return ["CAST(SUM(\(operand)) AS \(decimalTextType))"]
            case .average: return ["CAST(AVG(\(operand)) AS \(decimalTextType))"]
            case .min: return ["MIN(\(operand))"]
            case .max: return ["MAX(\(operand))"]
            case .distinctCount: return ["COUNT(DISTINCT \(operand))"]
            case .rowCount: return ["COUNT(*)"]
            case .weightedRatio:
                guard case .weightedRatio(let ratio) = measure.aggregation, operands.count == 2 else {
                    throw MySQLReadFailure.invalidPlan
                }
                switch ratio.eligibleRows {
                case .pairedNonNull:
                    let eligible = operands.map { "\($0) IS NOT NULL" }.joined(separator: " AND ")
                    return operands.map { "CAST(SUM(CASE WHEN \(eligible) THEN \($0) END) AS \(decimalTextType))" }
                }
            case .percentOfTotal:
                throw MySQLReadFailure.invalidPlan
            }
        }
        metrics = measures.map { measure in
            let code: String?
            if measure.format == .currency, case .fixed(let fixed) = measure.currency { code = fixed } else { code = nil }
            return .init(id: measure.id.rawValue, label: measure.label, valueType: valueType(measure), format: measure.format.rawValue,
                         unit: measure.unit, decimalScale: measure.decimalScale, currencyCode: code)
        }

        var predicates = try MySQLPivotSQL.predicates(for: dataset, inputs: definition.inputs)
        try MySQLPivotSQL.addFilters(definition.filters, dataset: dataset, to: &predicates)
        let sourceColumns = readColumns.union(predicates.columns)
        fixtureReadColumns = dataset.isDiscovered ? nil : sourceColumns.sorted()
        let source = MySQLJoinedSource(dataset: dataset, columns: sourceColumns)
        joined = source
        // Check structural limits after validating permissions, inputs, and filters. A saved
        // definition is still readable and editable when its query is over budget.
        let rowLevels = rowCount + 1
        let columnLevels = columnCount + 1
        let groupingLevels = rowLevels * columnLevels
        let planBudgets: [PivotBudgetFailure] = [
            .init(resource: .rowPaths, phase: .plan, limit: MySQLPivotSQL.maxAxisPaths, minimum: rowLevels),
            .init(resource: .columnPaths, phase: .plan, limit: MySQLPivotSQL.maxAxisPaths, minimum: columnLevels),
            .init(resource: .groups, phase: .plan, limit: MySQLPivotSQL.maxGroups, minimum: groupingLevels),
            .init(resource: .logicalCells, phase: .plan, limit: MySQLPivotSQL.maxLogicalCells, minimum: measures.count),
        ]
        if let failure = planBudgets.first(where: { $0.minimum > $0.limit }) {
            execution = .overBudget(failure)
            return
        }
        let joinProjection = source.hasJoins ? [source.validationColumn] : []

        let levels = (0...rowCount).reversed().flatMap { rowLevel in
            (0...columnCount).reversed().map { columnLevel in (rowLevel, columnLevel) }
        }
        let branches = levels.map { level in
            let (rowLevel, columnLevel) = level
            let required = MeasureRollup.required(rowLevel: rowLevel, columnLevel: columnLevel,
                                                  rowDepth: rowCount, columnDepth: columnCount)
            let allowed = aggregateList.map { $0.validRollups.isSuperset(of: required) }
            let included = Array(grouped.prefix(rowLevel)) + grouped.dropFirst(rowCount).prefix(columnLevel)
            let groupColumns = included.map(\.idColumn)
            let dimensions = grouped.map { dimension in
                included.contains(where: { $0.index == dimension.index }) ? dimension.groupedSelection : dimension.rolledUp
            }
            let values = expressions.enumerated().flatMap { position, measuresSQL in
                return measuresSQL.enumerated().map { component, expression in
                    "\(allowed[position] ? expression : "NULL") AS metric_\(position)_\(component)"
                }
            }
            let projection = ["\(rowLevel) AS row_level", "\(columnLevel) AS column_level"] + dimensions + values + currency.projection + joinProjection
            let groupModifier = needsSortedGrouping && !groupColumns.isEmpty ? " SQL_BIG_RESULT" : ""
            let grouping: String
            if !groupColumns.isEmpty {
                grouping = " GROUP BY " + groupColumns.joined(separator: ", ")
            } else {
                // An unsupported grand total still returns a single aggregate group.
                grouping = allowed.contains(true) ? "" : " HAVING COUNT(*) >= 0"
            }
            return "\(groupModifier) \(projection.joined(separator: ", ")) FROM scoped_rows\(currency.whereClause)\(grouping)"
        }
        let selectedColumns = readColumns.isEmpty ? "1 AS scope_marker"
            : readColumns.sorted().map(MySQLCatalogView.quote).joined(separator: ", ")
        let scope = "scoped_rows AS (SELECT \(selectedColumns) FROM \(source.from) \(predicates.whereClause))"
        execution = .grouped(.init(scope: source.with([scope + currency.cte]), branches: branches, binds: predicates.binds))
    }

    func result(from groups: [MySQLRow]) throws -> (result: PivotResult, counts: PivotDiagnostics.Counts) {
        try joined.validate(groups.first)
        let codes = try currencyScope.codes(from: groups.first)
        guard groups.count <= MySQLPivotSQL.maxGroups else {
            throw PivotBudgetFailure(resource: .groups, phase: .result, limit: MySQLPivotSQL.maxGroups, minimum: groups.count)
        }
        let resultMetrics = metrics.enumerated().map { index, metric in
            var metric = metric
            if metric.format == DisplayFormat.currency.rawValue,
               case .scoped(let field) = measureDefinitions[index].currency, let code = codes[field] {
                metric.currencyCode = code
                metric.unit = code
            }
            return metric
        }
        var details: [Group] = []
        var rollups: [Group] = []
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        for row in groups {
            guard let rowLevel = row.column("row_level")?.int, (0...rows.count).contains(rowLevel),
                  let columnLevel = row.column("column_level")?.int, (0...columns.count).contains(columnLevel) else {
                throw MySQLReadFailure.invalidPlan
            }
            let rowPath: Path = rowLevel == 0 ? .root : try Path(members: rows.prefix(rowLevel).map { try $0.member(in: row) }, encoder: encoder)
            let columnPath: Path = columnLevel == 0 ? .root : try Path(members: columns.prefix(columnLevel).map { try $0.member(in: row) }, encoder: encoder)
            let values: [PivotResult.Value?] = try aggregateDefinitions.enumerated().map { index, measure in
                let name = "metric_\(index)_0"
                guard let field = row.column(name) else { throw MySQLReadFailure.invalidPlan }
                guard field.buffer != nil else { return nil }
                if case .weightedRatio(let ratio) = measure.aggregation {
                    guard let numerator = field.string, let denominator = row.column("metric_\(index)_1")?.string,
                          let scale = measure.decimalScale else { throw MySQLReadFailure.invalidPlan }
                    return try ExactRatio.divide(numerator, by: denominator, scale: scale,
                                                 rounding: ratio.rounding, zeroDenominator: ratio.zeroDenominator)
                        .map { .init(type: .decimal, value: $0) }
                }
                switch (aggregateTypes[index], measure.aggregation.kind) {
                case (.integer, _):
                    return try .init(type: .integer, value: row.exactInteger(name))
                case (.decimal, .sum):
                    guard let text = field.string else { throw MySQLReadFailure.invalidPlan }
                    return .init(type: .decimal, value: text)
                case (.decimal, .average):
                    guard let text = field.string else { throw MySQLReadFailure.invalidPlan }
                    let point = text.firstIndex(of: ".")
                    let scale = point.map { text.distance(from: text.index(after: $0), to: text.endIndex) } ?? 0
                    let padding = max(0, (measure.decimalScale ?? 4) - scale)
                    let separator = point == nil && padding > 0 ? "." : ""
                    return .init(type: .decimal, value: text + separator + String(repeating: "0", count: padding))
                case (.decimal, _):
                    return try .init(type: .decimal, value: row.exactDecimal(name))
                }
            }
            let group = Group(row: rowPath, column: columnPath, values: values)
            if rowLevel == rows.count && columnLevel == columns.count { details.append(group) }
            else { rollups.append(group) }
        }
        let rowPaths = AxisPaths(all: details.map(\.row) + rollups.map(\.row), detail: details.map(\.row))
        let columnPaths = AxisPaths(all: details.map(\.column) + rollups.map(\.column), detail: details.map(\.column))
        for (resource, paths, dimensions) in [(PivotBudgetFailure.Resource.rowPaths, rowPaths, rows), (.columnPaths, columnPaths, columns)] {
            if paths.all.count > MySQLPivotSQL.maxAxisPaths {
                throw PivotBudgetFailure(resource: resource, phase: .result, limit: MySQLPivotSQL.maxAxisPaths,
                                         minimum: paths.all.count, fieldId: paths.widestField(in: dimensions))
            }
        }
        let cellCount = rowPaths.all.count * columnPaths.all.count * metrics.count
        guard cellCount <= MySQLPivotSQL.maxLogicalCells else {
            throw PivotBudgetFailure(resource: .logicalCells, phase: .result, limit: MySQLPivotSQL.maxLogicalCells, minimum: cellCount)
        }
        let hasPercentOfTotal = measureDefinitions.contains { $0.aggregation.kind == .percentOfTotal }
        var aggregatesByGroup: [GroupKey: [PivotResult.Value?]] = [:]
        if hasPercentOfTotal {
            for group in details + rollups {
                guard aggregatesByGroup.updateValue(group.values, forKey: group.key) == nil else {
                    throw MySQLReadFailure.invalidPlan
                }
            }
        }
        func displayedValues(_ group: Group) throws -> [PivotResult.Value?] {
            guard hasPercentOfTotal else { return group.values }
            return try measureDefinitions.enumerated().map { index, measure in
                let column = measureColumns[index]
                let numerator = group.values[column]
                guard case .percentOfTotal(let percent) = measure.aggregation else { return numerator }
                let denominatorKey: GroupKey
                switch percent.denominator {
                case .grandTotal: denominatorKey = .init(row: Path.root.key, column: Path.root.key)
                case .rowTotal: denominatorKey = .init(row: group.row.key, column: Path.root.key)
                case .columnTotal: denominatorKey = .init(row: Path.root.key, column: group.column.key)
                }
                guard let numerator, let denominator = aggregatesByGroup[denominatorKey]?[column] else { return nil }
                guard let scale = measure.decimalScale else { throw MySQLReadFailure.invalidPlan }
                return try ExactRatio.divide(numerator.value, by: denominator.value, scale: scale)
                    .map { .init(type: .decimal, value: $0) }
            }
        }
        let positioned = try details.map { cell in
            guard let row = rowPaths.indices[cell.row.key], let column = columnPaths.indices[cell.column.key] else {
                throw MySQLReadFailure.invalidPlan
            }
            return PivotResult.Cell(row: row, column: column, values: try displayedValues(cell))
        }.sorted { ($0.row, $0.column) < ($1.row, $1.column) }
        var totals: [PivotResult.Total] = []
        var subtotals: [PivotResult.Hierarchy.Subtotal] = []
        for group in rollups {
            let values = try displayedValues(group)
            let rowLevel = group.row.level
            let columnLevel = group.column.level
            if (rowLevel == 0 || rowLevel == rows.count) && (columnLevel == 0 || columnLevel == columns.count) {
                let row: Int? = rowLevel == 0 ? nil : rowPaths.indices[group.row.key]
                let column: Int? = columnLevel == 0 ? nil : columnPaths.indices[group.column.key]
                guard rowLevel == 0 || row != nil, columnLevel == 0 || column != nil else { throw MySQLReadFailure.invalidPlan }
                totals.append(.init(rowLevel: rowLevel, columnLevel: columnLevel, row: row, column: column, values: values))
            } else {
                subtotals.append(.init(rowKey: group.row.key, columnKey: group.column.key,
                                       rowLevel: rowLevel, columnLevel: columnLevel, values: values))
            }
        }
        func order(_ total: PivotResult.Total) -> (Int, Int, Int, Int) {
            (-total.rowLevel, -total.columnLevel, total.row ?? -1, total.column ?? -1)
        }
        let hierarchy: PivotResult.Hierarchy? = rows.count > 1 || columns.count > 1
            ? .init(rowPaths: rowPaths.hierarchy, columnPaths: columnPaths.hierarchy, subtotals: subtotals.sorted {
                (-$0.rowLevel, -$0.columnLevel, $0.rowKey, $0.columnKey) < (-$1.rowLevel, -$1.columnLevel, $1.rowKey, $1.columnKey)
            }, measureRollups: measureDefinitions.map { measure in MeasureRollup.allCases.filter(measure.validRollups.contains) })
            : nil
        let result = PivotResult(
            rows: rowPaths.detail.map { .init(members: $0.members) },
            columns: columnPaths.detail.map { .init(members: $0.members) },
            measures: resultMetrics,
            cells: positioned,
            totals: totals.sorted { order($0) < order($1) },
            hierarchy: hierarchy
        )
        let counts = PivotDiagnostics.Counts(groups: groups.count, rowPaths: rowPaths.all.count,
                                           columnPaths: columnPaths.all.count, logicalCells: cellCount)
        return (result, counts)
    }

    private static func axisLess(_ lhs: [PivotResult.Member], _ rhs: [PivotResult.Member]) -> Bool {
        lhs.lexicographicallyPrecedes(rhs) {
            guard let a = $0.memberId else { return $1.memberId != nil }
            guard let b = $1.memberId else { return false }
            return a.count == b.count ? a < b : a.count < b.count
        }
    }
}

struct MySQLMemberSearch: Sendable {
    private struct Cursor: Codable {
        let after: String
    }

    private struct CursorContext: Encodable, Sendable {
        let owner: String
        let permissions: PivotPermissions
        let field: String
        let query: String
        let inputs: [PivotRequest.Input]?
    }

    private static let cursorKey = SymmetricKey(size: .bits256)

    let sql: String
    let binds: [MySQLData]
    let permissions: PivotPermissions
    private let cursorContext: Data
    private let dimension: MySQLPivotSQL.Dimension
    private let limit: Int
    private let returnsFilterValues: Bool
    private let joined: MySQLJoinedSource

    init(
        field: FieldID, query: String, cursor: String?, limit: Int, owner: String, dataset: AuthorizedDataset,
        scope: MySQLPivotSQL.Predicates, inputs: [PivotRequest.Input]?
    ) throws {
        guard let dimension = MySQLPivotSQL.Dimension(field: field, binding: dataset.published.fields[field], index: 0),
              (1...100).contains(limit),
              query.unicodeScalars.count <= (inputs == nil ? 256 : 768) else { throw MySQLReadFailure.invalidPlan }
        self.dimension = dimension
        self.limit = limit
        returnsFilterValues = inputs != nil
        permissions = dataset.permissions
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        cursorContext = try encoder.encode(CursorContext(owner: owner, permissions: permissions, field: field.rawValue, query: query,
                                                         inputs: inputs?.sorted { $0.inputId < $1.inputId }))
        let id = dimension.idColumn
        let label = dimension.labelColumn
        var predicates = scope
        predicates.conditions.append("\(id) IS NOT NULL")
        if !query.isEmpty {
            var matches = ["LOCATE(?, CONVERT(\(label) USING utf8mb4)) > 0", "LOCATE(?, CAST(\(id) AS CHAR)) > 0"]
            var parameters: [MySQLData] = [.init(string: query), .init(string: query)]
            if case .text = dimension.binding, let (placeholder, bound) = dimension.cursorParameter(query) {
                matches.append("\(id) = \(placeholder)")
                parameters.append(bound)
            } else if case .dateBucket = dimension.binding, query == MySQLDateBucket.nullMemberID {
                matches.append("\(id) = ''")
            }
            predicates.append("(" + matches.joined(separator: " OR ") + ")", parameters)
        }
        if let cursor {
            let signatureSize = SHA256.byteCount
            guard cursor.utf8.count <= 4_096, let bytes = Data(base64Encoded: cursor), bytes.count > signatureSize,
                  HMAC<SHA256>.isValidAuthenticationCode(bytes.suffix(signatureSize),
                      authenticating: cursorContext + bytes.dropLast(signatureSize), using: Self.cursorKey),
                  let parsed = try? JSONDecoder().decode(Cursor.self, from: bytes.dropLast(signatureSize)),
                  let (placeholder, bound) = dimension.cursorParameter(parsed.after) else { throw MySQLReadFailure.invalidPlan }
            predicates.append("\(id) > \(placeholder)", [bound])
        }
        let source = MySQLJoinedSource(dataset: dataset, columns: scope.columns.union(dimension.binding.columns))
        joined = source
        let check = source.hasJoins ? ", " + source.validationColumn : ""
        let unsafe = source.hasJoins ? "\nUNION ALL SELECT \(dimension.rolledUp)\(check) WHERE NOT \(source.valid)" : ""
        sql = source.with() + """
            \(MySQLPivotSQL.select) DISTINCT \(dimension.selection)\(check)
            FROM \(source.from)
            \(predicates.whereClause)\(unsafe)
            ORDER BY \(dimension.idAlias)
            LIMIT \(limit + 1)
            """
        binds = predicates.binds
    }

    func page(from rows: [MySQLRow]) throws -> MemberPage {
        try joined.validate(rows.first)
        let members = try rows.prefix(limit).map { row in
            let member = try dimension.member(in: row)
            let id: String
            if let key = member.memberId { id = key }
            else if case .dateBucket = dimension.binding { id = MySQLDateBucket.nullMemberID }
            else if case .joinedDimension = dimension.binding { id = MySQLJoinedSource.nullMember }
            else { throw MySQLReadFailure.invalidPlan }
            let value = returnsFilterValues ? dimension.filterValue(id).map(PivotRequest.Value.init) : nil
            return MemberPage.Member(id: id, label: member.label, value: value)
        }
        var nextCursor: String?
        if rows.count > limit, let after = members.last?.id {
            let payload = try JSONEncoder().encode(Cursor(after: after))
            let signature = HMAC<SHA256>.authenticationCode(for: cursorContext + payload, using: Self.cursorKey)
            nextCursor = (payload + Data(signature)).base64EncodedString()
        }
        return MemberPage(members: members, nextCursor: nextCursor)
    }
}
