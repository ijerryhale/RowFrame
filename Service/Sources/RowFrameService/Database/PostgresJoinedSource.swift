//
//  PostgresJoinedSource.swift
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

struct PostgresJoinedSource: Sendable {
    let ctes: [String]
    let from = "rf_joined_rows"
    let valid = "(SELECT valid FROM rf_join_guard)"

    init(base: DatasetSourceName, paths: [AttachedJoin], columns: [String]) {
        let generated = Set(paths.flatMap { [$0.missing] + $0.fields.map(\.alias) })
        var projection = columns.filter { !generated.contains($0) }.map { "rf_base.\(Self.quote($0))" }
        var relations: [String] = []
        var joins: [String] = []
        var checks: [String] = []
        for (index, path) in paths.enumerated() {
            let relation = "rf_target_\(index)"
            let pairs = path.approval.candidate.path.pairs
            let exported = path.fields.enumerated().filter { columns.contains($0.element.alias) }
            let values = exported.map { "\(Self.quote($0.element.column)) AS value_\($0.offset)" }
            // The same evaluated keys drive both the duplicate check and the join, including keys from views.
            let keys = Self.keyValues(target: path.target, columns: pairs.map(\.targetColumn), values: values)
            relations.append("\(relation) AS MATERIALIZED (\(keys.select))")
            checks.append("NOT EXISTS (\(Self.duplicateKeys(relation: relation, columns: keys.aliases)))")
            let predicates = pairs.enumerated().map {
                "rf_base.\(Self.quote($1.baseColumn)) OPERATOR(pg_catalog.=) \(relation).key_\($0)"
            }
            let join = path.approval.preserveUnmatched ? "LEFT" : "INNER"
            joins.append("\(join) JOIN \(relation) ON \(predicates.joined(separator: " AND "))")
            projection += exported.map { "\(relation).value_\($0.offset) AS \(Self.quote($0.element.alias))" }
            if columns.contains(path.missing) {
                projection.append("(\(relation).key_0 IS NULL) AS \(Self.quote(path.missing))")
            }
        }
        if projection.isEmpty { projection = ["1 AS scope_marker"] }
        ctes = relations + [
            "rf_join_guard AS (SELECT \(checks.joined(separator: " AND ")) AS valid)",
            """
            rf_joined_rows AS (
                SELECT \(projection.joined(separator: ", ")) FROM \(Self.qualified(base)) AS rf_base
                \(joins.joined(separator: "\n"))
                WHERE (SELECT valid FROM rf_join_guard)
            )
            """,
        ]
    }

    static func keyValues(target: DatasetSourceName, columns: [String], values: [String] = []) -> (select: String, aliases: [String]) {
        let aliases = columns.indices.map { "key_\($0)" }
        let keys = zip(columns, aliases).map { "\(quote($0)) AS \($1)" }
        return ("SELECT \((keys + values).joined(separator: ", ")) FROM \(qualified(target))", aliases)
    }

    static func duplicateKeys(relation: String, columns: [String]) -> String {
        let nonNull = columns.map { "\($0) IS NOT NULL" }.joined(separator: " AND ")
        return """
            SELECT 1 FROM \(relation) WHERE \(nonNull)
            GROUP BY \(columns.joined(separator: ", ")) HAVING count(*) > 1 LIMIT 1
            """
    }

    static func qualified(_ source: DatasetSourceName) -> String {
        "\(quote(source.schema)).\(quote(source.name))"
    }

    static func quote(_ identifier: String) -> String {
        "\"" + identifier.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
}

struct PostgresReadSource {
    let from: String
    let valid: String
    private let ctes: [String]

    init(dataset: AuthorizedDataset, columns: [String]) {
        let paths = dataset.published.joinPaths
        if paths.isEmpty {
            from = PostgresJoinedSource.qualified(dataset.source.name)
            valid = "TRUE"
            ctes = []
        } else {
            let joined = PostgresJoinedSource(base: dataset.source.name, paths: paths, columns: Self.uniqueColumns(columns))
            from = joined.from
            valid = joined.valid
            ctes = joined.ctes
        }
    }

    func with(_ extraCTEs: [String]) -> String {
        "WITH \((ctes + extraCTEs).joined(separator: ",\n"))"
    }

    static func uniqueColumns(_ columns: [String]) -> [String] {
        // PostgreSQL can distinguish identifiers whose UTF-8 forms Swift treats as canonically equivalent.
        var seen: Set<Data> = []
        return columns.filter { seen.insert(Data($0.utf8)).inserted }
    }
}
