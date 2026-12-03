//
//  PostgresReportStore.swift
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
import NIOCore
import PostgresNIO
import Vapor

struct PostgresReportStore: ReportStore {
    private let postgres: LocalPostgres

    init() throws {
        let portText = Environment.get("ROWFRAME_POSTGRES_REPORT_STORE_PORT") ?? "5432"
        guard let port = UInt16(portText), port > 0 else {
            throw StartupError("ROWFRAME_POSTGRES_REPORT_STORE_PORT must be a valid TCP port.")
        }
        guard let host = Environment.get("ROWFRAME_POSTGRES_REPORT_STORE_HOST"), !host.isEmpty,
              let ip = Environment.get("ROWFRAME_POSTGRES_REPORT_STORE_ADDRESS"),
              let address = try? SocketAddress(ipAddress: ip, port: Int(port)) else {
            throw StartupError("Set ROWFRAME_POSTGRES_REPORT_STORE_HOST and a numeric ROWFRAME_POSTGRES_REPORT_STORE_ADDRESS.")
        }
        guard let caPath = Environment.get("ROWFRAME_POSTGRES_REPORT_STORE_CA"),
              let passwordPath = Environment.get("ROWFRAME_POSTGRES_REPORT_STORE_PASSWORD_FILE") else {
            throw StartupError("Set ROWFRAME_POSTGRES_REPORT_STORE_CA and ROWFRAME_POSTGRES_REPORT_STORE_PASSWORD_FILE.")
        }
        guard let password = try? String(contentsOfFile: passwordPath, encoding: .utf8)
            .trimmingCharacters(in: .newlines), !password.isEmpty else {
            throw StartupError("Could not read the PostgreSQL report-store password file.")
        }
        do {
            postgres = try LocalPostgres(hostname: host, address: address, username: ReportStoreConfiguration.username,
                                         database: "rowframe_reports", password: password, caPath: caPath)
        } catch {
            throw StartupError("Could not configure the PostgreSQL report-store TLS endpoint. Check its address and CA file.")
        }
    }

    private static let columns = """
        id, name, dataset_id, pg_catalog.to_char(updated_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"'), definition::text
        """
    private static let nextUpdatedAt = "GREATEST(pg_catalog.clock_timestamp(), updated_at + interval '1 microsecond')"

    func list(owner: ReportOwner, on loop: any EventLoop) async throws -> [SavedReport] {
        try await postgres.withReadOnlyTransaction(on: loop) { connection in
            let rows = try await connection.reportingRows("""
                SELECT \(unescaped: Self.columns) FROM rowframe_reports.saved_reports
                WHERE workspace_id = \(owner.workspaceID) AND owner_issuer = \(owner.issuer) AND owner_id = \(owner.subject)
                ORDER BY updated_at DESC, id
                """)
            return rows.compactMap { try? Self.report($0) }
        }
    }

    func find(id: String, owner: ReportOwner, on loop: any EventLoop) async throws -> SavedReport {
        let key = try Self.reportID(id)
        return try await postgres.withReadOnlyTransaction(on: loop) { connection in
            let rows = try await connection.reportingRows("""
                SELECT \(unescaped: Self.columns) FROM rowframe_reports.saved_reports
                WHERE id = \(key) AND workspace_id = \(owner.workspaceID)
                    AND owner_issuer = \(owner.issuer) AND owner_id = \(owner.subject)
                """)
            guard let row = rows.first else { throw ReportStoreError.notFound }
            return try Self.report(row)
        }
    }

    func create(_ input: SaveReportRequest, owner: ReportOwner, on loop: any EventLoop) async throws -> SavedReport {
        let json = try Self.encode(input.definition)
        return try await write("""
            INSERT INTO rowframe_reports.saved_reports (id, workspace_id, owner_issuer, owner_id, dataset_id, name, definition, updated_at)
            VALUES (\(UUID()), \(owner.workspaceID), \(owner.issuer), \(owner.subject), \(input.definition.pivot.datasetId),
                \(input.name), \(json)::text::json, pg_catalog.clock_timestamp())
            RETURNING \(unescaped: Self.columns)
            """, on: loop)
    }

    func update(_ input: SaveReportRequest, replacing current: SavedReport, owner: ReportOwner,
                on loop: any EventLoop) async throws -> SavedReport {
        let id = try Self.reportID(current.id)
        let json = try Self.encode(input.definition)
        return try await write("""
            UPDATE rowframe_reports.saved_reports
            SET dataset_id = \(input.definition.pivot.datasetId), name = \(input.name), definition = \(json)::text::json,
                updated_at = \(unescaped: Self.nextUpdatedAt)
            WHERE id = \(id) AND workspace_id = \(owner.workspaceID) AND owner_issuer = \(owner.issuer)
                AND owner_id = \(owner.subject) AND dataset_id = \(current.definition.pivot.datasetId)
                AND updated_at = \(current.updatedAt)::text::timestamptz
            RETURNING \(unescaped: Self.columns)
            """, on: loop)
    }

    func rename(_ current: SavedReport, name: String, owner: ReportOwner, on loop: any EventLoop) async throws -> SavedReport {
        let id = try Self.reportID(current.id)
        return try await write("""
            UPDATE rowframe_reports.saved_reports
            SET name = \(name), updated_at = \(unescaped: Self.nextUpdatedAt)
            WHERE id = \(id) AND workspace_id = \(owner.workspaceID) AND owner_issuer = \(owner.issuer)
                AND owner_id = \(owner.subject) AND dataset_id = \(current.definition.pivot.datasetId)
                AND updated_at = \(current.updatedAt)::text::timestamptz
            RETURNING \(unescaped: Self.columns)
            """, on: loop)
    }

    func duplicate(_ current: SavedReport, name: String, owner: ReportOwner, on loop: any EventLoop) async throws -> SavedReport {
        let id = try Self.reportID(current.id)
        // Lock the matched source revision so the copy serializes with edits and deletes.
        return try await write("""
            INSERT INTO rowframe_reports.saved_reports (id, workspace_id, owner_issuer, owner_id, dataset_id, name, definition, updated_at)
            SELECT \(UUID()), workspace_id, owner_issuer, owner_id, dataset_id, \(name), definition, pg_catalog.clock_timestamp()
            FROM rowframe_reports.saved_reports
            WHERE id = \(id) AND workspace_id = \(owner.workspaceID) AND owner_issuer = \(owner.issuer)
                AND owner_id = \(owner.subject) AND dataset_id = \(current.definition.pivot.datasetId)
                AND updated_at = \(current.updatedAt)::text::timestamptz
            FOR SHARE
            RETURNING \(unescaped: Self.columns)
            """, on: loop)
    }

    func delete(_ current: SavedReport, owner: ReportOwner, on loop: any EventLoop) async throws {
        let id = try Self.reportID(current.id)
        try await postgres.withWriteTransaction(on: loop) { connection in
            let rows = try await connection.reportingRows("""
                DELETE FROM rowframe_reports.saved_reports
                WHERE id = \(id) AND workspace_id = \(owner.workspaceID) AND owner_issuer = \(owner.issuer)
                    AND owner_id = \(owner.subject) AND dataset_id = \(current.definition.pivot.datasetId)
                    AND updated_at = \(current.updatedAt)::text::timestamptz
                RETURNING id
                """)
            guard rows.count == 1 else { throw ReportStoreError.changed }
        }
    }

    private func write(_ query: PostgresQuery, on loop: any EventLoop) async throws -> SavedReport {
        try await postgres.withWriteTransaction(on: loop) { connection in
            let rows = try await connection.reportingRows(query)
            guard let row = rows.first else { throw ReportStoreError.changed }
            return try Self.report(row)
        }
    }

    private static func report(_ row: PostgresRow) throws -> SavedReport {
        let (id, name, dataset, updatedAt, json) = try row.decode((UUID, String, String, String, String).self)
        return try SavedReport(storedID: id.uuidString.lowercased(), name: name, datasetID: dataset, updatedAt: updatedAt, json: json)
    }

    private static func encode(_ definition: ReportDefinition) throws -> String {
        String(decoding: try JSONEncoder().encode(definition), as: UTF8.self)
    }

    private static func reportID(_ id: String) throws -> UUID {
        guard let uuid = UUID(uuidString: id), uuid.uuidString.lowercased() == id else { throw ReportStoreError.notFound }
        return uuid
    }
}
