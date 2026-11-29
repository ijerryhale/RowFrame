//
//  MySQLFixtureDatabase.swift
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
import NIOCore
import Vapor

struct MySQLFixtureReading: Encodable, Sendable {
    let customerNumber: String
    let productLineId: String
    let sumLineAmount: String
    let rowCount: String
    let exactLineAmount: String
    let tlsVersion: String
    let tlsCipher: String
}

struct MySQLConnectionReading: Content {
    let tlsVersion: String
    let tlsCipher: String
}

struct MySQLFixtureDatabase: Sendable {
    let mysql: LocalMySQL
    let source: MySQLCatalogView

    func test(_ datasets: [DatasetBinding], schema: String, on eventLoop: any EventLoop) async throws -> MySQLConnectionReading {
        try await mysql.withMetadataConnection(on: eventLoop) { connection in
            let tls = try await mysql.tlsStatus(using: connection)
            for dataset in datasets {
                let view = dataset.view(in: schema)
                let columns = Set(dataset.fields.values.flatMap(\.columns)).sorted()
                    .map(MySQLCatalogView.quote).joined(separator: ", ")
                _ = try await connection.query("""
                    SELECT /*+ MAX_EXECUTION_TIME(2000) */ \(columns) FROM \(view.sql) LIMIT 1
                    """).get()
            }
            return tls
        }
    }

    func verify(on eventLoop: any EventLoop) async throws -> MySQLFixtureReading {
        try await mysql.withMetadataConnection(on: eventLoop, readFixture(using:))
    }

    private func readFixture(using connection: MySQLConnection) async throws -> MySQLFixtureReading {
        let tls = try await mysql.tlsStatus(using: connection)
        let totals = try await connection.query("""
            SELECT /*+ MAX_EXECUTION_TIME(2000) */ customer_number, product_line_id,
                   SUM(line_amount) AS sum_line_amount, COUNT(*) AS row_count
            FROM \(source.sql)
            WHERE customer_number = ? AND product_line_id = ?
            GROUP BY customer_number, product_line_id
            LIMIT 1
            """, [.init(int: 124), .init(int: 12)]).get()
        let exact = try await connection.query("""
            SELECT /*+ MAX_EXECUTION_TIME(2000) */ line_amount
            FROM \(source.sql)
            WHERE order_number = ? AND product_code = ?
            LIMIT 1
            """, [.init(int: 10001), .init(string: "CAMP_TENT_2")]).get()
        guard let total = totals.first, let line = exact.first else {
            throw StartupError("Expected sales fixture records are missing from the approved MySQL view.")
        }

        return try MySQLFixtureReading(
            customerNumber: total.exactUnsigned("customer_number"),
            productLineId: total.exactUnsigned("product_line_id"),
            sumLineAmount: total.exactDecimal("sum_line_amount"),
            rowCount: total.exactUnsigned("row_count"),
            exactLineAmount: line.exactDecimal("line_amount"),
            tlsVersion: tls.tlsVersion,
            tlsCipher: tls.tlsCipher
        )
    }

    func read(_ plan: MySQLPivotPlan, on eventLoop: any EventLoop, logger: Logger, control: MySQLReadControl) async throws
        -> (result: PivotResult, counts: PivotDiagnostics.Counts) {
        switch plan.execution {
        case .grouped(let grouping):
            let rows = try await query(grouping.union, binds: grouping.binds, on: eventLoop, logger: logger, control: control)
            return try plan.result(from: rows)
        case .overBudget(let failure):
            throw failure
        }
    }

    func search(_ plan: MySQLMemberSearch, on eventLoop: any EventLoop, logger: Logger, control: MySQLReadControl) async throws -> MemberPage {
        let rows = try await query(plan.sql, binds: plan.binds, on: eventLoop, logger: logger, control: control)
        return try plan.page(from: rows)
    }

    func profile(_ plan: MySQLFieldProfile, on eventLoop: any EventLoop, logger: Logger, control: MySQLReadControl) async throws -> FieldProfileResponse {
        let rows = try await query(plan.sql, binds: plan.binds, on: eventLoop, logger: logger, control: control,
                                   statementMilliseconds: MySQLFieldProfile.statementMilliseconds)
        return try plan.result(from: rows)
    }

    private func query(
        _ sql: String, binds: [MySQLData], on eventLoop: any EventLoop, logger: Logger, control: MySQLReadControl,
        statementMilliseconds: Int = MySQLPivotSQL.statementTimeMilliseconds
    ) async throws -> [MySQLRow] {
        try await withReadConnection(on: eventLoop, logger: logger, control: control, statementMilliseconds: statementMilliseconds) { connection in
            try await connection.query(sql, binds).get()
        }
    }

    func withReadConnection<T>(
        on eventLoop: any EventLoop, logger: Logger, control: MySQLReadControl,
        statementMilliseconds: Int = MySQLPivotSQL.statementTimeMilliseconds,
        _ read: (MySQLConnection) async throws -> T
    ) async throws -> T {
        try await control.check()
        let connection = try await mysql.open(on: eventLoop)
        do {
            let ids = try await connection.simpleQuery("SELECT CONNECTION_ID() AS connection_id").get()
            guard let id = ids.first?.column("connection_id")?.uint64 else { throw MySQLReadFailure.invalidPlan }
            try await control.install { await interrupt(connection, id: id, logger: logger) }
            let lockSeconds = (statementMilliseconds + 999) / 1000
            _ = try await connection.simpleQuery(
                "SET SESSION max_execution_time = \(statementMilliseconds), SESSION lock_wait_timeout = \(lockSeconds), SESSION div_precision_increment = 4"
            ).get()
            try await control.check()
            let result = try await read(connection)
            await control.finish()
            try await connection.close().get()
            return result
        } catch {
            await control.finish()
            _ = try? await connection.close().get()
            if case MySQLError.server(let packet) = error {
                switch packet.errorCode {
                case .QUERY_TIMEOUT, .LOCK_WAIT_TIMEOUT:
                    throw MySQLReadFailure.timedOut
                case .BAD_FIELD_ERROR, .NO_SUCH_TABLE, .TABLEACCESS_DENIED_ERROR, .COLUMNACCESS_DENIED_ERROR, .VIEW_INVALID:
                    throw MySQLReadFailure.sourceChanged
                default:
                    break
                }
            }
            throw error
        }
    }

    private func interrupt(_ work: MySQLConnection, id: UInt64, logger: Logger) async {
        // Keep the connection open until MySQLNIO handles the interruption and closes its prepared statement.
        // The ID comes only from CONNECTION_ID() on the live work connection.
        do {
            let control = try await mysql.open(on: work.eventLoop)
            let timeout = control.eventLoop.scheduleTask(in: .seconds(1)) { control.close().whenComplete { _ in } }
            if !work.isClosed {
                do {
                    _ = try await control.simpleQuery("KILL QUERY \(id)").get()
                } catch {
                    logger.notice("MySQL interruption could not be confirmed. The statement timeout remains active.")
                }
            }
            timeout.cancel()
            _ = try? await control.close().get()
        } catch {
            logger.notice("MySQL interruption could not connect. The statement timeout remains active.")
        }
    }
}

extension MySQLRow {
    func exactInteger(_ name: String) throws -> String {
        guard let field = column(name) else { throw MySQLReadFailure.invalidPlan }
        if field.isUnsigned { return try exactUnsigned(name) }
        guard let value = field.int64 else { throw MySQLReadFailure.invalidPlan }
        return String(value)
    }

    func exactUnsigned(_ name: String) throws -> String {
        guard let number = column(name)?.uint64 else {
            throw StartupError("Invalid unsigned MySQL value in \(name).")
        }
        return String(number)
    }

    func exactDecimal(_ name: String) throws -> String {
        // MySQL encodes DECIMAL as length-prefixed text even in prepared result rows.
        guard let column = column(name), column.type == .newdecimal || column.type == .decimal,
              let bytes = column.buffer, bytes.readableBytes > 0,
              let amount = bytes.getString(at: bytes.readerIndex, length: bytes.readableBytes) else {
            throw StartupError("Invalid exact MySQL decimal in \(name).")
        }
        return amount
    }
}

actor MySQLReadControl {
    private var cancelled = false
    private var interrupt: (@Sendable () async -> Void)?
    private var interruption: Task<Void, Never>?

    func check() throws {
        if cancelled { throw CancellationError() }
    }

    func install(_ interrupt: @escaping @Sendable () async -> Void) throws {
        try check()
        self.interrupt = interrupt
    }

    func cancel() {
        cancelled = true
        if let interrupt, interruption == nil {
            interruption = Task { await interrupt() }
        }
    }

    func finish() async {
        interrupt = nil
        await interruption?.value
    }
}
