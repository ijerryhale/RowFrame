import Foundation
import MySQLKit
import RowFrameCore

enum MySQLReadFailure: Error {
    case invalidPlan
    case invalidFilter(FieldID)
    case tooManyGroups
    case timedOut
}

private enum FixtureSQL {
    static let view = "rowframe_fixture.approved_order_lines"
    static let statementTimeMilliseconds = 2_000
    static let maxGroups = 500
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
}

struct MySQLPivotPlan: Sendable {
    let sql: String
    let binds: [MySQLData]
    private let rows: [FixtureSQL.Dimension]
    private let columns: [FixtureSQL.Dimension]
    private let metrics: [PivotResult.Measure]

    init(_ definition: PivotDefinition, catalog: DatasetDefinition) throws {
        try definition.validate(against: catalog)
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

        var projection = groupColumns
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
            projection.append("\(expression) AS metric_\(index)")
            measures.append(.init(id: id.rawValue, label: measure.label, valueType: kind))
        }
        metrics = measures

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

        var clauses = ["\(FixtureSQL.select) \(projection.joined(separator: ", "))", "FROM \(FixtureSQL.view)"]
        if !predicates.isEmpty {
            clauses.append("WHERE \(predicates.joined(separator: " AND "))")
        }
        if !grouped.isEmpty {
            clauses.append("GROUP BY \(groupColumns.joined(separator: ", "))")
            clauses.append("ORDER BY \(grouped.map(\.idColumn).joined(separator: ", "))")
        }
        clauses.append("LIMIT \(FixtureSQL.maxGroups + 1)")
        sql = clauses.joined(separator: "\n")
        binds = parameters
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
        guard groups.count <= FixtureSQL.maxGroups else { throw MySQLReadFailure.tooManyGroups }
        let cells = try groups.map { row in
            let rowKey = try rows.map { try $0.member(in: row) }
            let columnKey = try columns.map { try $0.member(in: row) }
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
            return (row: rowKey, column: columnKey, values: values)
        }
        let rowKeys = Set(cells.map(\.row)).sorted(by: Self.axisLess)
        let columnKeys = Set(cells.map(\.column)).sorted(by: Self.axisLess)
        let rowIndices = Dictionary(uniqueKeysWithValues: rowKeys.enumerated().map { ($0.element, $0.offset) })
        let columnIndices = Dictionary(uniqueKeysWithValues: columnKeys.enumerated().map { ($0.element, $0.offset) })
        let positioned = try cells.map { cell in
            guard let row = rowIndices[cell.row], let column = columnIndices[cell.column] else {
                throw MySQLReadFailure.invalidPlan
            }
            return PivotResult.Cell(row: row, column: column, values: cell.values)
        }
        return PivotResult(
            rows: rowKeys.map(PivotResult.Axis.init),
            columns: columnKeys.map(PivotResult.Axis.init),
            measures: metrics,
            cells: positioned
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

    let sql: String
    let binds: [MySQLData]
    private let dimension: FixtureSQL.Dimension
    private let query: String
    private let limit: Int

    static func supports(_ field: FieldID) -> Bool { FixtureSQL.dimensions[field] != nil }

    init(field: FieldID, query: String, cursor: String?, limit: Int) throws {
        guard let dimension = FixtureSQL.dimensions[field], (1...100).contains(limit),
              query.unicodeScalars.count <= 256 else { throw MySQLReadFailure.invalidPlan }
        self.dimension = dimension
        self.query = query
        self.limit = limit
        let id = dimension.idColumn
        let label = dimension.labelColumn
        var conditions: [String] = []
        var parameters: [MySQLData] = []
        if !query.isEmpty {
            conditions.append("(LOCATE(?, \(label)) > 0 OR LOCATE(?, CAST(\(id) AS CHAR)) > 0)")
            parameters += [.init(string: query), .init(string: query)]
        }
        if let cursor {
            guard cursor.utf8.count <= 2_048, let bytes = Data(base64Encoded: cursor),
                  let parsed = try? JSONDecoder().decode(Cursor.self, from: bytes),
                  parsed.field == dimension.field, parsed.query == query else { throw MySQLReadFailure.invalidPlan }
            conditions.append("\(id) > CAST(? AS UNSIGNED)")
            parameters.append(.init(string: String(parsed.after)))
        }
        let predicate = conditions.isEmpty ? "" : "WHERE \(conditions.joined(separator: " AND "))"
        sql = """
            \(FixtureSQL.select) DISTINCT \(id), \(label)
            FROM \(FixtureSQL.view)
            \(predicate)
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
            nextCursor = try JSONEncoder().encode(Cursor(field: dimension.field, query: query, after: after)).base64EncodedString()
        }
        return MemberPage(members: members, nextCursor: nextCursor)
    }
}
