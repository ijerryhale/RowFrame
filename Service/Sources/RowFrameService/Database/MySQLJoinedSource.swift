//
//  MySQLJoinedSource.swift
//  RowFrame
//
//  Copyright (c) 2026 Jerry Hale.
//
//  This file is part of RowFrame and is licensed under the GNU Affero
//  General Public License, version 3 only. See LICENSE for the full text.
//
//  SPDX-License-Identifier: AGPL-3.0-only
//

import MySQLKit
import RowFrameCore
import Vapor

struct CuratedJoin: Content {
    struct Field: Content {
        let column: String
        let label: String
    }

    let pathId: String
    let joinType: JoinApproval.JoinType
    let fields: [Field]
}

struct AttachedJoin: Sendable {
    struct Field: Sendable {
        let id: FieldID
        let column: String
        let alias: String
    }

    let approval: JoinApproval
    let missing: String
    let fields: [Field]

    var id: String { approval.candidate.id }
    var target: MySQLCatalogDiscovery.SourceName { approval.candidate.path.target }
}

struct MySQLJoinedSource: Sendable {
    static let unmatched = "unmatched"
    static let nullMember = "null"
    static let valuePrefix = "value."
    private static let validAlias = "rf_join_valid"

    let from: String
    let ctes: [String]

    var hasJoins: Bool { !ctes.isEmpty }
    var valid: String { "(SELECT \(Self.validAlias) FROM rf_join_guard)" }
    var validationColumn: String { "\(valid) AS \(Self.validAlias)" }

    init(dataset: AuthorizedDataset, columns: Set<String>) {
        let paths = dataset.published.joinPaths
        let base = MySQLCatalogView(schema: dataset.source.name.schema, view: dataset.source.name.name)
        guard !paths.isEmpty else {
            from = base.sql
            ctes = []
            return
        }
        let generated = Set(paths.flatMap { [$0.missing] + $0.fields.map(\.alias) })
        let quote = MySQLCatalogView.quote
        var projection = columns.subtracting(generated).sorted().map { "rf_base.\(quote($0))" }
        var joins: [String] = []
        var checks: [String] = []
        var tables: [String] = []
        for (index, path) in paths.enumerated() {
            let relation = "rf_target_\(index)"
            let view = MySQLCatalogView(schema: path.target.schema, view: path.target.name)
            let pairs = path.approval.candidate.path.pairs
            let keyColumns = pairs.map { quote($0.targetColumn) }
            let keys = keyColumns.enumerated().map { "\($1) AS key_\($0)" }
            let exported = path.fields.enumerated().filter { columns.contains($0.element.alias) }
            let values = exported.map { "\(quote($0.element.column)) AS value_\($0.offset)" }
            var targetSource = view.sql
            var targetProjection = keys + values
            var matchKeys = keyColumns
            if path.approval.candidate.evidence.method == .viewScan {
                // Materialize view expressions before both projecting and counting the keys.
                targetSource = "\(relation)_values"
                targetProjection = ["*"]
                matchKeys = keyColumns.indices.map { "key_\($0)" }
                tables.append("""
                    \(targetSource) AS (
                        SELECT \((keys + values).joined(separator: ", ")) FROM \(view.sql)
                        LIMIT 18446744073709551615
                    )
                    """)
            }
            let nonNull = matchKeys.map { "\($0) IS NOT NULL" }.joined(separator: " AND ")
            // The window prevents merging. The duplicate check and join both read this materialized snapshot.
            let counter = "COUNT(*) OVER (PARTITION BY \(matchKeys.joined(separator: ", "))) AS key_matches"
            tables.append("""
                \(relation) AS (
                    SELECT \((targetProjection + [counter]).joined(separator: ", "))
                    FROM \(targetSource) WHERE \(nonNull)
                )
                """)
            checks.append("NOT EXISTS (SELECT 1 FROM \(relation) WHERE key_matches > 1)")
            let predicates = pairs.enumerated().map { "rf_base.\(quote($1.baseColumn)) = \(relation).key_\($0)" }
            let kind = path.approval.preserveUnmatched ? "LEFT" : "INNER"
            joins.append("\(kind) JOIN \(relation) ON \(predicates.joined(separator: " AND "))")
            projection += exported.map { "\(relation).value_\($0.offset) AS \(quote($0.element.alias))" }
            if columns.contains(path.missing) {
                projection.append("(\(relation).key_0 IS NULL) AS \(quote(path.missing))")
            }
        }
        if projection.isEmpty { projection = ["1 AS scope_marker"] }
        from = "rf_joined_rows"
        ctes = tables + [
            "rf_join_guard AS (SELECT \(checks.joined(separator: " AND ")) AS \(Self.validAlias))",
            """
            rf_joined_rows AS (
                SELECT \(projection.joined(separator: ", ")) FROM \(base.sql) AS rf_base
                \(joins.joined(separator: "\n"))
                WHERE (SELECT \(Self.validAlias) FROM rf_join_guard)
            )
            """,
        ]
    }

    func with(_ following: [String] = []) -> String {
        let all = ctes + following
        return all.isEmpty ? "" : "WITH " + all.joined(separator: ",\n") + "\n"
    }

    func validate(_ row: MySQLRow?) throws {
        guard hasJoins, let row else { return }
        guard let valid = row.column(Self.validAlias)?.int else { throw DatasetReadFailure.invalidPlan }
        guard valid == 1 else { throw DatasetReadFailure.joinFanOut }
    }

    static func display(_ column: String) -> String {
        "CAST(\(MySQLCatalogView.quote(column)) AS CHAR CHARACTER SET utf8mb4)"
    }

    static func key(column: String, missing: String) -> String {
        """
        CASE WHEN \(MySQLCatalogView.quote(missing)) THEN '\(unmatched)'
             WHEN \(MySQLCatalogView.quote(column)) IS NULL THEN '\(nullMember)'
             ELSE CONCAT('\(valuePrefix)', \(display(column))) END
        """
    }

    static func label(column: String, missing: String) -> String {
        "CASE WHEN \(MySQLCatalogView.quote(missing)) THEN 'Unmatched' ELSE COALESCE(\(display(column)), 'NULL') END"
    }
}
