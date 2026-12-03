//
//  PostgresMemberSearch.swift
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
import PostgresNIO
import RowFrameCore

struct PostgresMemberSearch: Sendable {
    private struct Cursor: Codable {
        let key: String?
        let digest: String?
    }

    private struct CursorContext: Encodable {
        let owner: String
        let permissions: PivotPermissions
        let field: String
        let query: String
        let inputs: [PivotRequest.Input]?
    }

    private static let cursorKey = SymmetricKey(size: .bits256)
    private static let cursorLimit = 4_096

    private let statement: PostgresQuery
    private let field: FieldID
    private let binding: PostgresPivotField
    private let cursorContext: Data
    private let limit: Int
    private let returnsFilterValues: Bool

    init(field: FieldID, binding: PostgresPivotField, query: String, cursor: String?, limit: Int, owner: String,
         dataset: AuthorizedDataset, scope: PostgresPivotScope, inputs: [PivotRequest.Input]?) throws {
        guard (1...100).contains(limit), query.unicodeScalars.count <= (inputs == nil ? 256 : 768),
              !query.utf8.contains(0) else { throw WorkspaceMemberSearch.invalidParameters }
        self.field = field
        self.binding = binding
        self.limit = limit
        returnsFilterValues = inputs != nil
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let context = try encoder.encode(CursorContext(owner: owner, permissions: dataset.permissions, field: field.rawValue,
                                                        query: query, inputs: inputs?.sorted { $0.inputId < $1.inputId }))
        cursorContext = context

        let source = PostgresReadSource(dataset: dataset, columns: scope.columns + binding.columns)
        let key = binding.groupKey
        var ctes = ["""
            member_groups AS (
                SELECT \(key) AS member_key, min(\(binding.label)) AS display
                FROM \(source.from)\(scope.whereClause)
                GROUP BY \(key)
            )
            """]
        var binds = scope.bindings
        func parameter(_ value: String) -> String {
            binds.append(value)
            return "$\(binds.count)"
        }
        var conditions: [String] = []
        if !query.isEmpty {
            let term = Self.fold(parameter(query))
            let label = Self.fold("coalesce(display, 'NULL')")
            let identity = Self.fold("coalesce(member_key::text, 'null')")
            var options = ["pg_catalog.strpos(\(label), \(term)) > 0", "pg_catalog.strpos(\(identity), \(term)) > 0"]
            if case .scalar(_, .text) = binding, query.hasPrefix("text."),
               let text = DiscoveredDatasetID.decode(String(query.dropFirst(5))), !text.utf8.contains(0) {
                options.append("member_key = \(parameter(text))")
            }
            conditions.append("(" + options.joined(separator: " OR ") + ")")
        }
        if let cursor {
            let anchor = try Self.decode(cursor, context: context)
            if let digest = anchor.digest {
                // Large keys stay out of the transport. Resolve their signed digest within the same scoped rows.
                ctes.append("""
                    member_anchor AS (
                        SELECT member_key FROM member_groups
                        WHERE pg_catalog.encode(pg_catalog.sha256(pg_catalog.convert_to(member_key::text, 'UTF8')), 'hex') = \(parameter(digest))
                        LIMIT 1
                    )
                    """)
                conditions.append("member_key > (SELECT member_key FROM member_anchor)")
            } else if let key = anchor.key {
                conditions.append("member_key > \(parameter(key))::text::\(binding.searchKeyType)")
            } else {
                conditions.append("member_key IS NOT NULL")
            }
        }
        let whereClause = conditions.isEmpty ? "" : " WHERE " + conditions.joined(separator: " AND ")
        // The one-row guard reports join failures even when there are no members in the page.
        let sql = """
            \(source.with(ctes))
            SELECT page.member_key::text, page.display, page.present IS TRUE, guard.valid
            FROM (SELECT \(source.valid) AS valid) AS guard
            LEFT JOIN LATERAL (
                SELECT member_key, display, TRUE AS present FROM member_groups\(whereClause)
                ORDER BY member_key NULLS FIRST LIMIT \(limit + 1)
            ) AS page ON guard.valid
            ORDER BY page.member_key NULLS FIRST
            """
        statement = .init(unsafeSQL: sql, binds: binds)
    }

    private static func fold(_ expression: String) -> String {
        "(normalize(pg_catalog.casefold(normalize(\(expression), NFC) COLLATE pg_catalog.pg_unicode_fast), NFC) COLLATE pg_catalog.\"C\")"
    }

    private static func decode(_ cursor: String, context: Data) throws -> Cursor {
        let tagLength = SHA256.byteCount
        guard cursor.utf8.count <= cursorLimit, let bytes = Data(base64Encoded: cursor), bytes.count > tagLength,
              HMAC<SHA256>.isValidAuthenticationCode(bytes.suffix(tagLength),
                  authenticating: context + bytes.dropLast(tagLength), using: cursorKey),
              let anchor = try? JSONDecoder().decode(Cursor.self, from: bytes.dropLast(tagLength)) else {
            throw WorkspaceMemberSearch.invalidParameters
        }
        return anchor
    }

    private func encode(key: String?) throws -> String {
        let encoder = JSONEncoder()
        var payload = try encoder.encode(Cursor(key: key, digest: nil))
        // A digest keeps a continuation usable when the source contains a long text or numeric key.
        if payload.count + SHA256.byteCount > Self.cursorLimit * 3 / 4, let key {
            let digest = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
            payload = try encoder.encode(Cursor(key: nil, digest: digest))
        }
        let tag = HMAC<SHA256>.authenticationCode(for: cursorContext + payload, using: Self.cursorKey)
        return (payload + Data(tag)).base64EncodedString()
    }

    func read(using connection: PostgresConnection) async throws -> MemberPage {
        let rows = try await connection.query(statement, logger: LocalPostgres.driverLogger).collect()
        typealias SearchRow = (String?, String?, Bool, Bool)
        guard let first = try rows.first?.decode(SearchRow.self) else { throw DatasetReadFailure.invalidPlan }
        guard first.3 else { throw DatasetReadFailure.joinFanOut }
        var members: [MemberPage.Member] = []
        var key: String?
        for row in rows.prefix(limit) {
            let (raw, label, present, _) = try row.decode(SearchRow.self)
            guard present else { continue }
            let member = try binding.member(field: field.rawValue, key: raw, label: label)
            let value = returnsFilterValues ? binding.filterValue(key: raw).map(PivotRequest.Value.init) : nil
            members.append(.init(id: member.memberId ?? "null", label: member.label, value: value))
            key = raw
        }
        return .init(members: members, nextCursor: rows.count > limit ? try encode(key: key) : nil)
    }
}
