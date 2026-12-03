//
//  PostgresPivotPlan.swift
//  RowFrame
//
//  Copyright (c) 2026 Jerry Hale.
//
//  This file is part of RowFrame and is licensed under the GNU Affero
//  General Public License, version 3 only. See LICENSE for the full text.
//
//  SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
import PostgresNIO
import RowFrameCore

enum PostgresPivotField: Sendable {
    case scalar(String, ValueType)
    case member(id: String, label: String)
    case joined(value: String, missing: String)
    case dateBucket(PostgresDateBucket)

    private static func text(_ expression: String) -> String {
        "((\(expression))::text COLLATE pg_catalog.\"C\")"
    }

    var columns: [String] {
        switch self {
        case .scalar(let column, _): [column]
        case .member(let id, let label): [id, label]
        case .joined(let value, let missing): [value, missing]
        case .dateBucket(let bucket): [bucket.sourceColumn]
        }
    }

    var comparison: String {
        let quote = PostgresJoinedSource.quote
        switch self {
        case .scalar(let column, .text): return Self.text(quote(column))
        case .scalar(let column, _), .member(let column, _): return quote(column)
        case .dateBucket(let bucket): return bucket.key
        case .joined(let value, let missing):
            return Self.text("(CASE WHEN \(quote(missing)) THEN 'unmatched' ELSE 'value.' || \(quote(value))::text END)")
        }
    }

    var groupKey: String {
        if case .scalar(_, .decimal) = self { return "pg_catalog.trim_scale(\(comparison))" }
        return comparison
    }

    var label: String {
        let quote = PostgresJoinedSource.quote
        switch self {
        case .member(_, let label): return Self.text(quote(label))
        case .dateBucket(let bucket): return Self.text(bucket.display)
        case .joined(let value, let missing):
            return Self.text("(CASE WHEN \(quote(missing)) THEN 'Unmatched' ELSE \(quote(value))::text END)")
        default: return Self.text(groupKey)
        }
    }

    func member(field: String, key: String?, label: String?) throws -> PivotResult.Member {
        guard let key else { return .init(fieldId: field, memberId: nil, label: "NULL") }
        guard let label else { throw DatasetReadFailure.invalidPlan }
        let id: String
        if case .scalar(_, .text) = self { id = "text." + DiscoveredDatasetID.encode(key) }
        else { id = key }
        return .init(fieldId: field, memberId: id, label: label)
    }

    private var allowsNullMember: Bool {
        switch self {
        case .joined, .dateBucket: true
        default: false
        }
    }

    private func isNullMember(_ value: PivotValue) -> Bool {
        guard allowsNullMember, case .member(let id) = value else { return false }
        return id.rawValue == "null"
    }

    func filterValue(key: String?) -> PivotValue? {
        guard let key else { return allowsNullMember ? .member(MemberID("null")) : nil }
        switch self {
        case .member, .joined: return .member(MemberID(key))
        case .dateBucket(let bucket): return bucket.accepts(key) ? .member(MemberID(key)) : nil
        case .scalar(_, .text): return .text(key)
        case .scalar(_, .integer): return .integer(key)
        case .scalar(_, .decimal):
            return ["NaN", "Infinity", "-Infinity"].contains(key) ? nil : .decimal(key)
        case .scalar(_, .date): return key.utf8.count == 10 && key.utf8.first.map { (48...57).contains($0) } == true ? .date(key) : nil
        case .scalar(_, .boolean): return .boolean(key == "true")
        case .scalar(_, .member): return nil
        }
    }

    var searchKeyType: String {
        switch self {
        case .member, .scalar(_, .integer): "bigint"
        case .scalar(_, .decimal): "numeric"
        case .dateBucket, .scalar(_, .date): "date"
        case .scalar(_, .boolean): "boolean"
        default: "text"
        }
    }

    func condition(_ predicate: PivotFilter.Predicate, bindings: inout PostgresBindings,
                   failure: DatasetReadFailure) throws -> String {
        let column = comparison
        let hasNullMember = predicate.operands.contains(where: isNullMember)
        let parameters = try predicate.operands.filter { !isNullMember($0) }.map { value in
            try bind(value, into: &bindings, failure: failure)
        }
        switch predicate {
        case .equals: return hasNullMember ? "\(column) IS NULL" : "\(column) = \(parameters[0])"
        case .oneOf:
            guard !parameters.isEmpty else { return "\(column) IS NULL" }
            let match = "\(column) IN (\(parameters.joined(separator: ", ")))"
            return hasNullMember ? "(\(match) OR \(column) IS NULL)" : match
        case .between: return "\(column) BETWEEN \(parameters[0]) AND \(parameters[1])"
        case .compare(let comparison, _):
            if hasNullMember { return "\(column) IS NOT NULL" }
            let symbol: String
            switch comparison {
            case .notEquals: symbol = "<>"
            case .lessThan: symbol = "<"
            case .lessThanOrEqual: symbol = "<="
            case .greaterThan: symbol = ">"
            case .greaterThanOrEqual: symbol = ">="
            }
            return "\(column) \(symbol) \(parameters[0])"
        case .isNull: return "\(column) IS NULL"
        case .isBlank:
            switch self {
            case .scalar(_, .text): return "\(column) = ''"
            case .joined: return "\(column) = 'value.'"
            default: throw failure
            }
        }
    }

    private func bind(_ value: PivotValue, into bindings: inout PostgresBindings,
                      failure: DatasetReadFailure) throws -> String {
        let parameter = "$\(bindings.count + 1)"
        switch (self, value) {
        case (.scalar(_, .text), .text(let text)):
            guard !text.utf8.contains(0) else { throw failure }
            bindings.append(text)
        case (.scalar(_, .integer), .integer(let text)):
            guard let integer = Int64(text) else { throw failure }
            bindings.append(integer)
        case (.member, .member(let member)):
            guard let integer = Int64(member.rawValue), String(integer) == member.rawValue else { throw failure }
            bindings.append(integer)
        case (.joined, .member(let member)):
            let key = member.rawValue
            guard (key == "unmatched" || key.hasPrefix("value.")), !key.utf8.contains(0) else { throw failure }
            bindings.append(key)
        case (.dateBucket(let bucket), .member(let member)):
            guard bucket.accepts(member.rawValue) else { throw failure }
            bindings.append(member.rawValue)
            return "\(parameter)::text::date"
        case (.scalar(_, .decimal), .decimal(let text)):
            bindings.append(text)
            return "\(parameter)::text::numeric"
        case (.scalar(_, .date), .date(let date)):
            bindings.append(date)
            return "\(parameter)::text::date"
        case (.scalar(_, .boolean), .boolean(let boolean)):
            bindings.append(boolean)
        default: throw failure
        }
        return parameter
    }
}

struct PostgresPivotPlan: Sendable {
    private struct Dimension: Sendable {
        let id: String
        let field: PostgresPivotField
    }

    private struct Aggregate: Sendable {
        enum Result: Sendable {
            case scalar(PivotResult.Measure.Kind)
            case quotient(scale: Int, rounding: WeightedRatio.Rounding, zeroDenominator: WeightedRatio.ZeroDenominator)
        }

        let measure: MeasureDefinition
        let expressions: [String]
        let result: Result

        func value(_ raw: ArraySlice<String?>) throws -> PivotResult.Value? {
            guard let numerator = raw.first ?? nil else { return nil }
            guard !raw.compactMap({ $0 }).contains(where: { ["NaN", "Infinity", "-Infinity"].contains($0) }) else {
                throw DatasetReadFailure.invalidPlan
            }
            switch result {
            case .scalar(let kind):
                return .init(type: kind, value: numerator)
            case .quotient(let scale, let rounding, let zeroDenominator):
                guard let denominator = raw.last ?? nil else { throw DatasetReadFailure.invalidPlan }
                return try ExactRatio.divide(numerator, by: denominator, scale: scale,
                                             rounding: rounding, zeroDenominator: zeroDenominator)
                    .map { .init(type: .decimal, value: $0) }
            }
        }
    }

    let query: PostgresQuery?
    let budgetFailure: PivotBudgetFailure?
    let readColumns: [String]
    private let rows: [Dimension]
    private let columns: [Dimension]
    private let measures: PivotMeasureLayout
    private let aggregateSQL: [Aggregate]
    private let metrics: [PivotResult.Measure]
    private let currencies: [FieldID]

    init(_ definition: PivotDefinition, dataset: AuthorizedDataset, fields: [FieldID: PostgresPivotField]) throws {
        let catalog = dataset.catalog
        try definition.validate(against: catalog)
        let granted = Set(catalog.fields.map(\.id))
        func field(_ id: FieldID) throws -> PostgresPivotField {
            guard let field = fields[id], granted.contains(id) else {
                throw DatasetReadFailure.invalidPlan
            }
            return field
        }
        func dimension(_ id: FieldID) throws -> Dimension {
            try .init(id: id.rawValue, field: field(id))
        }
        let rows = try definition.rows.map(dimension)
        let columns = try definition.columns.map(dimension)
        self.rows = rows
        self.columns = columns
        var projected = (rows + columns).flatMap { $0.field.columns }
        let paths = Set(dataset.published.joinPaths.map(\.id))
        let selected = try definition.measures.map { id in
            guard let measure = catalog.measures.first(where: { $0.id == id }),
                  let scope = dataset.published.measureScope(for: measure), scope.sourceGrain == catalog.grain,
                  paths.isSubset(of: scope.allowedJoinPathIds) else { throw DatasetReadFailure.invalidPlan }
            return measure
        }
        let measures = try PivotMeasureLayout(measures: selected, catalog: catalog)
        self.measures = measures
        let types = Dictionary(uniqueKeysWithValues: catalog.fields.map { ($0.id, $0.valueType) })
        func kind(_ measure: MeasureDefinition) -> PivotResult.Measure.Kind {
            let operand = measure.aggregation.fieldID.flatMap { types[$0] }
            return measure.aggregation.resultType(operand: operand) == .integer ? .integer : .decimal
        }
        var seenCurrencies: Set<FieldID> = []
        let currencyFields = try selected.compactMap { measure -> FieldID? in
            switch measure.currency {
            case .unresolved: throw DatasetReadFailure.currencyPolicyRequired
            case .scoped(let id): return seenCurrencies.insert(id).inserted ? id : nil
            default: return nil
            }
        }
        currencies = currencyFields
        metrics = selected.map { measure in
            let code: String?
            if measure.format == .currency, case .fixed(let fixed) = measure.currency { code = fixed } else { code = nil }
            return .init(id: measure.id.rawValue, label: measure.label, valueType: kind(measure), format: measure.format.rawValue,
                         unit: measure.unit, decimalScale: measure.decimalScale, currencyCode: code)
        }

        let aggregates = try measures.aggregates.map { measure -> Aggregate in
            let operands = try measure.aggregation.fieldIDs.map { id in
                let binding = try field(id)
                projected += binding.columns
                return binding.comparison
            }
            let scalar = Aggregate.Result.scalar(kind(measure))
            func aggregate(_ expressions: [String], result: Aggregate.Result? = nil) -> Aggregate {
                .init(measure: measure, expressions: expressions, result: result ?? scalar)
            }
            switch measure.aggregation {
            case .rowCount:
                return aggregate(["count(*)"])
            case .distinctCount:
                return aggregate(["count(DISTINCT \(operands[0]))"])
            case .min, .max:
                return aggregate(["\(measure.aggregation.kind.rawValue)(\(operands[0]))"])
            case .sum:
                return aggregate(["sum(\(operands[0])::numeric)"])
            case .average:
                guard let scale = measure.decimalScale else { throw DatasetReadFailure.invalidPlan }
                // Sum and count preserve the exact mean until the requested final rounding.
                let operand = operands[0]
                return aggregate(["sum(\(operand)::numeric)", "count(\(operand))"],
                                 result: .quotient(scale: scale, rounding: .halfAwayFromZero, zeroDenominator: .null))
            case .weightedRatio(let ratio):
                guard let scale = measure.decimalScale else { throw DatasetReadFailure.invalidPlan }
                let eligible = operands.map { "\($0) IS NOT NULL" }.joined(separator: " AND ")
                let sums = operands.map { "(sum(\($0)::numeric) FILTER (WHERE \(eligible)))" }
                return aggregate(sums, result: .quotient(scale: scale, rounding: ratio.rounding, zeroDenominator: ratio.zeroDenominator))
            case .percentOfTotal:
                throw DatasetReadFailure.invalidPlan
            }
        }
        aggregateSQL = aggregates
        let currencyChecks = try currencyFields.map { id -> String in
            let currency = try field(id)
            guard case .scalar(let name, .text) = currency else { throw DatasetReadFailure.invalidPlan }
            projected.append(name)
            let value = currency.comparison
            let smallest = "min(\(value))"
            return """
                CASE WHEN count(*) = 0 THEN NULL
                     WHEN count(\(value)) = count(*) AND \(smallest) = max(\(value))
                          AND \(smallest) ~ '^[A-Z]{3}$' THEN \(smallest)
                     ELSE '' END
                """
        }

        let scope = try PostgresPivotScope(dataset: dataset, fields: fields, inputs: definition.inputs, filters: definition.filters)
        readColumns = PostgresReadSource.uniqueColumns(projected + scope.columns)
        let budget = PivotResultAssembly.planBudget(rowDepth: rows.count, columnDepth: columns.count, measures: metrics.count)
        budgetFailure = budget
        guard budget == nil else { query = nil; return }

        let source = PostgresReadSource(dataset: dataset, columns: readColumns)
        let projection = projected.isEmpty ? "1"
            : PostgresReadSource.uniqueColumns(projected).map(PostgresJoinedSource.quote).joined(separator: ", ")
        var ctes = ["scoped_rows AS MATERIALIZED (SELECT \(projection) FROM \(source.from)\(scope.whereClause))"]
        let currencySQL: String
        let currencyGuard: String
        if currencyChecks.isEmpty {
            currencySQL = "'[]'::text"
            currencyGuard = ""
        } else {
            ctes.append("rf_currency_scope AS (SELECT \(Self.array(currencyChecks)) AS codes FROM scoped_rows)")
            currencySQL = "(SELECT codes::text FROM rf_currency_scope)"
            // Reject invalid currency scopes before running numeric aggregates or materializing detail groups.
            currencyGuard = #" WHERE (SELECT NOT (codes @> '[""]'::jsonb) FROM rf_currency_scope)"#
        }
        let valid = source.valid
        // Each prefix has explicit levels, including the empty prefix used for totals.
        let branches = (0...rows.count).reversed().flatMap { rowLevel in
            (0...columns.count).reversed().map { columnLevel in
                let included = Array(rows.prefix(rowLevel)) + columns.prefix(columnLevel)
                let dimensions = included.flatMap { dimension in
                    ["\(dimension.field.groupKey)::text", "min(\(dimension.field.label))"]
                }
                let required = MeasureRollup.required(rowLevel: rowLevel, columnLevel: columnLevel,
                                                      rowDepth: rows.count, columnDepth: columns.count)
                let values = aggregates.flatMap { aggregate in
                    let allowed = aggregate.measure.validRollups.isSuperset(of: required)
                    return aggregate.expressions.map { allowed ? "\($0)::text" : "NULL::text" }
                }
                let grouping = included.isEmpty ? " HAVING count(*) >= 0"
                    : " GROUP BY " + included.map(\.field.groupKey).joined(separator: ", ")
                return """
                    SELECT \(rowLevel)::bigint, \(columnLevel)::bigint, \(Self.array(dimensions))::text, \(Self.array(values))::text,
                           \(valid), \(currencySQL) FROM scoped_rows\(currencyGuard)\(grouping)
                    """
            }
        }
        let sql = """
            \(source.with(ctes))
            SELECT * FROM (\(branches.joined(separator: "\nUNION ALL\n"))) AS rf_groups
            LIMIT \(PivotResultAssembly.maxGroups + 1)
            """
        query = .init(unsafeSQL: sql, binds: scope.bindings)
    }

    private static func array(_ values: [String]) -> String {
        if values.isEmpty { return "'[]'::jsonb" }
        // Chunk the variadic call within PostgreSQL's function argument limit.
        let arrays = stride(from: 0, to: values.count, by: 50).map { start in
            "pg_catalog.jsonb_build_array(\(values[start..<min(start + 50, values.count)].joined(separator: ", ")))"
        }
        return "(\(arrays.joined(separator: " || ")))"
    }

    func read(using connection: PostgresConnection, control: DatasetReadControl) async throws -> PivotReading {
        guard let query else { throw DatasetReadFailure.invalidPlan }
        let groups = try await connection.reportingRows(query)
        try await control.check()
        guard let first = groups.first else { throw DatasetReadFailure.invalidPlan }
        let decoder = JSONDecoder()
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        typealias GroupRow = (Int64, Int64, String, String, Bool, String)
        let (_, _, _, _, valid, currencyJSON) = try first.decode(GroupRow.self)
        guard valid else { throw DatasetReadFailure.joinFanOut }
        let codes = try decoder.decode([String?].self, from: Data(currencyJSON.utf8))
        guard codes.count == currencies.count else { throw DatasetReadFailure.invalidPlan }
        guard codes.compactMap({ $0 }).allSatisfy(MeasureCurrency.isCode) else { throw DatasetReadFailure.currencyScopeRequired }
        try PivotResultAssembly.requireGroupBudget(groups.count)
        let resultMetrics = zip(metrics, measures.definitions).map { metric, measure in
            var output = metric
            if measure.format == .currency, case .scoped(let field) = measure.currency,
               let index = currencies.firstIndex(of: field), let code = codes[index] {
                output.currencyCode = code
                output.unit = code
            }
            return output
        }
        var details: [PivotResultAssembly.Group] = []
        var rollups: [PivotResultAssembly.Group] = []
        for group in groups {
            try await control.check()
            let (row, column, memberJSON, valueJSON, _, _) = try group.decode(GroupRow.self)
            guard (0...rows.count).contains(Int(row)), (0...columns.count).contains(Int(column)) else {
                throw DatasetReadFailure.invalidPlan
            }
            let included = Array(rows.prefix(Int(row))) + columns.prefix(Int(column))
            let pairs = try decoder.decode([String?].self, from: Data(memberJSON.utf8))
            guard pairs.count == included.count * 2 else { throw DatasetReadFailure.invalidPlan }
            let members = try included.enumerated().map { index, dimension in
                try dimension.field.member(field: dimension.id, key: pairs[2 * index], label: pairs[2 * index + 1])
            }
            let raw = try decoder.decode([String?].self, from: Data(valueJSON.utf8))
            var offset = 0
            let values = try aggregateSQL.map { aggregate in
                let next = offset + aggregate.expressions.count
                guard next <= raw.count else { throw DatasetReadFailure.invalidPlan }
                defer { offset = next }
                return try aggregate.value(raw[offset..<next])
            }
            guard offset == raw.count else { throw DatasetReadFailure.invalidPlan }
            let rowPath = row == 0 ? .root : try PivotResultAssembly.Path(members: Array(members.prefix(Int(row))), encoder: encoder)
            let columnPath = column == 0 ? .root : try PivotResultAssembly.Path(members: Array(members.suffix(Int(column))), encoder: encoder)
            let result = PivotResultAssembly.Group(row: rowPath, column: columnPath, values: values)
            if row == rows.count && column == columns.count { details.append(result) } else { rollups.append(result) }
        }
        let displayedValues = try measures.displayedValues(in: details + rollups)
        let (result, counts) = try PivotResultAssembly.assemble(details: details, rollups: rollups,
            rowFields: rows.map(\.id), columnFields: columns.map(\.id), metrics: resultMetrics,
            measureDefinitions: measures.definitions, displayedValues: displayedValues)
        return .init(result: result, counts: counts)
    }
}

struct PostgresPivotScope {
    private(set) var bindings = PostgresBindings()
    private(set) var columns: [String] = []
    private var conditions: [String] = []

    var whereClause: String {
        conditions.isEmpty ? "" : " WHERE " + conditions.joined(separator: " AND ")
    }

    init(dataset: AuthorizedDataset, fields: [FieldID: PostgresPivotField], inputs: [PivotInput],
         filters: [PivotFilter] = []) throws {
        let published = dataset.published
        let scope = dataset.permissions.rows
        if case .customers(let ids) = scope {
            guard let column = published.customerColumn else { throw DatasetReadFailure.invalidPlan }
            columns.append(column)
            conditions.append("\(PostgresJoinedSource.quote(column)) = ANY($1::bigint[])")
            // A policy ID outside the signed PostgreSQL range cannot match a row.
            bindings.append(ids.compactMap { Int64(exactly: $0) })
        }
        func denies(_ value: PivotValue, field: FieldID) -> Bool {
            guard case .customers(let policyField) = published.rowPolicy, field == policyField,
                  case .customers(let allowed) = scope, case .member(let member) = value,
                  let id = Int64(member.rawValue) else { return false }
            guard let policyID = UInt64(exactly: id) else { return true }
            return !allowed.contains(policyID)
        }
        for input in inputs {
            guard let mapping = published.inputs[input.inputID], let field = fields[mapping.field] else {
                throw DatasetReadFailure.invalidPlan
            }
            let predicate = input.selection.predicate
            if predicate.operands.contains(where: { denies($0, field: mapping.field) }) {
                throw DatasetReadFailure.deniedInput(input.inputID)
            }
            if case .member(_, let allowed) = mapping {
                for operand in predicate.operands {
                    guard case .member(let member) = operand, let id = UInt64(member.rawValue), allowed.contains(id) else {
                        throw DatasetReadFailure.invalidInput(input.inputID)
                    }
                }
            }
            try append(predicate, field: field, failure: .invalidInput(input.inputID))
        }
        for filter in filters {
            guard let field = fields[filter.fieldID] else { throw DatasetReadFailure.invalidPlan }
            if filter.predicate.operands.contains(where: { denies($0, field: filter.fieldID) }) {
                throw DatasetReadFailure.deniedFilter(filter.fieldID)
            }
            try append(filter.predicate, field: field, failure: .invalidFilter(filter.fieldID))
        }
    }

    private mutating func append(_ predicate: PivotFilter.Predicate, field: PostgresPivotField,
                                 failure: DatasetReadFailure) throws {
        let condition = try field.condition(predicate, bindings: &bindings, failure: failure)
        conditions.append(condition)
        columns += field.columns
    }
}
