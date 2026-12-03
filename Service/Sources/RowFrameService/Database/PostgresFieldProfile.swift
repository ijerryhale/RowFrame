//
//  PostgresFieldProfile.swift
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

struct PostgresFieldProfile: Sendable {
    static let statementMilliseconds = 1_000
    private let statement: PostgresQuery
    private let fields: [FieldDefinition]

    init(ids: [String], dataset: AuthorizedDataset, bindings: [FieldID: PostgresPivotField], scope: PostgresPivotScope) throws {
        guard (1...8).contains(ids.count), Set(ids).count == ids.count else { throw FieldProfileResponse.invalidFields }
        let catalog = Dictionary(uniqueKeysWithValues: dataset.catalog.fields.map { ($0.id.rawValue, $0) })
        let fields = try ids.map { id in
            guard let field = catalog[id], !field.allowedPlacements.isDisjoint(with: [.rows, .columns]),
                  let binding = bindings[field.id] else { throw FieldProfileResponse.invalidFields }
            return (field: field, binding: binding)
        }
        self.fields = fields.map(\.field)
        let source = PostgresReadSource(dataset: dataset, columns: scope.columns + fields.flatMap { $0.binding.columns })
        let selection = fields.enumerated().map { "\($1.binding.groupKey) AS field_\($0)" }
        let counts = fields.indices.map { index in
            let column = "field_\(index)"
            return "(count(DISTINCT \(column)) + (count(*) FILTER (WHERE \(column) IS NULL) > 0)::integer)"
        }
        let sample = """
            sample_rows AS MATERIALIZED (
                SELECT \(selection.joined(separator: ", ")) FROM \(source.from)\(scope.whereClause)
                LIMIT \(FieldProfileResponse.rowBudget)
            )
            """
        statement = .init(unsafeSQL: """
            \(source.with([sample]))
            SELECT count(*), pg_catalog.jsonb_build_array(\(counts.joined(separator: ", ")))::text, \(source.valid)
            FROM sample_rows
            """, binds: scope.bindings)
    }

    func read(using connection: PostgresConnection) async throws -> FieldProfileResponse {
        let rows = try await connection.query(statement, logger: LocalPostgres.driverLogger).collect()
        guard rows.count == 1, let row = rows.first else { throw DatasetReadFailure.invalidPlan }
        let (size, json, valid) = try row.decode((Int64, String, Bool).self)
        guard valid else { throw DatasetReadFailure.joinFanOut }
        let counts = try JSONDecoder().decode([Int].self, from: Data(json.utf8))
        guard (0...FieldProfileResponse.rowBudget).contains(Int(size)), counts.count == fields.count,
              counts.allSatisfy({ (0...Int(size)).contains($0) }) else { throw DatasetReadFailure.invalidPlan }
        let results = zip(fields, counts).map { field, count in
            FieldProfileResponse.Field(fieldId: field.id.rawValue, sampledDistinctCount: count,
                                       estimatedColumns: field.allowedPlacements.contains(.columns) ? count : nil)
        }
        return .available(sampleSize: Int(size), fields: results, detailColumnLimit: PivotResultAssembly.maxAxisPaths - 1)
    }
}
