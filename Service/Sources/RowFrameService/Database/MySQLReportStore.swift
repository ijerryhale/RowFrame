//
//  MySQLReportStore.swift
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

enum ReportStoreError: Error {
    case notFound
    case invalidRecord
    case changed
}

struct ReportOwner: Sendable {
    private let workspaceID: String
    private let issuer: String
    private let subject: String

    init(_ access: WorkspaceAccess) {
        workspaceID = access.workspace.rawValue
        issuer = access.identity.issuer
        subject = access.identity.subject
    }

    fileprivate var bindings: [MySQLData] {
        [.init(string: workspaceID), .init(string: issuer), .init(string: subject)]
    }
}

struct MySQLReportStore: Sendable {
    static let username = "rowframe_report_store"
    private let mysql: LocalMySQL

    init() throws {
        mysql = try LocalMySQL(
            username: Self.username, database: "rowframe_reports",
            passwordKey: "ROWFRAME_MYSQL_REPORT_PASSWORD_FILE", defaultPasswordPath: ".mysql/report-password"
        )
    }

    private static let columns = """
        id, name, dataset_id, DATE_FORMAT(updated_at, '%Y-%m-%dT%H:%i:%s.%fZ') AS updated_at,
        CAST(definition AS CHAR CHARACTER SET utf8mb4) AS definition
        """
    private static let ownerPredicate = "workspace_id = ? AND owner_issuer = ? AND owner_id = ?"
    private static let revisionPredicate = """
        id = ? AND \(ownerPredicate) AND dataset_id = ?
            AND updated_at = STR_TO_DATE(?, '%Y-%m-%dT%H:%i:%s.%fZ')
        """
    private static let nextUpdatedAt = "GREATEST(UTC_TIMESTAMP(6), TIMESTAMPADD(MICROSECOND, 1, updated_at))"

    func list(owner: ReportOwner, on loop: any EventLoop) async throws -> [SavedReport] {
        return try await withConnection(on: loop) { connection in
            let rows = try await connection.query("""
                SELECT \(Self.columns) FROM saved_reports
                WHERE \(Self.ownerPredicate)
                ORDER BY updated_at DESC, id
                """, owner.bindings).get()
            return rows.compactMap { try? Self.report($0) }
        }
    }

    func find(id: String, owner: ReportOwner, on loop: any EventLoop) async throws -> SavedReport {
        try await withConnection(on: loop) { connection in
            try await find(id: id, owner: owner, using: connection)
        }
    }

    func create(_ input: SaveReportRequest, owner: ReportOwner, on loop: any EventLoop) async throws -> SavedReport {
        let id = UUID().uuidString.lowercased()
        return try await write("""
            INSERT INTO saved_reports (id, workspace_id, owner_issuer, owner_id, dataset_id, name, definition, updated_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, UTC_TIMESTAMP(6))
            """, binds: [.init(string: id)] + owner.bindings + [
                .init(string: input.definition.pivot.datasetId),
                .init(string: input.name), try Self.encode(input.definition)
            ], id: id, owner: owner, on: loop)
    }

    func update(
        _ input: SaveReportRequest, replacing current: SavedReport, owner: ReportOwner,
        on loop: any EventLoop
    ) async throws -> SavedReport {
        try await write("""
            UPDATE saved_reports
            SET dataset_id = ?, name = ?, definition = ?,
                updated_at = \(Self.nextUpdatedAt)
            WHERE \(Self.revisionPredicate)
            """, binds: [
                .init(string: input.definition.pivot.datasetId), .init(string: input.name), try Self.encode(input.definition)
            ] + revisionBindings(current, owner: owner), id: current.id, owner: owner, on: loop)
    }

    func rename(_ current: SavedReport, name: String, owner: ReportOwner, on loop: any EventLoop) async throws -> SavedReport {
        try await write("""
            UPDATE saved_reports SET name = ?, updated_at = \(Self.nextUpdatedAt)
            WHERE \(Self.revisionPredicate)
            """, binds: [.init(string: name)] + revisionBindings(current, owner: owner),
            id: current.id, owner: owner, on: loop)
    }

    func duplicate(_ current: SavedReport, name: String, owner: ReportOwner, on loop: any EventLoop) async throws -> SavedReport {
        let id = UUID().uuidString.lowercased()
        return try await write("""
            INSERT INTO saved_reports (id, workspace_id, owner_issuer, owner_id, dataset_id, name, definition, updated_at)
            SELECT ?, workspace_id, owner_issuer, owner_id, dataset_id, ?, definition, UTC_TIMESTAMP(6)
            FROM saved_reports WHERE \(Self.revisionPredicate)
            """, binds: [.init(string: id), .init(string: name)] + revisionBindings(current, owner: owner),
            id: id, owner: owner, on: loop)
    }

    func delete(_ current: SavedReport, owner: ReportOwner, on loop: any EventLoop) async throws {
        try await withConnection(on: loop) { connection in
            try await executeWrite("DELETE FROM saved_reports WHERE \(Self.revisionPredicate)",
                                   binds: revisionBindings(current, owner: owner), using: connection)
        }
    }

    private func revisionBindings(_ report: SavedReport, owner: ReportOwner) -> [MySQLData] {
        [.init(string: report.id)] + owner.bindings + [
            .init(string: report.definition.pivot.datasetId), .init(string: report.updatedAt)
        ]
    }

    private func executeWrite(_ sql: String, binds: [MySQLData], using connection: MySQLConnection) async throws {
        _ = try await connection.query(sql, binds, onMetadata: { metadata in
            guard metadata.affectedRows == 1 else { throw ReportStoreError.changed }
        }).get()
    }

    private func write(
        _ sql: String, binds: [MySQLData], id: String, owner: ReportOwner, on loop: any EventLoop
    ) async throws -> SavedReport {
        try await withConnection(on: loop) { connection in
            _ = try await connection.simpleQuery("START TRANSACTION").get()
            try await executeWrite(sql, binds: binds, using: connection)
            let report = try await find(id: id, owner: owner, using: connection)
            _ = try await connection.simpleQuery("COMMIT").get()
            return report
        }
    }

    private func find(id: String, owner: ReportOwner, using connection: MySQLConnection) async throws -> SavedReport {
        let rows = try await connection.query("""
            SELECT \(Self.columns) FROM saved_reports WHERE id = ? AND \(Self.ownerPredicate)
            """, [.init(string: id)] + owner.bindings).get()
        guard let row = rows.first else { throw ReportStoreError.notFound }
        return try Self.report(row)
    }

    private static func report(_ row: MySQLRow) throws -> SavedReport {
        guard let id = row.column("id")?.string, let name = row.column("name")?.string,
              let dataset = row.column("dataset_id")?.string, let updatedAt = row.column("updated_at")?.string,
              let json = row.column("definition")?.string else {
            throw ReportStoreError.invalidRecord
        }
        let definition = try JSONDecoder().decode(ReportDefinition.self, from: Data(json.utf8))
        guard definition.isSupported, definition.pivot.datasetId == dataset else {
            throw ReportStoreError.invalidRecord
        }
        return SavedReport(id: id, name: name, updatedAt: updatedAt, definition: definition)
    }

    private static func encode(_ definition: ReportDefinition) throws -> MySQLData {
        .init(string: String(decoding: try JSONEncoder().encode(definition), as: UTF8.self))
    }

    private func withConnection<T>(
        on loop: any EventLoop, perform: (MySQLConnection) async throws -> T
    ) async throws -> T {
        let connection = try await mysql.open(on: loop)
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
