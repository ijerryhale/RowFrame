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

import MySQLKit
import RowFrameCore
import Vapor

struct FieldProfileResponse: Content {
    enum Status: String, Codable, Sendable { case available, unavailable }
    enum Reason: String, Codable, Sendable { case timeout, busy, sourceUnavailable }

    struct Field: Content {
        let fieldId: String
        let sampledDistinctCount: Int
        let estimatedColumns: Int?
    }

    let status: Status
    let rowBudget: Int
    let sampleSize: Int?
    let detailColumnLimit: Int?
    let fields: [Field]?
    let reason: Reason?

    static func available(sampleSize: Int, fields: [Field]) -> Self {
        .init(status: .available, rowBudget: MySQLFieldProfile.rowBudget, sampleSize: sampleSize,
              detailColumnLimit: MySQLPivotSQL.maxAxisPaths - 1, fields: fields, reason: nil)
    }

    static func unavailable(_ reason: Reason) -> Self {
        .init(status: .unavailable, rowBudget: MySQLFieldProfile.rowBudget, sampleSize: nil,
              detailColumnLimit: nil, fields: nil, reason: reason)
    }
}

struct MySQLFieldProfile: Sendable {
    static let rowBudget = 1_000
    static let maxFields = 8
    static let statementMilliseconds = 1_000

    static let invalidFields = APIProblem(.unprocessableEntity, code: "invalid_profile_fields",
        message: "Choose up to eight distinct fields that can be placed on an axis.")

    let sql: String
    let binds: [MySQLData]
    let permissions: PivotPermissions
    private let fields: [FieldDefinition]
    private let joined: MySQLJoinedSource

    init(ids: [String], dataset: AuthorizedDataset, scope: MySQLPivotSQL.Predicates) throws {
        guard (1...Self.maxFields).contains(ids.count), Set(ids).count == ids.count else { throw Self.invalidFields }
        permissions = dataset.permissions
        fields = try ids.map { id in
            guard let field = dataset.catalog.fields.first(where: { $0.id.rawValue == id }),
                  !field.allowedPlacements.isDisjoint(with: [.rows, .columns]) else { throw Self.invalidFields }
            return field
        }
        let bindings = try fields.map { field in
            guard let binding = dataset.published.fields[field.id] else { throw Self.invalidFields }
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
              (0...Self.rowBudget).contains(size) else { throw MySQLReadFailure.invalidPlan }
        let results = try fields.enumerated().map { index, field in
            guard let count = row.column("distinct_\(index)")?.int, (0...size).contains(count) else {
                throw MySQLReadFailure.invalidPlan
            }
            return FieldProfileResponse.Field(fieldId: field.id.rawValue, sampledDistinctCount: count,
                                              estimatedColumns: field.allowedPlacements.contains(.columns) ? count : nil)
        }
        return .available(sampleSize: size, fields: results)
    }
}
