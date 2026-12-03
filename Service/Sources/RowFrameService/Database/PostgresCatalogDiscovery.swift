//
//  PostgresCatalogDiscovery.swift
//  RowFrame
//
//  Copyright (c) 2026 Jerry Hale.
//
//  This file is part of RowFrame and is licensed under the GNU Affero
//  General Public License, version 3 only. See LICENSE for the full text.
//
//  SPDX-License-Identifier: AGPL-3.0-only
//

import Crypto
import Foundation
import NIOCore
import PostgresNIO
import RowFrameCore
import Vapor

struct PostgresCatalogDiscovery: Sendable {
    struct Column: Sendable {
        let metadata: DatasetSourceColumn
        let valueType: ValueType?
        let builtin: String?
        let collation: Int64
    }

    struct Source: Sendable {
        let candidate: DatasetCatalogCandidate
        let relation: Int64
        let columns: [Column]
    }

    struct Page: Sendable {
        let candidates: [DatasetCatalogCandidate]
        let nextCursor: String?
    }

    private static let pageSize = 50
    private static let columnLimit = 256
    private static let logger = LocalPostgres.driverLogger
    private static let unavailable = APIProblem(.serviceUnavailable, code: "database_unavailable",
                                                message: "The workspace PostgreSQL connection is unavailable.")
    private static let timedOut = APIProblem(.gatewayTimeout, code: "catalog_timeout",
                                            message: "PostgreSQL could not read the source metadata in time. Try again.")
    private static let columnLimitExceeded = APIProblem(.unprocessableEntity, code: "catalog_too_large",
                                                        message: "This source exceeds the PostgreSQL catalog limit of 256 readable columns.")
    private static let cursorKey = SymmetricKey(size: .bits256)
    static let invalidCursor = APIProblem(.badRequest, code: "invalid_catalog_request",
                                         message: "Use the cursor from the preceding dataset page on the active connection.")

    // Both catalog queries join pg_class as c and pg_namespace as n.
    static let readableRelation = """
        c.relkind IN ('r', 'p', 'v') AND c.relpersistence <> 't'
        AND n.nspname <> 'information_schema' AND pg_catalog.left(n.nspname::text, 3) <> 'pg_'
        AND pg_catalog.has_schema_privilege(n.oid, 'USAGE')
        AND EXISTS (
            SELECT 1 FROM pg_catalog.pg_attribute AS a WHERE a.attrelid = c.oid
              AND a.attnum > 0 AND NOT a.attisdropped
              AND pg_catalog.has_column_privilege(a.attrelid, a.attnum, 'SELECT')
        )
        """

    let active: WorkspacePostgresConnection
    let profiles: WorkspaceConnectionProfiles
    let workspace: WorkspaceID

    func list(cursor: String?, excluding: DatasetSourceName?, on loop: any EventLoop) async throws -> Page {
        let after: DatasetSourceName?
        if let cursor {
            guard let name = decodeCursor(cursor) else { throw Self.invalidCursor }
            after = name
        } else {
            after = nil
        }
        return try await readCatalog(on: loop) { connection in
            let query = sources(after: after, excluding: excluding, limit: Self.pageSize + 1)
            let rows = try await connection.query(query, logger: Self.logger).collect()
            let candidates = try rows.prefix(Self.pageSize).map { try Self.candidate($0).0 }
            let next = rows.count > Self.pageSize
                ? candidates.last.map { encodeCursor($0.name) } : nil
            return Page(candidates: candidates, nextCursor: next)
        }
    }

    func read(_ name: DatasetSourceName, excluding: DatasetSourceName?, on loop: any EventLoop) async throws -> Source {
        try await readCatalog(on: loop) { connection in
            try await read(name, excluding: excluding, using: connection)
        }
    }

    func read(_ name: DatasetSourceName, excluding: DatasetSourceName?, using connection: PostgresConnection) async throws -> Source {
        let rows = try await connection.query(sources(exact: name, excluding: excluding, limit: 1), logger: Self.logger).collect()
        guard let row = rows.first else { throw WorkspaceDatasets.sourceUnavailable }
        let (candidate, relation) = try Self.candidate(row)
        let columnRows = try await connection.query("""
            SELECT a.attname::text, pg_catalog.left(pg_catalog.format_type(a.atttypid, a.atttypmod), 256),
                   NOT (a.attnotnull OR (t.typtype = 'd' AND t.typnotnull)), a.attnum,
                   pg_catalog.left(pg_catalog.col_description(a.attrelid, a.attnum), 512),
                   CASE WHEN t.typnamespace = 'pg_catalog'::pg_catalog.regnamespace THEN t.typname::text END,
                   a.attcollation::bigint
            FROM pg_catalog.pg_attribute AS a
            JOIN pg_catalog.pg_type AS t ON t.oid = a.atttypid
            WHERE a.attrelid = (\(relation)::bigint)::pg_catalog.oid AND a.attnum > 0 AND NOT a.attisdropped
              AND pg_catalog.has_column_privilege(a.attrelid, a.attnum, 'SELECT')
            ORDER BY a.attnum LIMIT \(Int64(Self.columnLimit + 1))
            """, logger: Self.logger).collect()
        guard !columnRows.isEmpty else { throw WorkspaceDatasets.sourceUnavailable }
        guard columnRows.count <= Self.columnLimit else { throw Self.columnLimitExceeded }
        let columns = try columnRows.map { row in
            let (name, type, nullable, position, description, builtin, collation) =
                try row.decode((String, String, Bool, Int16, String?, String?, Int64).self)
            let metadata = DatasetSourceColumn(name: name, dataType: type, nullable: nullable, position: Int(position),
                                               description: description)
            return Column(metadata: metadata, valueType: Self.valueType(builtin), builtin: builtin, collation: collation)
        }
        return Source(candidate: candidate, relation: relation, columns: columns)
    }

    func requireCurrent() throws {
        guard let activation = try? profiles.activeActivation(for: workspace), case .postgresql(let profile) = activation.profile,
              let current = try? profiles.postgresConnection(profile, for: workspace, activation: activation.activation),
              current.workRevision == active.workRevision else {
            throw APIProblem(.conflict, code: "profile_changed", message: "The workspace connection changed. Reload and try again.")
        }
    }

    func readCatalog<Result: Sendable>(
        on loop: any EventLoop, _ read: (PostgresConnection) async throws -> Result
    ) async throws -> Result {
        do {
            let result = try await active.database.withReadOnlyTransaction(on: loop) { connection in
                _ = try await connection.query("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ", logger: Self.logger).collect()
                return try await read(connection)
            }
            try requireCurrent()
            return result
        } catch let problem as APIProblem {
            throw problem
        } catch let error as PSQLError {
            switch error.serverInfo?[.sqlState] {
            case "57014", "55P03": throw Self.timedOut
            case "42P01", "42703", "42501": throw WorkspaceDatasets.sourceUnavailable
            default: throw Self.unavailable
            }
        } catch let error as ChannelError {
            if case .connectTimeout = error { throw Self.timedOut }
            throw Self.unavailable
        } catch {
            throw Self.unavailable
        }
    }

    private func sources(
        exact: DatasetSourceName? = nil, after: DatasetSourceName? = nil, excluding: DatasetSourceName?, limit: Int
    ) -> PostgresQuery {
        let profile = active.profile
        return """
            WITH approved_views AS (
                SELECT * FROM ROWS FROM (pg_catalog.unnest(\(profile.allowedViews.map(\.schema))::text[]),
                                         pg_catalog.unnest(\(profile.allowedViews.map(\.view))::text[])) AS v(schema_name, source_name)
            ), targets AS (
                SELECT c.oid, n.nspname::text COLLATE pg_catalog."C" AS schema_name,
                       c.relname::text COLLATE pg_catalog."C" AS source_name, c.relkind
                FROM pg_catalog.pg_class AS c
                JOIN pg_catalog.pg_namespace AS n ON n.oid = c.relnamespace
                WHERE \(unescaped: Self.readableRelation)
            ), bounds AS (
                SELECT \(exact?.schema)::text AS exact_schema, \(exact?.name)::text AS exact_name,
                       \(after?.schema)::text AS after_schema, \(after?.name)::text AS after_name,
                       \(excluding?.schema)::text AS excluded_schema, \(excluding?.name)::text AS excluded_name
            )
            SELECT t.schema_name, t.source_name, t.relkind::text,
                   pg_catalog.left(pg_catalog.obj_description(t.oid, 'pg_class'), 512), t.oid::bigint
            FROM targets AS t CROSS JOIN bounds AS b
            WHERE (t.schema_name = ANY(\(profile.allowedSchemas)::text[]) OR (
                t.relkind = 'v' AND EXISTS (SELECT 1 FROM approved_views AS v
                    WHERE t.schema_name = v.schema_name AND t.source_name = v.source_name)
            ))
              AND (b.exact_schema IS NULL OR (t.schema_name, t.source_name) = (b.exact_schema, b.exact_name))
              AND (b.after_schema IS NULL OR (t.schema_name, t.source_name) > (b.after_schema, b.after_name))
              AND (b.excluded_schema IS NULL OR (t.schema_name, t.source_name) <> (b.excluded_schema, b.excluded_name))
            ORDER BY t.schema_name, t.source_name LIMIT \(Int64(limit))
            """
    }

    private static func candidate(_ row: PostgresRow) throws -> (DatasetCatalogCandidate, Int64) {
        let (schema, name, relationKind, description, relation) = try row.decode((String, String, String, String?, Int64).self)
        let kind: DatasetSourceKind = relationKind == "v" ? .view : .table
        return (.init(name: .init(schema: schema, name: name), kind: kind, description: description), relation)
    }

    private static func valueType(_ builtin: String?) -> ValueType? {
        switch builtin {
        case "int2", "int4", "int8": .integer
        case "numeric": .decimal
        case "text", "varchar", "bpchar": .text
        case "date": .date
        case "bool": .boolean
        default: nil
        }
    }

    private func cursorContext(_ anchor: String) -> Data {
        Data("\(workspace.rawValue).\(active.workRevision).\(anchor)".utf8)
    }

    private func encodeCursor(_ name: DatasetSourceName) -> String {
        let anchor = ["postgres-page", DiscoveredDatasetID.encode(name.schema), DiscoveredDatasetID.encode(name.name)]
            .joined(separator: ".")
        let tag = HMAC<SHA256>.authenticationCode(for: cursorContext(anchor), using: Self.cursorKey)
        return "\(anchor).\(DiscoveredDatasetID.encode(Data(tag)))"
    }

    private func decodeCursor(_ value: String) -> DatasetSourceName? {
        guard value.utf8.count <= 240 else { return nil }
        let parts = value.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 4, parts[0] == "postgres-page",
              let tag = DiscoveredDatasetID.decodeBytes(parts[3]),
              HMAC<SHA256>.isValidAuthenticationCode(tag, authenticating: cursorContext(parts.prefix(3).joined(separator: ".")),
                                                    using: Self.cursorKey) else { return nil }
        return PostgresDatasetID.name(schema: parts[1], relation: parts[2])
    }
}
