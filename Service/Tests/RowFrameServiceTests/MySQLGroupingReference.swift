//
//  MySQLGroupingReference.swift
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
import MySQLKit
import XCTest
@testable import RowFrameService

extension GroupingFixture {
    struct ReferenceCell: Hashable {
        let row: [PivotResult.Member]
        let column: [PivotResult.Member]
        let values: [String?]
    }

    func reference(_ shape: Shape, on connection: MySQLConnection) async throws -> Set<ReferenceCell> {
        // Issue direct SQL for each prefix independently of the service planner.
        // Cast before decoding so the comparison includes exact decimal text and NULL.
        var cells: Set<ReferenceCell> = []
        for rowDepth in 0...shape.rows.count {
            for columnDepth in 0...shape.columns.count {
                let rows = Array(shape.rows.prefix(rowDepth))
                let columns = Array(shape.columns.prefix(columnDepth))
                let dimensions = rows + columns
                let aliases = dimensions.indices.map { "dimension_\($0)" }
                let grouped = zip(dimensions, aliases).map { field, alias in "BINARY \(field) AS \(alias)" }
                let measures = ["SUM(amount)", "COUNT(*)", "AVG(amount)", "COUNT(DISTINCT customer)"]
                let projection = grouped + measures.enumerated().map { "CAST(\($1) AS CHAR) AS value_\($0)" }
                let grouping = aliases.isEmpty ? "" : " GROUP BY " + aliases.joined(separator: ", ")
                let statement = """
                    SELECT \(projection.joined(separator: ", ")) FROM samples WHERE sample = \(shape.sample)\(grouping)
                    """
                let results = try await connection.simpleQuery(statement).get()
                for result in results {
                    let members = zip(dimensions, aliases).map { field, alias in
                        let label = result.column(alias)?.string
                        return PivotResult.Member(fieldId: field, memberId: label.map { "text." + encoded($0) }, label: label ?? "NULL")
                    }
                    let cell = ReferenceCell(row: Array(members.prefix(rowDepth)), column: Array(members.dropFirst(rowDepth)),
                                             values: measures.indices.map { result.column("value_\($0)")?.string })
                    XCTAssertTrue(cells.insert(cell).inserted, "Duplicate SQL group")
                }
            }
        }
        return cells
    }

    func assertMatches(_ reading: Reading, _ expected: Set<ReferenceCell>, shape: Shape) throws {
        let (result, counts) = reading
        let expectedRows = Set(expected.map(\.row)).union([[]])
        let expectedColumns = Set(expected.map(\.column)).union([[]])
        XCTAssertEqual(counts.groups, expected.count, shape.name)
        XCTAssertEqual(counts.rowPaths, expectedRows.count, shape.name)
        XCTAssertEqual(counts.columnPaths, expectedColumns.count, shape.name)
        XCTAssertEqual(counts.logicalCells, expectedRows.count * expectedColumns.count * Self.measures.count, shape.name)
        XCTAssertEqual(result.measures.map(\.valueType), [.decimal, .integer, .decimal, .integer], shape.name)

        let nested = shape.rows.count > 1 || shape.columns.count > 1
        XCTAssertEqual(result.hierarchy != nil, nested, shape.name)
        var observed: Set<ReferenceCell> = []
        func add(_ row: [PivotResult.Member], _ column: [PivotResult.Member], _ values: [PivotResult.Value?]) {
            for (value, measure) in zip(values, result.measures) {
                if let value { XCTAssertEqual(value.type, measure.valueType, shape.name) }
            }
            XCTAssertTrue(observed.insert(.init(row: row, column: column, values: values.map { $0?.value })).inserted,
                          "Duplicate pivot group in \(shape.name)")
        }
        for cell in result.cells {
            add(result.rows[cell.row].members, result.columns[cell.column].members, cell.values)
        }
        for total in result.totals {
            let row = total.row.map { result.rows[$0].members } ?? []
            let column = total.column.map { result.columns[$0].members } ?? []
            XCTAssertEqual(total.rowLevel, row.count, shape.name)
            XCTAssertEqual(total.columnLevel, column.count, shape.name)
            add(row, column, total.values)
        }
        if let hierarchy = result.hierarchy {
            let rows = try assertPaths(hierarchy.rowPaths, detail: result.rows, expected: expectedRows)
            let columns = try assertPaths(hierarchy.columnPaths, detail: result.columns, expected: expectedColumns)
            for subtotal in hierarchy.subtotals {
                let row = try XCTUnwrap(rows[subtotal.rowKey])
                let column = try XCTUnwrap(columns[subtotal.columnKey])
                XCTAssertEqual(subtotal.rowLevel, row.count, shape.name)
                XCTAssertEqual(subtotal.columnLevel, column.count, shape.name)
                add(row, column, subtotal.values)
            }
        }
        XCTAssertEqual(observed.count, expected.count, shape.name)
        XCTAssertTrue(observed == expected, """
            Exact SQL cells differ in \(shape.name).
            Missing sample \(Array(expected.subtracting(observed).prefix(2)))
            Unexpected sample \(Array(observed.subtracting(expected).prefix(2)))
            """)
    }

    private func assertPaths(
        _ paths: [PivotResult.Hierarchy.Path], detail: [PivotResult.Axis], expected: Set<[PivotResult.Member]>
    ) throws -> [String: [PivotResult.Member]] {
        XCTAssertEqual(paths.count, expected.count)
        XCTAssertEqual(Set(paths.map(\.members)), expected)
        XCTAssertEqual(paths.compactMap(\.detailIndex).sorted(), Array(detail.indices))
        var byKey: [String: [PivotResult.Member]] = [:]
        for path in paths {
            let identities = path.members.map { member -> [Any] in [member.fieldId, member.memberId as Any? ?? NSNull()] }
            let serialized = try JSONSerialization.data(withJSONObject: identities, options: .withoutEscapingSlashes)
            XCTAssertEqual(path.key, encoded(String(decoding: serialized, as: UTF8.self)))
            XCTAssertEqual(path.level, path.members.count)
            XCTAssertNil(byKey.updateValue(path.members, forKey: path.key))
            if let index = path.detailIndex {
                XCTAssertTrue(detail.indices.contains(index))
                if detail.indices.contains(index) { XCTAssertEqual(detail[index].members, path.members) }
            }
        }
        return byKey
    }

    private func encoded(_ value: String) -> String {
        Data(value.utf8).base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}
