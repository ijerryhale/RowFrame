//
//  MySQLCatalogDiscovery.swift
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
import MySQLKit
import NIOCore
import Vapor

struct MySQLCatalogDiscovery: Sendable {
    struct SourceName: Content, Hashable {
        let schema: String
        let name: String

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.schema.utf8.elementsEqual(rhs.schema.utf8) && lhs.name.utf8.elementsEqual(rhs.name.utf8)
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(Data(schema.utf8))
            hasher.combine(Data(name.utf8))
        }
    }

    struct Source: Content {
        enum Kind: String, Codable, Sendable { case table, view }
        enum KeyEvidence: String, Codable, Sendable { case available, partial, unavailable }

        let schema: String
        let name: String
        let kind: Kind
        let columns: [Column]
        let keyEvidence: KeyEvidence
        let primaryKey: Index?
        let foreignKeys: [ForeignKey]
        let uniqueIndexes: [Index]
    }

    struct Column: Content {
        let name: String
        let dataType: String
        let columnType: String?
        let nullable: Bool
        let position: Int
        let characterSet: String?
        let collation: String?
    }

    struct Index: Content {
        struct Part: Content {
            let column: String
            let position: Int
            let prefixLength: Int?
        }

        let name: String
        let parts: [Part]
    }

    struct ForeignKey: Content {
        struct Part: Content {
            let column: String
            let position: Int
            let referencedColumn: String
            let referencedPosition: Int?
        }

        let name: String
        let references: SourceName
        let parts: [Part]
    }

    struct Page: Content {
        let sources: [Source]
        let nextCursor: String?
    }

    struct Candidate: Sendable {
        let name: SourceName
        let kind: Source.Kind
        let description: String?
    }

    struct CandidatePage: Sendable {
        let sources: [Candidate]
        let nextCursor: String?
    }

    struct Parameters: Content {
        let schema: String?
        let source: String?
        let cursor: String?
        let limit: Int?
    }

    private struct Cursor: Codable {
        let after: SourceName
        let schema: String?
        let source: String?
    }

    private enum MetadataError: Error { case invalidRow }
    private static let metadataLimit = 2_000
    private static let select = "SELECT /*+ MAX_EXECUTION_TIME(2000) */"

    let mysql: LocalMySQL
    let profile: MySQLConnectionProfile

    func supportsTimeZone(_ zone: String, on loop: any EventLoop) async throws -> Bool {
        try await mysql.withMetadataConnection(on: loop) { connection in
            let rows = try await connection.query("""
                \(Self.select) CONVERT_TZ('2000-01-01 00:00:00', '+00:00', ?) IS NOT NULL AS supported
                """, [.init(string: zone)]).get()
            guard let supported = rows.first?.column("supported")?.int else { throw MetadataError.invalidRow }
            return supported == 1
        }
    }

    func viewKeyEvidence(_ source: SourceName, columns: [String], on loop: any EventLoop) async throws -> String {
        try await mysql.withMetadataConnection(on: loop) { connection in
            let target = MySQLCatalogView(schema: source.schema, view: source.name)
            func definitionSignature() async throws -> String {
                do {
                    let rows = try await connection.simpleQuery("SHOW CREATE VIEW \(target.sql)").get()
                    guard let row = rows.first, let definition = row.column("Create View")?.string,
                          let charset = row.column("character_set_client")?.string,
                          let collation = row.column("collation_connection")?.string else { throw JoinVerification.viewUnverified }
                    let bytes = Data([definition, charset, collation].joined(separator: "\0").utf8)
                    return Data(SHA256.hash(data: bytes)).base64EncodedString()
                } catch MySQLError.server(let packet) where [.TABLEACCESS_DENIED_ERROR, .COLUMNACCESS_DENIED_ERROR,
                    .NO_SUCH_TABLE, .VIEW_INVALID].contains(packet.errorCode) {
                    throw JoinVerification.viewUnverified
                }
            }
            let signature = try await definitionSignature()
            let names = columns.map(MySQLCatalogView.quote)
            let present = names.map { "\($0) IS NOT NULL" }.joined(separator: " AND ")
            let duplicates = try await connection.query("""
                \(Self.select) 1 FROM \(target.sql)
                WHERE \(present)
                GROUP BY \(names.joined(separator: ", "))
                HAVING COUNT(*) > 1 LIMIT 1
                """).get()
            guard duplicates.isEmpty else { throw JoinVerification.fanOut }
            guard try await definitionSignature() == signature else { throw JoinVerification.changed }
            return signature
        }
    }

    func list(_ parameters: Parameters, excluding: [SourceName] = [], on loop: any EventLoop) async throws -> CandidatePage {
        let after = try Self.cursor(parameters)
        return try await mysql.withMetadataConnection(on: loop) { connection in
            try await candidates(parameters, after: after, excluding: excluding, using: connection)
        }
    }

    func read(_ parameters: Parameters, includeKeys: Bool = true, only: [SourceName]? = nil, on loop: any EventLoop) async throws -> Page {
        let after = try Self.cursor(parameters)
        return try await mysql.withMetadataConnection(on: loop) { connection in
            let page = try await candidates(parameters, after: after, only: only, using: connection)
            guard !page.sources.isEmpty else { return Page(sources: [], nextCursor: nil) }
            let columns = try await readColumns(Scope(sources: page.sources.map(\.name)), using: connection)
            let tables = Scope(sources: includeKeys ? page.sources.filter { $0.kind == .table }.map(\.name) : [])
            let indexRows = try await readIndexes(tables, using: connection)
            let foreignRows = try await readForeignKeys(tables, using: connection)
            let sources = try page.sources.compactMap { candidate -> Source? in
                guard let readable = columns[candidate.name], !readable.isEmpty else { return nil }
                return try source(name: candidate.name, kind: candidate.kind, columns: readable,
                                  indexRows: indexRows[candidate.name] ?? [], foreignRows: foreignRows[candidate.name] ?? [])
            }
            return Page(sources: sources, nextCursor: page.nextCursor)
        }
    }

    func checkAccess(on loop: any EventLoop) async throws -> MySQLConnectionReading {
        try await mysql.withMetadataConnection(on: loop) { connection in
            let settings = Parameters(schema: nil, source: nil, cursor: nil, limit: 1)
            guard try await !candidates(settings, after: nil, using: connection).sources.isEmpty else {
                throw MySQLProfileError.sourceUnavailable
            }
            return try await mysql.tlsStatus(using: connection)
        }
    }

    private func candidates(
        _ parameters: Parameters, after: SourceName?, only: [SourceName]? = nil, excluding: [SourceName] = [],
        using connection: MySQLConnection
    ) async throws -> CandidatePage {
        let limit = parameters.limit ?? 25
        let candidates = try await readSources(parameters, after: after, only: only, excluding: excluding,
                                               limit: limit + 1, using: connection)
        let page = Array(candidates.prefix(limit))
        let nextCursor: String?
        if candidates.count > limit, let last = page.last {
            nextCursor = try JSONEncoder().encode(Cursor(after: last.name, schema: parameters.schema,
                                                        source: parameters.source)).base64EncodedString()
        } else {
            nextCursor = nil
        }
        return CandidatePage(sources: page, nextCursor: nextCursor)
    }

    private struct Scope {
        let sources: [SourceName]

        func predicate(alias: String) -> String {
            let placeholders = sources.map { _ in "(BINARY ?, BINARY ?)" }.joined(separator: ", ")
            return "(BINARY \(alias).TABLE_SCHEMA, BINARY \(alias).TABLE_NAME) IN (\(placeholders))"
        }

        var binds: [MySQLData] {
            sources.flatMap { [.init(string: $0.schema), .init(string: $0.name)] }
        }
    }

    private func readSources(
        _ parameters: Parameters, after: SourceName?, only: [SourceName]?, excluding: [SourceName], limit: Int,
        using connection: MySQLConnection
    ) async throws -> [Candidate] {
        let schemas = Set(profile.allowedSchemas).sorted()
        let views = profile.allowedViews.filter { !schemas.contains($0.schema) }
        var grants: [String] = []
        var binds: [MySQLData] = []
        if !schemas.isEmpty {
            let placeholders = schemas.map { _ in "BINARY ?" }.joined(separator: ", ")
            grants.append("BINARY t.TABLE_SCHEMA IN (\(placeholders))")
            binds += schemas.map { .init(string: $0) }
        }
        if !views.isEmpty {
            let scope = Scope(sources: views.map { SourceName(schema: $0.schema, name: $0.view) })
            grants.append("(t.TABLE_TYPE = 'VIEW' AND \(scope.predicate(alias: "t")))")
            binds += scope.binds
        }
        guard !grants.isEmpty else { return [] }

        var conditions = ["t.TABLE_TYPE IN ('BASE TABLE', 'VIEW')", "(" + grants.joined(separator: " OR ") + ")"]
        if let only {
            guard !only.isEmpty else { return [] }
            let scope = Scope(sources: only)
            conditions.append(scope.predicate(alias: "t"))
            binds += scope.binds
        }
        if !excluding.isEmpty {
            let scope = Scope(sources: excluding)
            conditions.append("(t.TABLE_TYPE <> 'VIEW' OR NOT (\(scope.predicate(alias: "t"))))")
            binds += scope.binds
        }
        if let schema = parameters.schema {
            conditions.append("BINARY t.TABLE_SCHEMA = BINARY ?")
            binds.append(.init(string: schema))
        }
        if let source = parameters.source {
            conditions.append("BINARY t.TABLE_NAME = BINARY ?")
            binds.append(.init(string: source))
        }
        if let after {
            conditions.append("(BINARY t.TABLE_SCHEMA, BINARY t.TABLE_NAME) > (BINARY ?, BINARY ?)")
            binds += [.init(string: after.schema), .init(string: after.name)]
        }
        let rows = try await connection.query("""
            \(Self.select) t.TABLE_SCHEMA AS source_schema, t.TABLE_NAME AS source_name, t.TABLE_TYPE AS source_type,
                CASE WHEN t.TABLE_TYPE = 'BASE TABLE' THEN NULLIF(TRIM(t.TABLE_COMMENT), '') END AS source_description
            FROM information_schema.TABLES AS t
            WHERE \(conditions.joined(separator: " AND "))
                AND EXISTS (
                    SELECT 1 FROM information_schema.COLUMNS AS c
                    WHERE BINARY c.TABLE_SCHEMA = BINARY t.TABLE_SCHEMA AND BINARY c.TABLE_NAME = BINARY t.TABLE_NAME
                        AND FIND_IN_SET('select', c.PRIVILEGES) > 0
                )
            ORDER BY BINARY t.TABLE_SCHEMA, BINARY t.TABLE_NAME
            LIMIT \(limit)
            """, binds).get()
        return try rows.map { row in
            let name = try Self.name(in: row)
            switch row.column("source_type")?.string {
            case "BASE TABLE": return Candidate(name: name, kind: .table, description: row.column("source_description")?.string)
            case "VIEW": return Candidate(name: name, kind: .view, description: nil)
            default: throw MetadataError.invalidRow
            }
        }
    }

    private func readColumns(_ scope: Scope, using connection: MySQLConnection) async throws -> [SourceName: [Column]] {
        let rows = try await metadataRows("""
            \(Self.select) c.TABLE_SCHEMA AS source_schema, c.TABLE_NAME AS source_name,
                c.COLUMN_NAME AS column_name, c.DATA_TYPE AS data_type,
                IF(OCTET_LENGTH(c.COLUMN_TYPE) <= 256, c.COLUMN_TYPE, NULL) AS column_type,
                c.IS_NULLABLE AS nullable, c.ORDINAL_POSITION AS position,
                c.CHARACTER_SET_NAME AS character_set, c.COLLATION_NAME AS column_collation
            FROM information_schema.COLUMNS AS c
            WHERE \(scope.predicate(alias: "c")) AND FIND_IN_SET('select', c.PRIVILEGES) > 0
            ORDER BY BINARY c.TABLE_SCHEMA, BINARY c.TABLE_NAME, c.ORDINAL_POSITION
            """, scope: scope, using: connection)
        var result: [SourceName: [Column]] = [:]
        for row in rows {
            let name = try Self.text("column_name", in: row)
            let type = try Self.text("data_type", in: row)
            let nullable = try Self.text("nullable", in: row)
            guard let position = row.column("position")?.int, position > 0,
                  nullable == "YES" || nullable == "NO" else { throw MetadataError.invalidRow }
            result[try Self.name(in: row), default: []].append(
                Column(name: name, dataType: type, columnType: row.column("column_type")?.string,
                       nullable: nullable == "YES", position: position,
                       characterSet: row.column("character_set")?.string, collation: row.column("column_collation")?.string)
            )
        }
        return result
    }

    private func readIndexes(_ scope: Scope, using connection: MySQLConnection) async throws -> [SourceName: [MySQLRow]] {
        try await rowsBySource("""
            \(Self.select) s.TABLE_SCHEMA AS source_schema, s.TABLE_NAME AS source_name, s.INDEX_NAME AS key_name,
                s.SEQ_IN_INDEX AS position, s.COLUMN_NAME AS column_name, s.SUB_PART AS prefix_length
            FROM information_schema.STATISTICS AS s
            WHERE \(scope.predicate(alias: "s")) AND s.NON_UNIQUE = 0
            ORDER BY BINARY s.TABLE_SCHEMA, BINARY s.TABLE_NAME, BINARY s.INDEX_NAME, s.SEQ_IN_INDEX
            """, scope: scope, using: connection)
    }

    private func readForeignKeys(_ scope: Scope, using connection: MySQLConnection) async throws -> [SourceName: [MySQLRow]] {
        try await rowsBySource("""
            \(Self.select) k.TABLE_SCHEMA AS source_schema, k.TABLE_NAME AS source_name, k.CONSTRAINT_NAME AS key_name,
                k.ORDINAL_POSITION AS position, k.COLUMN_NAME AS column_name,
                k.REFERENCED_TABLE_SCHEMA AS target_schema, k.REFERENCED_TABLE_NAME AS target_name,
                k.REFERENCED_COLUMN_NAME AS target_column, k.POSITION_IN_UNIQUE_CONSTRAINT AS target_position,
                EXISTS (
                    SELECT 1 FROM information_schema.COLUMNS AS c
                    WHERE BINARY c.TABLE_SCHEMA = BINARY k.REFERENCED_TABLE_SCHEMA
                        AND BINARY c.TABLE_NAME = BINARY k.REFERENCED_TABLE_NAME
                        AND BINARY c.COLUMN_NAME = BINARY k.REFERENCED_COLUMN_NAME
                        AND FIND_IN_SET('select', c.PRIVILEGES) > 0
                ) AS target_readable
            FROM information_schema.KEY_COLUMN_USAGE AS k
            WHERE \(scope.predicate(alias: "k")) AND k.REFERENCED_TABLE_NAME IS NOT NULL
            ORDER BY BINARY k.TABLE_SCHEMA, BINARY k.TABLE_NAME, BINARY k.CONSTRAINT_NAME, k.ORDINAL_POSITION
            """, scope: scope, using: connection)
    }

    private func rowsBySource(
        _ sql: String, scope: Scope, using connection: MySQLConnection
    ) async throws -> [SourceName: [MySQLRow]] {
        var grouped: [SourceName: [MySQLRow]] = [:]
        for row in try await metadataRows(sql, scope: scope, using: connection) {
            grouped[try Self.name(in: row), default: []].append(row)
        }
        return grouped
    }

    private func metadataRows(_ sql: String, scope: Scope, using connection: MySQLConnection) async throws -> [MySQLRow] {
        guard !scope.sources.isEmpty else { return [] }
        let rows = try await connection.query(sql + "\nLIMIT \(Self.metadataLimit + 1)", scope.binds).get()
        guard rows.count <= Self.metadataLimit else {
            throw APIProblem(.unprocessableEntity, code: "catalog_limit_exceeded",
                             message: "This catalog page has too much metadata. Lower the limit or select one source.")
        }
        return rows
    }

    private func source(
        name: SourceName, kind: Source.Kind, columns: [Column], indexRows: [MySQLRow], foreignRows: [MySQLRow]
    ) throws -> Source {
        let visibleColumns = Set(columns.map { Data($0.name.utf8) })
        let indexGroups = try Dictionary(grouping: indexRows) { try Self.text("key_name", in: $0) }
        let foreignGroups = try Dictionary(grouping: foreignRows) { try Self.text("key_name", in: $0) }
        let indexes = indexGroups.keys.sorted().compactMap { key in
            indexGroups[key].flatMap { rows in index(key, rows: rows, visibleColumns: visibleColumns) }
        }
        let foreignKeys = foreignGroups.keys.sorted().compactMap { key in
            foreignGroups[key].flatMap { rows in foreignKey(key, rows: rows, visibleColumns: visibleColumns) }
        }
        let evidence: Source.KeyEvidence
        if indexes.isEmpty && foreignKeys.isEmpty {
            evidence = .unavailable
        } else if indexes.count < indexGroups.count || foreignKeys.count < foreignGroups.count {
            evidence = .partial
        } else {
            evidence = .available
        }
        return Source(schema: name.schema, name: name.name, kind: kind, columns: columns, keyEvidence: evidence,
                      primaryKey: indexes.first { $0.name == "PRIMARY" }, foreignKeys: foreignKeys,
                      uniqueIndexes: indexes.filter { $0.name != "PRIMARY" })
    }

    private func index(_ name: String, rows: [MySQLRow], visibleColumns: Set<Data>) -> Index? {
        var parts: [Index.Part] = []
        for (offset, row) in rows.enumerated() {
            guard let column = row.column("column_name")?.string, visibleColumns.contains(Data(column.utf8)),
                  row.column("position")?.int == offset + 1 else { return nil }
            parts.append(.init(column: column, position: offset + 1, prefixLength: row.column("prefix_length")?.int))
        }
        return Index(name: name, parts: parts)
    }

    private func foreignKey(_ name: String, rows: [MySQLRow], visibleColumns: Set<Data>) -> ForeignKey? {
        guard let first = rows.first,
              let schema = first.column("target_schema")?.string, profile.allowedSchemas.contains(schema),
              let table = first.column("target_name")?.string else { return nil }
        let target = SourceName(schema: schema, name: table)
        var parts: [ForeignKey.Part] = []
        for (offset, row) in rows.enumerated() {
            guard row.column("target_schema")?.string == schema, row.column("target_name")?.string == table,
                  row.column("target_readable")?.int == 1,
                  let column = row.column("column_name")?.string, visibleColumns.contains(Data(column.utf8)),
                  let referenced = row.column("target_column")?.string, row.column("position")?.int == offset + 1 else {
                return nil
            }
            parts.append(.init(column: column, position: offset + 1, referencedColumn: referenced,
                               referencedPosition: row.column("target_position")?.int))
        }
        return ForeignKey(name: name, references: target, parts: parts)
    }

    private static func name(in row: MySQLRow) throws -> SourceName {
        try SourceName(schema: text("source_schema", in: row), name: text("source_name", in: row))
    }

    private static func text(_ column: String, in row: MySQLRow) throws -> String {
        guard let value = row.column(column)?.string else { throw MetadataError.invalidRow }
        return value
    }

    private static func validName(_ name: String?) -> Bool {
        guard let name else { return true }
        return (1...64).contains(name.unicodeScalars.count) && !name.utf8.contains(0)
    }

    private static func cursor(_ parameters: Parameters) throws -> SourceName? {
        guard (1...50).contains(parameters.limit ?? 25), validName(parameters.schema), validName(parameters.source) else {
            throw invalidParameters
        }
        guard let cursor = parameters.cursor else { return nil }
        guard cursor.utf8.count <= 2_048, let bytes = Data(base64Encoded: cursor),
              let decoded = try? JSONDecoder().decode(Cursor.self, from: bytes),
              decoded.schema == parameters.schema, decoded.source == parameters.source,
              validName(decoded.after.schema), validName(decoded.after.name) else { throw invalidParameters }
        return decoded.after
    }

    static let invalidParameters = APIProblem(.badRequest, code: "invalid_catalog_request",
                                              message: "Check the catalog filters, limit, and cursor.")
}
