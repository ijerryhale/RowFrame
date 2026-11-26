import Foundation
import MySQLKit
import NIOCore
import NIOSSL
import Vapor

struct MySQLFixtureReading: Encodable, Sendable {
    let regionId: String
    let channelId: String
    let sumLineAmount: String
    let rowCount: String
    let exactLineAmount: String
    let tlsVersion: String
    let tlsCipher: String
}

struct MySQLFixtureDatabase: Sendable {
    private let configuration: MySQLConfiguration

    init() throws {
        let host = Environment.get("ROWFRAME_MYSQL_HOST") ?? "127.0.0.1"
        let portText = Environment.get("ROWFRAME_MYSQL_PORT") ?? "3306"
        guard let port = UInt16(portText), port > 0 else {
            throw StartupError("ROWFRAME_MYSQL_PORT must be a valid TCP port.")
        }
        let passwordPath = Environment.get("ROWFRAME_MYSQL_QUERY_PASSWORD_FILE") ?? ".mysql/query-password"
        let password = try String(contentsOfFile: passwordPath, encoding: .utf8).trimmingCharacters(in: .newlines)
        guard !password.isEmpty else { throw StartupError("The MySQL query password file is empty.") }

        let caPath = Environment.get("ROWFRAME_MYSQL_CA") ?? ".mysql/tls/ca.pem"
        let anchors = try NIOSSLCertificate.fromPEMFile(caPath)
        guard !anchors.isEmpty else { throw StartupError("The MySQL CA file contains no certificates.") }
        var tls = TLSConfiguration.makeClientConfiguration()
        tls.minimumTLSVersion = .tlsv12
        tls.certificateVerification = .fullVerification
        tls.trustRoots = .certificates(anchors)
        configuration = MySQLConfiguration(
            hostname: host,
            port: Int(port),
            username: "rowframe_query",
            password: password,
            database: "rowframe_fixture",
            tlsConfiguration: tls
        )
    }

    func verify(on eventLoop: any EventLoop, logger: Logger) async throws -> MySQLFixtureReading {
        let connection = try await open(on: eventLoop, logger: logger)
        do {
            let reading = try await readFixture(using: connection)
            try await connection.close().get()
            return reading
        } catch {
            _ = try? await connection.close().get()
            throw error
        }
    }

    private func readFixture(using connection: MySQLConnection) async throws -> MySQLFixtureReading {
        let status = try await connection.simpleQuery("""
            SHOW SESSION STATUS WHERE Variable_name IN ('Ssl_version', 'Ssl_cipher')
            """).get()
        guard let version = statusValue("Ssl_version", in: status),
              let cipher = statusValue("Ssl_cipher", in: status) else {
            throw StartupError("MySQL did not report an active TLS session.")
        }

        let totals = try await connection.query("""
            SELECT /*+ MAX_EXECUTION_TIME(2000) */ region_id, channel_id,
                   SUM(line_amount) AS sum_line_amount, COUNT(*) AS row_count
            FROM rowframe_fixture.approved_order_lines
            WHERE region_id = ? AND channel_id = ?
            GROUP BY region_id, channel_id
            LIMIT 1
            """, [.init(int: 9_007_199_254_740_993), .init(int: 12)]).get()
        let exact = try await connection.query("""
            SELECT /*+ MAX_EXECUTION_TIME(2000) */ line_amount
            FROM rowframe_fixture.approved_order_lines
            WHERE order_line_id = ?
            LIMIT 1
            """, [.init(int: 3)]).get()
        guard let total = totals.first, let line = exact.first else {
            throw StartupError("Expected order lines are missing from the approved MySQL view.")
        }

        return try MySQLFixtureReading(
            regionId: total.exactUnsigned("region_id"),
            channelId: total.exactUnsigned("channel_id"),
            sumLineAmount: total.exactDecimal("sum_line_amount"),
            rowCount: total.exactUnsigned("row_count"),
            exactLineAmount: line.exactDecimal("line_amount"),
            tlsVersion: version,
            tlsCipher: cipher
        )
    }

    private func statusValue(_ name: String, in rows: [MySQLRow]) -> String? {
        let value = rows.first { $0.column("Variable_name")?.string == name }?.column("Value")?.string
        return value == "" ? nil : value
    }

    func read(_ plan: MySQLPivotPlan, on eventLoop: any EventLoop, logger: Logger, control: MySQLReadControl) async throws -> PivotResult {
        let rows = try await query(plan.sql, binds: plan.binds, on: eventLoop, logger: logger, control: control)
        return try plan.result(from: rows)
    }

    func search(_ plan: MySQLMemberSearch, on eventLoop: any EventLoop, logger: Logger) async throws -> MemberPage {
        let rows = try await query(plan.sql, binds: plan.binds, on: eventLoop, logger: logger, control: MySQLReadControl())
        return try plan.page(from: rows)
    }

    private func query(
        _ sql: String, binds: [MySQLData], on eventLoop: any EventLoop, logger: Logger, control: MySQLReadControl
    ) async throws -> [MySQLRow] {
        try await control.check()
        let connection = try await open(on: eventLoop, logger: logger)
        do {
            let ids = try await connection.simpleQuery("SELECT CONNECTION_ID() AS connection_id").get()
            guard let id = ids.first?.column("connection_id")?.uint64 else { throw MySQLReadFailure.invalidPlan }
            try await control.install { await interrupt(connection, id: id, logger: logger) }
            _ = try await connection.simpleQuery("SET SESSION max_execution_time = 2000, SESSION lock_wait_timeout = 2").get()
            try await control.check()
            let rows = try await connection.query(sql, binds).get()
            await control.finish()
            try await connection.close().get()
            return rows
        } catch {
            await control.finish()
            _ = try? await connection.close().get()
            if case MySQLError.server(let packet) = error,
               packet.errorCode == .QUERY_TIMEOUT || packet.errorCode == .LOCK_WAIT_TIMEOUT {
                throw MySQLReadFailure.timedOut
            }
            throw error
        }
    }

    private func open(on loop: any EventLoop, logger: Logger) async throws -> MySQLConnection {
        try await loop.flatSubmit {
            let completed = NIOLoopBoundBox(false, eventLoop: loop)
            let result = loop.makePromise(of: MySQLConnection.self)
            let timeout = loop.scheduleTask(in: .seconds(2)) {
                completed.value = true
                result.fail(MySQLReadFailure.timedOut)
            }
            MySQLConnectionSource(configuration: configuration).makeConnection(logger: logger, on: loop).whenComplete { outcome in
                if completed.value {
                    if case .success(let lateConnection) = outcome {
                        lateConnection.close().whenComplete { _ in }
                    }
                    return
                }
                completed.value = true
                timeout.cancel()
                result.completeWith(outcome)
            }
            return result.futureResult
        }.get()
    }

    private func interrupt(_ work: MySQLConnection, id: UInt64, logger: Logger) async {
        // Keep the connection open until MySQLNIO handles the interruption and closes its prepared statement.
        // The ID comes only from CONNECTION_ID() on the live work connection.
        do {
            let control = try await open(on: work.eventLoop, logger: logger)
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
