//
//  MySQLGroupingBenchmark.swift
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
import MySQLNIO
import NIOCore
import RowFrameCore
import Vapor
import XCTest
@testable import RowFrameService

final class MySQLGroupingBenchmark: XCTestCase {
    func testGroupingStrategies() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["ROWFRAME_GROUPING_BENCHMARK"] == "1",
                          "Run through the disposable MySQL workflow to benchmark grouping.")
        _ = try XCTUnwrap(ProcessInfo.processInfo.environment["ROWFRAME_MYSQL_TEST_ADMIN_CNF"])
        let benchmark = try GroupingFixture()
        try await benchmark.run()
    }
}

struct GroupingFixture: Sendable {
    enum Strategy: String, CaseIterable {
        case union, transaction
    }

    struct Shape: Sendable {
        let name: String
        let sample: Int
        let rows: [String]
        let columns: [String]
    }

    typealias Reading = (result: PivotResult, counts: PivotDiagnostics.Counts)
    static let schema = "rowframe_grouping"
    static let table = "samples"
    static let snapshotView = "snapshot_samples"
    static let rowLeaf = "row_leaf"
    static let columnLeaf = "column_leaf"
    static let nestedRows = ["row_parent", rowLeaf]
    static let nestedColumns = ["column_parent", columnLeaf]
    static let measures: [(String, MeasureAggregation, DisplayFormat)] = [
        ("sum", .sum(FieldID("amount")), .decimal),
        ("count", .rowCount, .integer),
        ("average", .average(FieldID("amount")), .decimal),
        ("distinct", .distinctCount(FieldID("customer")), .integer),
    ]
    let loop = MultiThreadedEventLoopGroup.singleton.next()
    let logger = Logger(label: "RowFrame.GroupingBenchmark")
    let reader: LocalMySQL
    let writer: LocalMySQL
    let connection: WorkspaceMySQLConnection

    init() throws {
        reader = try LocalMySQL(username: "rowframe_query", database: Self.schema,
                                passwordKey: "ROWFRAME_MYSQL_QUERY_PASSWORD_FILE", defaultPasswordPath: "")
        writer = try LocalMySQL(username: "rowframe_report_store", database: Self.schema,
                                passwordKey: "ROWFRAME_MYSQL_REPORT_PASSWORD_FILE", defaultPasswordPath: "")
        let host = Environment.get("ROWFRAME_MYSQL_HOST") ?? "127.0.0.1"
        let port = try XCTUnwrap(Environment.get("ROWFRAME_MYSQL_PORT").flatMap(Int.init))
        let profile = MySQLConnectionProfile(name: "Grouping benchmark", host: host, port: port, database: Self.schema,
                                             tlsTrust: "fixture", secretRef: "fixture", allowedSchemas: [Self.schema], allowedViews: [])
        connection = try .init(profile: profile, address: SocketAddress(ipAddress: host, port: port), revision: "fixture")
    }

    func plan(_ shape: Shape, source: String = Self.table) throws -> MySQLPivotPlan {
        let dimensions = Self.nestedRows + Self.nestedColumns
        let fieldNames = dimensions + ["sample", "amount", "customer"]
        let fields = fieldNames.map { name in
            let type: ValueType = dimensions.contains(name) ? .text : (name == "amount" ? .decimal : .integer)
            let placements: Set<FieldPlacement> = dimensions.contains(name) ? [.rows, .columns] : [.filters]
            return FieldDefinition(id: FieldID(name), label: name, valueType: type, allowedPlacements: placements)
        }
        let measures = Self.measures.map { id, aggregation, format in
            MeasureDefinition(id: MeasureID(id), label: id, aggregation: aggregation, format: format,
                              unit: "units", validRollups: DatasetBinding.rollups, decimalScale: id == "average" ? 6 : nil)
        }
        let catalog = DatasetDefinition(id: DatasetID("benchmark"), label: "Benchmark", grain: "One input row",
                                        fields: fields, measures: measures)
        var bindings = Dictionary(uniqueKeysWithValues: dimensions.map { (FieldID($0), MySQLFieldBinding.text(column: $0)) })
        bindings[FieldID("sample")] = .integer(column: "sample", unsigned: false)
        bindings[FieldID("amount")] = .decimal(column: "amount", precision: 24, scale: 2)
        bindings[FieldID("customer")] = .integer(column: "customer", unsigned: false)
        let published = DatasetBinding(definition: catalog, revision: "fixture", viewName: source, fields: bindings,
                                       inputs: [:], rowPolicy: .unrestricted, fieldGrants: [.broadAnalyst: Set(bindings.keys)])
        let permissions = PivotPermissions(workspace: "fixture", dataset: catalog.id.rawValue, definitionRevision: "fixture",
                                           sourceRevision: "fixture", role: .broadAnalyst, rows: .all, policyRevision: nil)
        let view = MySQLCatalogView(schema: Self.schema, view: source)
        let queries = MySQLWorkspaceQuery(source: .init(connection: connection, view: view), profiles: WorkspaceConnectionProfiles())
        let dataset = AuthorizedDataset(catalog: catalog, published: published,
                                        source: .init(name: .init(schema: view.schema, name: view.view), queries: queries),
                                        permissions: permissions)
        let definition = PivotDefinition(datasetID: catalog.id, rows: shape.rows.map(FieldID.init), columns: shape.columns.map(FieldID.init),
                                         measures: measures.map(\.id),
                                         filters: [.init(fieldID: FieldID("sample"), predicate: .equals(.integer(String(shape.sample))))])
        return try MySQLPivotPlan(definition, dataset: dataset)
    }

    func read(
        _ strategy: Strategy, plan: MySQLPivotPlan, control: DatasetReadControl = .init(),
        afterBranch: @Sendable (Int) async throws -> Void = { _ in }
    ) async throws -> Reading {
        let database = MySQLFixtureDatabase(mysql: reader, source: .init(schema: Self.schema, view: Self.table))
        switch strategy {
        case .union:
            return try await database.read(plan, on: loop, logger: logger, control: control)
        case .transaction:
            guard case .grouped(let grouping) = plan.execution else {
                return try await database.read(plan, on: loop, logger: logger, control: control)
            }
            let groups = try await database.withReadConnection(on: loop, logger: logger, control: control) { connection in
                try await sql("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ", on: connection)
                try await sql("START TRANSACTION WITH CONSISTENT SNAPSHOT, READ ONLY", on: connection)
                // Closing the connection rolls the transaction back if a statement fails or is cancelled.
                var groups: [MySQLRow] = []
                for (index, branch) in grouping.branches.enumerated() {
                    try await control.check()
                    let remaining = MySQLPivotSQL.maxGroups + 1 - groups.count
                    let statement = grouping.scope + MySQLPivotSQL.select + branch + "\nLIMIT \(remaining)"
                    groups += try await connection.query(statement, grouping.binds).get()
                    if groups.count > MySQLPivotSQL.maxGroups { break }
                    try await afterBranch(index)
                }
                try await control.check()
                try await sql("COMMIT", on: connection)
                return groups
            }
            return try plan.result(from: groups)
        }
    }

    func run() async throws {
        let observer = try await reader.open(on: loop)
        try await withOpenConnection(observer) {
            let version = try await observer.simpleQuery("SELECT VERSION() AS version").get()
            print("Grouping benchmark MySQL \(try XCTUnwrap(version.first?.column("version")?.string))")
            try await sql("SET SESSION div_precision_increment = 4", on: observer)
            let shapes = [
                Shape(name: "single", sample: 1, rows: [Self.rowLeaf], columns: []),
                Shape(name: "nested", sample: 2, rows: Self.nestedRows, columns: Self.nestedColumns),
                Shape(name: "wide", sample: 3, rows: [Self.rowLeaf], columns: [Self.columnLeaf]),
                Shape(name: "sparse", sample: 4, rows: Self.nestedRows, columns: Self.nestedColumns),
            ]
            for shape in shapes {
                try await compare(shape, observer: observer)
            }
            try await verifyBudgets()
            try await verifySnapshot(observer: observer)
            try await verifyInterruption(observer: observer)
        }
    }

    private func compare(_ shape: Shape, observer: MySQLConnection) async throws {
        let plan = try plan(shape)
        let expected = try await reference(shape, on: observer)
        let count = try await observer.simpleQuery("SELECT COUNT(*) AS rows_in_scope FROM samples WHERE sample = \(shape.sample)").get()
        let rows = try XCTUnwrap(count.first?.column("rows_in_scope")?.int)
        var timings: [Strategy: [Double]] = [:]
        var counts: PivotDiagnostics.Counts?
        for iteration in 0..<9 {
            let order: [Strategy] = iteration.isMultiple(of: 2) ? [.union, .transaction] : [.transaction, .union]
            for strategy in order {
                let start = ContinuousClock.now
                let reading = try await read(strategy, plan: plan)
                let elapsed = milliseconds(since: start)
                if iteration >= 2 { timings[strategy, default: []].append(elapsed) }
                try assertMatches(reading, expected, shape: shape)
                counts = reading.counts
            }
        }
        let size = try XCTUnwrap(counts)
        let measurements = Strategy.allCases.map { strategy -> String in
            let sorted = timings[strategy, default: []].sorted()
            return "\(strategy.rawValue)=\(format(sorted[3])) [\(format(sorted[0])), \(format(sorted[6]))]"
        }.joined(separator: " ")
        print("Grouping \(shape.name) rows=\(rows) groups=\(size.groups) rowPaths=\(size.rowPaths) columnPaths=\(size.columnPaths) logicalCells=\(size.logicalCells) milliseconds \(measurements)")
    }

    private func verifyBudgets() async throws {
        let cases: [(Shape, PivotBudgetFailure.Resource, Int, Int)] = [
            (.init(name: "groups", sample: 7, rows: [Self.rowLeaf], columns: [Self.columnLeaf]), .groups, 500, 501),
            (.init(name: "row paths", sample: 5, rows: [Self.rowLeaf], columns: []), .rowPaths, 100, 102),
            (.init(name: "column paths", sample: 5, rows: [], columns: [Self.rowLeaf]), .columnPaths, 100, 102),
            (.init(name: "logical cells", sample: 6, rows: [Self.rowLeaf], columns: [Self.columnLeaf]), .logicalCells, 10_000, 14_884),
        ]
        for (shape, resource, limit, minimum) in cases {
            let plan = try plan(shape)
            for strategy in Strategy.allCases {
                do {
                    _ = try await read(strategy, plan: plan)
                    XCTFail("\(strategy) accepted \(shape.name) over its budget")
                } catch let failure as PivotBudgetFailure {
                    XCTAssertEqual(failure.resource, resource)
                    XCTAssertEqual(failure.phase, .result)
                    XCTAssertEqual(failure.limit, limit)
                    XCTAssertEqual(failure.minimum, minimum)
                }
            }
        }
        print("Grouping both strategies rejected over-budget groups, row paths, column paths, and logical cells.")
    }

    private func verifySnapshot(observer: MySQLConnection) async throws {
        let shape = Shape(name: "snapshot", sample: 8, rows: Self.nestedRows, columns: Self.nestedColumns)
        let original = try await reference(shape, on: observer)
        let change = """
            UPDATE samples SET row_leaf = 'Changed row', column_leaf = 'Changed column', amount = 987.65
            WHERE sample = 8 AND id = 2
            """
        let restore = """
            UPDATE samples SET row_leaf = 'Row 001', column_leaf = 'Column 001', amount = 12345678901234567890.12
            WHERE sample = 8 AND id = 2
            """
        let update = try await writer.open(on: loop)
        try await withOpenConnection(update) {
            let union = try plan(shape, source: Self.snapshotView)
            try await sql("SELECT GET_LOCK('rowframe_rf43_snapshot', 4)", on: update)
            async let inFlight = read(.union, plan: union)
            let blocked = try await waitForRead(state: "User lock", on: observer, source: Self.snapshotView)
            _ = try XCTUnwrap(blocked, "The UNION must be inside a SELECT before the write commits.")
            try await sql(change, on: update)
            try await sql("SELECT RELEASE_LOCK('rowframe_rf43_snapshot')", on: update)
            try await assertMatches(inFlight, original, shape: shape)
            let changed = try await reference(shape, on: observer)
            XCTAssertNotEqual(original, changed)
            try await assertMatches(read(.union, plan: union), changed, shape: shape)
            try await sql(restore, on: update)

            let transaction = try plan(shape)
            let reading = try await read(.transaction, plan: transaction) { index in
                if index == 0 { try await sql(change, on: update) }
            }
            try assertMatches(reading, original, shape: shape)
            try await assertMatches(read(.transaction, plan: transaction), changed, shape: shape)
            try await sql(restore, on: update)
        }
        print("Grouping both strategies returned the original SQL snapshot during a committed write and the updated SQL result on the next read.")
    }

    private func verifyInterruption(observer: MySQLConnection) async throws {
        let plan = try plan(.init(name: "interruption", sample: 1, rows: [Self.rowLeaf], columns: []))
        let locking = try await writer.open(on: loop)
        try await withOpenConnection(locking) {
            try await sql("LOCK TABLES samples WRITE", on: locking)
            for strategy in Strategy.allCases {
                let start = ContinuousClock.now
                do {
                    _ = try await read(strategy, plan: plan)
                    XCTFail("\(strategy) returned while its source was locked")
                } catch DatasetReadFailure.timedOut {
                    let elapsed = milliseconds(since: start)
                    XCTAssertLessThan(elapsed, 6_000)
                    print("Grouping \(strategy.rawValue) blocked read timed out in \(format(elapsed)) ms.")
                }
                let control = DatasetReadControl()
                async let work = read(strategy, plan: plan, control: control)
                let blocked = try await waitForRead(state: "Waiting for table metadata lock", on: observer, source: Self.table)
                let thread = try XCTUnwrap(blocked, "\(strategy) did not reach the locked source")
                let cancel = ContinuousClock.now
                await control.cancel()
                do {
                    _ = try await work
                    XCTFail("\(strategy) returned a result after cancellation")
                } catch MySQLError.server(let packet) where packet.errorCode == .QUERY_INTERRUPTED {
                    let elapsed = milliseconds(since: cancel)
                    XCTAssertLessThan(elapsed, 2_000)
                    let sessions = try await observer.simpleQuery("SHOW FULL PROCESSLIST").get()
                    XCTAssertFalse(sessions.contains { $0.column("Id")?.int == thread && $0.column("Info")?.string != nil })
                    print("Grouping \(strategy.rawValue) cancelled its blocked SELECT in \(format(elapsed)) ms while the lock was held.")
                }
            }
            try await sql("UNLOCK TABLES", on: locking)
        }
        for strategy in Strategy.allCases {
            let recovered = try await read(strategy, plan: plan)
            XCTAssertEqual(recovered.counts.groups, 13)
        }
    }

    private func waitForRead(state: String, on observer: MySQLConnection, source: String) async throws -> Int? {
        let deadline = ContinuousClock.now.advanced(by: .seconds(1))
        repeat {
            let sessions = try await observer.simpleQuery("SHOW FULL PROCESSLIST").get()
            if let session = sessions.first(where: {
                $0.column("State")?.string == state && $0.column("Info")?.string?.contains("`rowframe_grouping`.`\(source)`") == true
            }) {
                return session.column("Id")?.int
            }
            try await Task.sleep(for: .milliseconds(10))
        } while ContinuousClock.now < deadline
        return nil
    }

    func sql(_ statement: String, on connection: MySQLConnection) async throws {
        _ = try await connection.simpleQuery(statement).get()
    }

    private func withOpenConnection(_ connection: MySQLConnection, _ run: () async throws -> Void) async throws {
        do {
            try await run()
        } catch {
            _ = try? await connection.close().get()
            throw error
        }
        try await connection.close().get()
    }

    private func milliseconds(since start: ContinuousClock.Instant) -> Double {
        let elapsed = start.duration(to: .now).components
        return Double(elapsed.seconds) * 1_000 + Double(elapsed.attoseconds) / 1e15
    }

    private func format(_ milliseconds: Double) -> String {
        String(format: "%.2f", milliseconds)
    }
}
