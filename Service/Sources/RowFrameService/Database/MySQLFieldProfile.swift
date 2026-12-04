//
//  MySQLFieldProfile.swift
//  RowFrame
//
//  Copyright (c) 2026 Jerry Hale.
//
//  This file is part of RowFrame and is licensed under the GNU Affero
//  General Public License, version 3 only. See LICENSE for the full text.
//
//  SPDX-License-Identifier: AGPL-3.0-only
//

import MySQLNIO
import RowFrameCore
import Vapor

struct MySQLFieldProfile: Sendable {
    static let rowBudget = FieldProfileResponse.rowBudget
    static let maxFields = 8
    static let statementMilliseconds = 1_000

    let sql: String
    let binds: [MySQLData]
    let permissions: PivotPermissions
    private let fields: [FieldDefinition]
    private let joined: MySQLJoinedSource

    init(ids: [String], dataset: AuthorizedDataset, scope: MySQLPivotSQL.Predicates) throws {
        guard (1...Self.maxFields).contains(ids.count), Set(ids).count == ids.count else { throw FieldProfileResponse.invalidFields }
        permissions = dataset.permissions
        fields = try ids.map { id in
            guard let field = dataset.catalog.fields.first(where: { $0.id.rawValue == id }),
                  !field.allowedPlacements.isDisjoint(with: [.rows, .columns]) else { throw FieldProfileResponse.invalidFields }
            return field
        }
        let bindings = try fields.map { field in
            guard let binding = dataset.published.fields[field.id] else { throw FieldProfileResponse.invalidFields }
            return binding
        }
        let columns = bindings.enumerated().map { "\(MySQLPivotSQL.comparisonColumn($1)) AS field_\($0)" }
        let source = MySQLJoinedSource(dataset: dataset, columns: scope.columns.union(bindings.flatMap(\.columns)))
        joined = source
        let check = source.hasJoins ? ", " + source.validationColumn : ""
        let counts = fields.indices.map { index in
            // A real NULL occupies a distinct axis position in the pivot.
            "COUNT(DISTINCT field_\(index)) + COALESCE(MAX(field_\(index) IS NULL), 0) AS distinct_\(index)"
        }
        // LIMIT keeps the derived table from merging into an unbounded aggregate.
        sql = source.with() + """
            SELECT /*+ MAX_EXECUTION_TIME(\(Self.statementMilliseconds)) */ COUNT(*) AS sample_size, \(counts.joined(separator: ", "))\(check)
            FROM (
                SELECT \(columns.joined(separator: ", ")) FROM \(source.from) \(scope.whereClause)
                LIMIT \(Self.rowBudget)
            ) AS sample_rows
            """
        binds = scope.binds
    }

    func result(from rows: [MySQLRow]) throws -> FieldProfileResponse {
        try joined.validate(rows.first)
        guard rows.count == 1, let row = rows.first, let size = row.column("sample_size")?.int,
              (0...Self.rowBudget).contains(size) else { throw DatasetReadFailure.invalidPlan }
        let results = try fields.enumerated().map { index, field in
            guard let count = row.column("distinct_\(index)")?.int, (0...size).contains(count) else {
                throw DatasetReadFailure.invalidPlan
            }
            return FieldProfileResponse.Field(fieldId: field.id.rawValue, sampledDistinctCount: count,
                                              estimatedColumns: field.allowedPlacements.contains(.columns) ? count : nil)
        }
        return .available(sampleSize: size, fields: results, detailColumnLimit: MySQLPivotSQL.maxAxisPaths - 1)
    }
}
