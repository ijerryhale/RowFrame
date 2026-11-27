import Crypto
import Foundation
import MySQLKit
import RowFrameCore

enum MySQLReadFailure: Error {
    case invalidPlan
    case invalidFilter(FieldID)
    case resultTooLarge
    case timedOut
}

private enum FixtureSQL {
    static let statementTimeMilliseconds = 2_000
    static let maxGroups = 500
    static let maxAxisPaths = 100
    static let maxLogicalCells = 10_000
    static let fieldColumns: [FieldID: String] = [
        FieldID("region"): "region_id",
        FieldID("channel"): "channel_id",
        FieldID("line-amount"): "line_amount",
    ]

    static let dimensions: [FieldID: Dimension] = [
        FieldID("region"): Dimension(field: "region", idColumn: "region_id", labelColumn: "region_label"),
        FieldID("channel"): Dimension(field: "channel", idColumn: "channel_id", labelColumn: "channel_label"),
    ]

    struct Dimension: Sendable {
        let field: String
        let idColumn: String
        let labelColumn: String

        func member(in row: MySQLRow) throws -> PivotResult.Member {
            guard let label = row.column(labelColumn)?.string else { throw MySQLReadFailure.invalidPlan }
            return try PivotResult.Member(fieldId: field, memberId: row.exactUnsigned(idColumn), label: label)
        }
    }

    static var select: String { "SELECT /*+ MAX_EXECUTION_TIME(\(statementTimeMilliseconds)) */" }

    static func predicate(for scope: FixtureRowScope) -> (conditions: [String], binds: [MySQLData]) {
        switch scope {
        case .all: return ([], [])
        case .regions(let ids):
            guard !ids.isEmpty else { return (["FALSE"], []) }
            let values = Array(repeating: "CAST(? AS UNSIGNED)", count: ids.count).joined(separator: ", ")
            return (["region_id IN (\(values))"], ids.map { .init(string: String($0)) })
        }
    }

    static func whereClause(_ conditions: [String]) -> String {
        conditions.isEmpty ? "" : "WHERE " + conditions.joined(separator: " AND ")
    }
}

struct MySQLPivotPlan: Sendable {
    private struct Group {
        let row: [PivotResult.Member]
        let column: [PivotResult.Member]
        let values: [PivotResult.Value?]
    }

    let sql: String
    let binds: [MySQLData]
    let permissions: PivotPermissions
    private let rows: [FixtureSQL.Dimension]
    private let columns: [FixtureSQL.Dimension]
    private let metrics: [PivotResult.Measure]

    init(_ definition: PivotDefinition, catalog: DatasetDefinition, source: MySQLCatalogView, permissions: PivotPermissions) throws {
        try definition.validate(against: catalog)
        self.permissions = permissions
        func dimensions(_ fields: [FieldID]) throws -> [FixtureSQL.Dimension] {
            try fields.map {
                guard let dimension = FixtureSQL.dimensions[$0] else { throw MySQLReadFailure.invalidPlan }
                return dimension
            }
        }
        rows = try dimensions(definition.rows)
        columns = try dimensions(definition.columns)
        let grouped = rows + columns
        let groupColumns = grouped.flatMap { [$0.idColumn, $0.labelColumn] }

        var metricColumns: [String] = []
        var measures: [PivotResult.Measure] = []
        for (index, id) in definition.measures.enumerated() {
            guard let measure = catalog.measures.first(where: { $0.id == id }) else { throw MySQLReadFailure.invalidPlan }
            let expression: String
            let kind: PivotResult.Measure.Kind
            switch measure.aggregation {
            case .sum(let field):
                guard let column = FixtureSQL.fieldColumns[field] else { throw MySQLReadFailure.invalidPlan }
                expression = "SUM(\(column))"
                kind = .decimal
            case .rowCount:
                expression = "COUNT(*)"
                kind = .integer
            }
            metricColumns.append("\(expression) AS metric_\(index)")
            measures.append(.init(id: id.rawValue, label: measure.label, valueType: kind))
        }
        metrics = measures

        let scope = FixtureSQL.predicate(for: permissions.rows)
        let filters = try Self.filterConditions(for: definition)
        let predicates = scope.conditions + filters.conditions

        var levels = [(rows.count, columns.count)]
        if !rows.isEmpty && !columns.isEmpty {
            levels += [(rows.count, 0), (0, columns.count)]
        }
        if !grouped.isEmpty { levels.append((0, 0)) }
        let rowDimensions = rows
        let columnDimensions = columns
        let branches = levels.enumerated().map { index, level in
            let (rowLevel, columnLevel) = level
            let included = (rowDimensions.prefix(rowLevel) + columnDimensions.prefix(columnLevel))
                .flatMap { [$0.idColumn, $0.labelColumn] }
            let projection = ["\(rowLevel) AS row_level", "\(columnLevel) AS column_level"] +
                groupColumns.map { included.contains($0) ? $0 : "NULL AS \($0)" } + metricColumns
            let select = index == 0 ? FixtureSQL.select : "SELECT"
            let grouping = included.isEmpty ? "" : " GROUP BY " + included.joined(separator: ", ")
            return "\(select) \(projection.joined(separator: ", ")) FROM scoped_rows\(grouping)"
        }
        sql = """
            WITH scoped_rows AS (
                SELECT * FROM \(source.sql) \(FixtureSQL.whereClause(predicates))
            )
            \(branches.joined(separator: "\nUNION ALL\n"))
            LIMIT \(FixtureSQL.maxGroups + 1)
            """
        binds = scope.binds + filters.binds
    }

    static func filterConditions(for definition: PivotDefinition) throws -> (conditions: [String], binds: [MySQLData]) {
        var predicates: [String] = []
        var parameters: [MySQLData] = []
        for filter in definition.filters {
            guard let column = FixtureSQL.fieldColumns[filter.fieldID] else { throw MySQLReadFailure.invalidPlan }
            let values: [PivotValue]
            switch filter.predicate {
            case .equals(let value): values = [value]
            case .oneOf(let choices): values = choices
            }
            let placeholders = try values.map {
                let (placeholder, value) = try Self.binding($0, field: filter.fieldID)
                parameters.append(value)
                return placeholder
            }
            switch filter.predicate {
            case .equals:
                predicates.append("\(column) = \(placeholders[0])")
            case .oneOf:
                predicates.append("\(column) IN (\(placeholders.joined(separator: ", ")))")
            }
        }
        return (predicates, parameters)
    }

    private static func binding(_ value: PivotValue, field: FieldID) throws -> (String, MySQLData) {
        switch value {
        case .member(let member):
            guard let id = UInt64(member.rawValue), String(id) == member.rawValue else {
                throw MySQLReadFailure.invalidFilter(field)
            }
            // A string parameter with an explicit integer cast preserves all unsigned BIGINT values.
            return ("CAST(? AS UNSIGNED)", .init(string: member.rawValue))
        case .decimal(let decimal):
            let unsigned = decimal.first == "-" ? decimal.dropFirst() : decimal[...]
            let parts = unsigned.split(separator: ".")
            guard let whole = parts.first, whole.drop(while: { $0 == "0" }).count <= 22,
                  parts.count < 2 || parts[1].dropFirst(2).allSatisfy({ $0 == "0" }) else {
                throw MySQLReadFailure.invalidFilter(field)
            }
            return ("CAST(? AS DECIMAL(24,2))", .init(string: decimal))
        default:
            throw MySQLReadFailure.invalidFilter(field)
        }
    }

    func result(from groups: [MySQLRow]) throws -> PivotResult {
        guard groups.count <= FixtureSQL.maxGroups else { throw MySQLReadFailure.resultTooLarge }
        var details: [Group] = []
        var rollups: [Group] = []
        for row in groups {
            guard let rowLevel = row.column("row_level")?.int, rowLevel == 0 || rowLevel == rows.count,
                  let columnLevel = row.column("column_level")?.int, columnLevel == 0 || columnLevel == columns.count else {
                throw MySQLReadFailure.invalidPlan
            }
            let rowKey = try rows.prefix(rowLevel).map { try $0.member(in: row) }
            let columnKey = try columns.prefix(columnLevel).map { try $0.member(in: row) }
            let values: [PivotResult.Value?] = try metrics.enumerated().map { index, metric in
                let name = "metric_\(index)"
                switch metric.valueType {
                case .integer:
                    return try .init(type: .integer, value: row.exactUnsigned(name))
                case .decimal:
                    guard let field = row.column(name) else { throw MySQLReadFailure.invalidPlan }
                    guard field.buffer != nil else { return nil }
                    return try .init(type: .decimal, value: row.exactDecimal(name))
                }
            }
            let group = Group(row: rowKey, column: columnKey, values: values)
            if rowLevel == rows.count && columnLevel == columns.count { details.append(group) }
            else { rollups.append(group) }
        }
        let rowKeys = Set(details.map(\.row)).sorted(by: Self.axisLess)
        let columnKeys = Set(details.map(\.column)).sorted(by: Self.axisLess)
        let rowPaths = rows.isEmpty ? 1 : rowKeys.count + 1
        let columnPaths = columns.isEmpty ? 1 : columnKeys.count + 1
        guard rowPaths <= FixtureSQL.maxAxisPaths, columnPaths <= FixtureSQL.maxAxisPaths,
              rowPaths * columnPaths * metrics.count <= FixtureSQL.maxLogicalCells else {
            throw MySQLReadFailure.resultTooLarge
        }
        let rowIndices = Dictionary(uniqueKeysWithValues: rowKeys.enumerated().map { ($0.element, $0.offset) })
        let columnIndices = Dictionary(uniqueKeysWithValues: columnKeys.enumerated().map { ($0.element, $0.offset) })
        let positioned = try details.map { cell in
            guard let row = rowIndices[cell.row], let column = columnIndices[cell.column] else {
                throw MySQLReadFailure.invalidPlan
            }
            return PivotResult.Cell(row: row, column: column, values: cell.values)
        }.sorted { ($0.row, $0.column) < ($1.row, $1.column) }
        let totals = try rollups.map { group -> PivotResult.Total in
            let row: Int? = group.row.isEmpty ? nil : rowIndices[group.row]
            let column: Int? = group.column.isEmpty ? nil : columnIndices[group.column]
            guard group.row.isEmpty || row != nil, group.column.isEmpty || column != nil else {
                throw MySQLReadFailure.invalidPlan
            }
            return PivotResult.Total(rowLevel: group.row.count, columnLevel: group.column.count,
                                     row: row, column: column, values: group.values)
        }
        func order(_ total: PivotResult.Total) -> (Int, Int, Int, Int) {
            (-total.rowLevel, -total.columnLevel, total.row ?? -1, total.column ?? -1)
        }
        return PivotResult(
            rows: rowKeys.map(PivotResult.Axis.init),
            columns: columnKeys.map(PivotResult.Axis.init),
            measures: metrics,
            cells: positioned,
            totals: totals.sorted { order($0) < order($1) }
        )
    }

    private static func axisLess(_ lhs: [PivotResult.Member], _ rhs: [PivotResult.Member]) -> Bool {
        lhs.lexicographicallyPrecedes(rhs) {
            let a = $0.memberId
            let b = $1.memberId
            return a.count == b.count ? a < b : a.count < b.count
        }
    }
}

struct MySQLMemberSearch: Sendable {
    private struct Cursor: Codable {
        let field: String
        let query: String
        let after: UInt64
    }

    private struct CursorContext: Encodable, Sendable {
        let owner: String
        let permissions: PivotPermissions
    }

    private static let cursorKey = SymmetricKey(size: .bits256)

    let sql: String
    let binds: [MySQLData]
    let permissions: PivotPermissions
    private let cursorContext: Data
    private let dimension: FixtureSQL.Dimension
    private let query: String
    private let limit: Int

    static func supports(_ field: FieldID) -> Bool { FixtureSQL.dimensions[field] != nil }

    init(field: FieldID, query: String, cursor: String?, limit: Int, owner: String,
         source: MySQLCatalogView, permissions: PivotPermissions) throws {
        guard let dimension = FixtureSQL.dimensions[field], (1...100).contains(limit),
              query.unicodeScalars.count <= 256 else { throw MySQLReadFailure.invalidPlan }
        self.dimension = dimension
        self.query = query
        self.limit = limit
        self.permissions = permissions
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        cursorContext = try encoder.encode(CursorContext(owner: owner, permissions: permissions))
        let id = dimension.idColumn
        let label = dimension.labelColumn
        var (conditions, parameters) = FixtureSQL.predicate(for: permissions.rows)
        if !query.isEmpty {
            conditions.append("(LOCATE(?, \(label)) > 0 OR LOCATE(?, CAST(\(id) AS CHAR)) > 0)")
            parameters += [.init(string: query), .init(string: query)]
        }
        if let cursor {
            let signatureSize = SHA256.byteCount
            guard cursor.utf8.count <= 2_048, let bytes = Data(base64Encoded: cursor), bytes.count > signatureSize,
                  HMAC<SHA256>.isValidAuthenticationCode(bytes.suffix(signatureSize),
                      authenticating: cursorContext + bytes.dropLast(signatureSize), using: Self.cursorKey),
                  let parsed = try? JSONDecoder().decode(Cursor.self, from: bytes.dropLast(signatureSize)),
                  parsed.field == dimension.field, parsed.query == query else { throw MySQLReadFailure.invalidPlan }
            conditions.append("\(id) > CAST(? AS UNSIGNED)")
            parameters.append(.init(string: String(parsed.after)))
        }
        sql = """
            \(FixtureSQL.select) DISTINCT \(id), \(label)
            FROM \(source.sql)
            \(FixtureSQL.whereClause(conditions))
            ORDER BY \(id)
            LIMIT \(limit + 1)
            """
        binds = parameters
    }

    func page(from rows: [MySQLRow]) throws -> MemberPage {
        let members = try rows.prefix(limit).map { row in
            let member = try dimension.member(in: row)
            return MemberPage.Member(id: member.memberId, label: member.label)
        }
        var nextCursor: String?
        if rows.count > limit, let id = members.last?.id, let after = UInt64(id) {
            let payload = try JSONEncoder().encode(Cursor(field: dimension.field, query: query, after: after))
            let signature = HMAC<SHA256>.authenticationCode(for: cursorContext + payload, using: Self.cursorKey)
            nextCursor = (payload + Data(signature)).base64EncodedString()
        }
        return MemberPage(members: members, nextCursor: nextCursor)
    }
}
