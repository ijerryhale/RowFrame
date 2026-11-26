import Foundation
import MySQLKit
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

struct MySQLFixtureDatabase {
    private let source: MySQLConnectionSource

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
        source = MySQLConnectionSource(configuration: MySQLConfiguration(
            hostname: host,
            port: Int(port),
            username: "rowframe_query",
            password: password,
            database: "rowframe_fixture",
            tlsConfiguration: tls
        ))
    }

    func verify(on eventLoop: any EventLoop, logger: Logger) async throws -> MySQLFixtureReading {
        let connection = try await source.makeConnection(logger: logger, on: eventLoop).get()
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
            regionId: unsignedString("region_id", in: total),
            channelId: unsignedString("channel_id", in: total),
            sumLineAmount: decimalString("sum_line_amount", in: total),
            rowCount: unsignedString("row_count", in: total),
            exactLineAmount: decimalString("line_amount", in: line),
            tlsVersion: version,
            tlsCipher: cipher
        )
    }

    private func statusValue(_ name: String, in rows: [MySQLRow]) -> String? {
        let value = rows.first { $0.column("Variable_name")?.string == name }?.column("Value")?.string
        return value == "" ? nil : value
    }

    private func unsignedString(_ name: String, in row: MySQLRow) throws -> String {
        guard let number = row.column(name)?.uint64 else {
            throw StartupError("Invalid unsigned MySQL value in \(name).")
        }
        return String(number)
    }

    private func decimalString(_ name: String, in row: MySQLRow) throws -> String {
        // MySQL encodes DECIMAL as length-prefixed text even in prepared result rows.
        guard let column = row.column(name), column.type == .newdecimal || column.type == .decimal,
              let bytes = column.buffer, bytes.readableBytes > 0,
              let amount = bytes.getString(at: bytes.readerIndex, length: bytes.readableBytes) else {
            throw StartupError("Invalid exact MySQL decimal in \(name).")
        }
        return amount
    }
}
