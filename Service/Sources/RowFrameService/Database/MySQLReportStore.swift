import Foundation
import MySQLKit
import NIOCore
import Vapor

enum ReportStoreError: Error {
    case notFound
    case invalidRecord
}

struct MySQLReportStore: Sendable {
    private let mysql: LocalMySQL

    init() throws {
        mysql = try LocalMySQL(
            username: "rowframe_report_store", database: "rowframe_reports",
            passwordKey: "ROWFRAME_MYSQL_REPORT_PASSWORD_FILE", defaultPasswordPath: ".mysql/report-password"
        )
    }

    private static let summaryColumns = """
        id, name, dataset_id, DATE_FORMAT(updated_at, '%Y-%m-%dT%H:%i:%s.%fZ') AS updated_at
        """

    func list(owner: String, dataset: String, on loop: any EventLoop, logger: Logger) async throws -> [ReportList.Summary] {
        try await withConnection(on: loop, logger: logger) { connection in
            let rows = try await connection.query("""
                SELECT \(Self.summaryColumns) FROM saved_reports
                WHERE owner_id = ? AND dataset_id = ? ORDER BY updated_at DESC, id
                """, [.init(string: owner), .init(string: dataset)]).get()
            return try rows.map(Self.summary)
        }
    }

    func find(id: String, owner: String, on loop: any EventLoop, logger: Logger) async throws -> SavedReport {
        try await withConnection(on: loop, logger: logger) { connection in
            try await find(id: id, owner: owner, using: connection)
        }
    }

    func create(_ input: SaveReportRequest, owner: String, on loop: any EventLoop, logger: Logger) async throws -> SavedReport {
        let id = UUID().uuidString.lowercased()
        return try await write("""
            INSERT INTO saved_reports (id, owner_id, dataset_id, name, definition, updated_at)
            VALUES (?, ?, ?, ?, ?, UTC_TIMESTAMP(6))
            """, binds: [
                .init(string: id), .init(string: owner), .init(string: input.definition.pivot.datasetId),
                .init(string: input.name), try Self.encode(input.definition)
            ], id: id, owner: owner, on: loop, logger: logger)
    }

    func update(
        _ input: SaveReportRequest, replacing current: SavedReport, owner: String,
        on loop: any EventLoop, logger: Logger
    ) async throws -> SavedReport {
        try await write("""
            UPDATE saved_reports
            SET dataset_id = ?, name = ?, definition = ?,
                updated_at = GREATEST(UTC_TIMESTAMP(6), TIMESTAMPADD(MICROSECOND, 1, updated_at))
            WHERE id = ? AND owner_id = ? AND dataset_id = ?
            """, binds: [
                .init(string: input.definition.pivot.datasetId), .init(string: input.name), try Self.encode(input.definition),
                .init(string: current.id), .init(string: owner), .init(string: current.definition.pivot.datasetId)
            ], id: current.id, owner: owner, on: loop, logger: logger)
    }

    private func write(
        _ sql: String, binds: [MySQLData], id: String, owner: String, on loop: any EventLoop, logger: Logger
    ) async throws -> SavedReport {
        try await withConnection(on: loop, logger: logger) { connection in
            _ = try await connection.simpleQuery("START TRANSACTION").get()
            _ = try await connection.query(sql, binds, onMetadata: { metadata in
                guard metadata.affectedRows == 1 else { throw ReportStoreError.notFound }
            }).get()
            let report = try await find(id: id, owner: owner, using: connection)
            _ = try await connection.simpleQuery("COMMIT").get()
            return report
        }
    }

    private func find(id: String, owner: String, using connection: MySQLConnection) async throws -> SavedReport {
        let rows = try await connection.query("""
            SELECT \(Self.summaryColumns), CAST(definition AS CHAR CHARACTER SET utf8mb4) AS definition
            FROM saved_reports WHERE id = ? AND owner_id = ?
            """, [.init(string: id), .init(string: owner)]).get()
        guard let row = rows.first else { throw ReportStoreError.notFound }
        let summary = try Self.summary(row)
        guard let json = row.column("definition")?.string else { throw ReportStoreError.invalidRecord }
        let definition = try JSONDecoder().decode(ReportDefinition.self, from: Data(json.utf8))
        guard definition.formatVersion == 1, definition.pivot.datasetId == summary.datasetId else {
            throw ReportStoreError.invalidRecord
        }
        return SavedReport(id: summary.id, name: summary.name, updatedAt: summary.updatedAt, definition: definition)
    }

    private static func summary(_ row: MySQLRow) throws -> ReportList.Summary {
        guard let id = row.column("id")?.string, let name = row.column("name")?.string,
              let dataset = row.column("dataset_id")?.string, let updatedAt = row.column("updated_at")?.string else {
            throw ReportStoreError.invalidRecord
        }
        return .init(id: id, name: name, datasetId: dataset, updatedAt: updatedAt)
    }

    private static func encode(_ definition: ReportDefinition) throws -> MySQLData {
        .init(string: String(decoding: try JSONEncoder().encode(definition), as: UTF8.self))
    }

    private func withConnection<T>(
        on loop: any EventLoop, logger: Logger, perform: (MySQLConnection) async throws -> T
    ) async throws -> T {
        let connection = try await mysql.open(on: loop, logger: logger)
        let timeout = loop.scheduleTask(in: .seconds(6)) { connection.close().whenComplete { _ in } }
        defer { timeout.cancel() }
        do {
            _ = try await connection.simpleQuery("""
                SET SESSION max_execution_time = 2000, SESSION lock_wait_timeout = 2, SESSION innodb_lock_wait_timeout = 2
                """).get()
            let value = try await perform(connection)
            _ = try? await connection.close().get()
            return value
        } catch {
            // Closing rolls back an unfinished write transaction.
            _ = try? await connection.close().get()
            throw error
        }
    }
}
