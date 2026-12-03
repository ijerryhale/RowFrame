//
//  PostgresJoinCatalog.swift
//  RowFrame
//
//  Copyright (c) 2026 Jerry Hale.
//
//  This file is part of RowFrame and is licensed under the GNU Affero
//  General Public License, version 3 only. See LICENSE for the full text.
//
//  SPDX-License-Identifier: AGPL-3.0-only
//

import PostgresNIO
import Vapor

struct PostgresJoinCatalog: Sendable {
    struct Key: Encodable, Sendable {
        let id: Int64
        let name: String
        let primary: Bool
        let columns: [String]
    }

    struct ForeignKey: Encodable, Sendable {
        let id: Int64
        let name: String
        let path: JoinPath
    }

    let source: PostgresCatalogDiscovery.Source
    let keys: [Key]
    let foreignKeys: [ForeignKey]

    private static let logger = LocalPostgres.driverLogger
    private static let keyLimit = 64
    private static let tooLarge = APIProblem(.unprocessableEntity, code: "catalog_too_large",
        message: "This source exceeds the join catalog key limit.")

    static func read(_ source: PostgresCatalogDiscovery.Source, foreignKeys: Bool, using connection: PostgresConnection)
        async throws -> Self {
        guard source.candidate.kind == .table else { return .init(source: source, keys: [], foreignKeys: []) }
        let keys = try await uniqueKeys(for: source.relation, using: connection)
        let references = foreignKeys ? try await readForeignKeys(for: source.relation, using: connection) : []
        return .init(source: source, keys: keys, foreignKeys: references)
    }

    private static func uniqueKeys(for relation: Int64, using connection: PostgresConnection) async throws -> [Key] {
        let rows = try await connection.query("""
            SELECT i.indexrelid::bigint, idx.relname::text, i.indisprimary,
                   pg_catalog.array_agg(a.attname::text ORDER BY k.position)
            FROM pg_catalog.pg_index AS i
            JOIN pg_catalog.pg_class AS idx ON idx.oid = i.indexrelid
            JOIN pg_catalog.pg_class AS base ON base.oid = i.indrelid
            JOIN pg_catalog.pg_am AS am ON am.oid = idx.relam AND am.amname = 'btree'
            CROSS JOIN LATERAL ROWS FROM (pg_catalog.unnest(i.indkey::smallint[]),
                pg_catalog.unnest(i.indclass::oid[]), pg_catalog.unnest(i.indcollation::oid[]))
                WITH ORDINALITY AS k(attnum, opclass, collation_oid, position)
            JOIN pg_catalog.pg_attribute AS a ON a.attrelid = i.indrelid AND a.attnum = k.attnum
            JOIN pg_catalog.pg_opclass AS op ON op.oid = k.opclass AND op.opcdefault AND op.opcmethod = am.oid
            WHERE i.indrelid = (\(relation)::bigint)::pg_catalog.oid
              AND i.indisunique AND i.indisvalid AND i.indisready AND i.indislive AND i.indimmediate
              AND NOT i.indisexclusion AND i.indpred IS NULL AND i.indexprs IS NULL
              AND i.indnkeyatts BETWEEN 1 AND 16 AND k.position <= i.indnkeyatts
              AND a.attnum > 0 AND NOT a.attisdropped AND a.attcollation = k.collation_oid
              AND op.opcnamespace = 'pg_catalog'::pg_catalog.regnamespace
              AND pg_catalog.has_column_privilege(a.attrelid, a.attnum, 'SELECT')
              AND (base.relkind = 'p' OR NOT EXISTS (
                  SELECT 1 FROM pg_catalog.pg_inherits AS child WHERE child.inhparent = base.oid
              ))
            GROUP BY i.indexrelid, idx.relname, i.indisprimary, i.indnkeyatts
            HAVING pg_catalog.count(*) = i.indnkeyatts
            ORDER BY i.indisprimary DESC, idx.relname::text COLLATE pg_catalog."C", i.indexrelid
            LIMIT \(Int64(keyLimit + 1))
            """, logger: logger).collect()
        guard rows.count <= keyLimit else { throw tooLarge }
        return try rows.map {
            let (id, name, primary, columns) = try $0.decode((Int64, String, Bool, [String]).self)
            return Key(id: id, name: name, primary: primary, columns: columns)
        }
    }

    private static func readForeignKeys(for relation: Int64, using connection: PostgresConnection) async throws -> [ForeignKey] {
        let rows = try await connection.query("""
            SELECT f.oid::bigint, f.conname::text, n.nspname::text, target.relname::text,
                   pg_catalog.array_agg(base_column.attname::text ORDER BY k.position),
                   pg_catalog.array_agg(target_column.attname::text ORDER BY k.position)
            FROM pg_catalog.pg_constraint AS f
            JOIN pg_catalog.pg_class AS target ON target.oid = f.confrelid
            JOIN pg_catalog.pg_namespace AS n ON n.oid = target.relnamespace
            CROSS JOIN LATERAL ROWS FROM (pg_catalog.unnest(f.conkey), pg_catalog.unnest(f.confkey))
                WITH ORDINALITY AS k(base_attnum, target_attnum, position)
            JOIN pg_catalog.pg_attribute AS base_column ON base_column.attrelid = f.conrelid AND base_column.attnum = k.base_attnum
            JOIN pg_catalog.pg_attribute AS target_column ON target_column.attrelid = target.oid AND target_column.attnum = k.target_attnum
            WHERE f.conrelid = (\(relation)::bigint)::pg_catalog.oid AND f.contype = 'f'
              AND f.convalidated AND f.conenforced AND NOT f.conperiod AND pg_catalog.cardinality(f.conkey) BETWEEN 1 AND 16
              AND pg_catalog.has_schema_privilege(n.oid, 'USAGE')
              AND pg_catalog.has_column_privilege(f.conrelid, k.base_attnum, 'SELECT')
              AND pg_catalog.has_column_privilege(f.confrelid, k.target_attnum, 'SELECT')
            GROUP BY f.oid, n.nspname, target.relname
            HAVING pg_catalog.count(*) = pg_catalog.cardinality(f.conkey)
            ORDER BY f.conname::text COLLATE pg_catalog."C", f.oid
            LIMIT \(Int64(keyLimit + 1))
            """, logger: logger).collect()
        guard rows.count <= keyLimit else { throw tooLarge }
        return try rows.map {
            let (id, name, schema, target, baseColumns, targetColumns) =
                try $0.decode((Int64, String, String, String, [String], [String]).self)
            let pairs = zip(baseColumns, targetColumns).map { JoinPath.Pair(baseColumn: $0, targetColumn: $1) }
            return ForeignKey(id: id, name: name, path: .init(target: .init(schema: schema, name: target), pairs: pairs))
        }
    }
}
