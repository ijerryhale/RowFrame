//
//  JoinVerification.swift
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
import Vapor

struct JoinPath: Content {
    struct Pair: Content {
        let baseColumn: String
        let targetColumn: String
    }

    let target: DatasetSourceName
    let pairs: [Pair]

    var ordered: Self {
        .init(target: target, pairs: pairs.sorted { $0.baseColumn.utf8.lexicographicallyPrecedes($1.baseColumn.utf8) })
    }

    var isComplete: Bool {
        func nameIsValid(_ name: String) -> Bool {
            (1...64).contains(name.unicodeScalars.count) && !name.utf8.contains(0)
        }
        let base = pairs.map(\.baseColumn)
        let targetColumns = pairs.map(\.targetColumn)
        return (1...16).contains(pairs.count) &&
            (base + targetColumns + [target.schema, target.name]).allSatisfy(nameIsValid) &&
            Set(base.map { Data($0.utf8) }).count == pairs.count &&
            Set(targetColumns.map { Data($0.utf8) }).count == pairs.count
    }
}

struct VerifiedJoin: Content {
    enum Direction: String, Codable, Sendable { case baseToTarget }
    enum Relationship: String, Codable, Sendable { case manyToOne, oneToOne }

    struct Evidence: Content {
        enum Method: String, Codable, Sendable { case uniqueIndex, viewScan }

        let method: Method
        let foreignKey: String?
        let baseUniqueKey: String?
        let targetUniqueKey: String?
    }

    let id: String
    let base: DatasetSourceName
    let path: JoinPath
    let direction: Direction
    let relationship: Relationship
    let evidence: Evidence
    let evidenceRevision: String
}

protocol WorkspaceJoinVerifier: Sendable {
    associatedtype Target: Sendable

    var proposals: [JoinPath] { get }
    func targets(for names: [DatasetSourceName], on loop: any EventLoop) async throws -> [DatasetSourceName: Target]
    func verify(_ input: JoinPath, against target: Target?, on loop: any EventLoop) async throws -> VerifiedJoin
    func requireCurrent(for access: WorkspaceAccess) throws
}

struct JoinVerification: WorkspaceJoinVerifier {
    static let invalid = APIProblem(.unprocessableEntity, code: "invalid_join_path",
        message: "Supply each pair of readable base and target columns once, using compatible key types.")
    static let missingTarget = APIProblem(.unprocessableEntity, code: "join_target_unavailable",
        message: "The target source is unavailable under the current connection and grants.")
    static let incompleteKey = APIProblem(.unprocessableEntity, code: "join_key_unverified",
        message: "The target columns must match a complete primary key or unique index without indexed prefixes.")
    static let viewUnverified = APIProblem(.unprocessableEntity, code: "join_view_unverified",
        message: "The target view needs readable definition metadata and a complete uniqueness check.")
    static let fanOut = APIProblem(.unprocessableEntity, code: "join_fanout",
        message: "The target contains repeated non-NULL keys. This mapping could duplicate base rows.")
    static let changed = APIProblem(.conflict, code: "join_evidence_changed",
        message: "The join evidence changed. Verify the mapping and review it again.")
    static let approvalRequired = APIProblem(.unprocessableEntity, code: "join_approval_required",
        message: "An attached join needs a current approval for this base grain and join type. Review the path in connection setup.")
    static let invalidJoinedField = APIProblem(.unprocessableEntity, code: "invalid_joined_field",
        message: "Choose distinct, readable target dimensions from the approved path and give each one a label.")

    private struct KeyEvidence: Encodable {
        let connectionRevision: String
        let base: MySQLCatalogDiscovery.SourceName
        let baseKind: MySQLCatalogDiscovery.Source.Kind
        let targetKind: MySQLCatalogDiscovery.Source.Kind
        let path: JoinPath
        let baseColumns: [MySQLCatalogDiscovery.Column]
        let targetColumns: [MySQLCatalogDiscovery.Column]
        let foreignKey: MySQLCatalogDiscovery.ForeignKey?
        let baseUniqueKey: MySQLCatalogDiscovery.Index?
        let targetUniqueKey: MySQLCatalogDiscovery.Index?
        let targetViewSignature: String?
    }

    let base: MySQLCatalogDiscovery.Source
    let connection: WorkspaceMySQLConnection
    let datasets: MySQLWorkspaceDatasets
    var baseName: MySQLCatalogDiscovery.SourceName { .init(schema: base.schema, name: base.name) }

    func requireCurrent(for access: WorkspaceAccess) throws {
        try datasets.requireCurrent(connection, access: access)
    }

    var proposals: [JoinPath] {
        base.foreignKeys.map { key in
            .init(target: key.references, pairs: key.parts.map { .init(baseColumn: $0.column, targetColumn: $0.referencedColumn) })
        }
    }

    func targets(for names: [MySQLCatalogDiscovery.SourceName], on loop: any EventLoop) async throws
        -> [MySQLCatalogDiscovery.SourceName: MySQLCatalogDiscovery.Source] {
        let requested = Array(Set(names))
        guard !requested.isEmpty else { return [:] }
        return try await datasets.discover(connection) { discovery in
            var sources: [MySQLCatalogDiscovery.SourceName: MySQLCatalogDiscovery.Source] = [:]
            var cursor: String?
            repeat {
                let filters = MySQLCatalogDiscovery.Parameters(schema: nil, source: nil, cursor: cursor, limit: 50)
                let page = try await discovery.read(filters, only: requested, on: loop)
                for source in page.sources { sources[.init(schema: source.schema, name: source.name)] = source }
                cursor = page.nextCursor
            } while cursor != nil
            return sources
        }
    }

    func verify(_ input: JoinPath, against target: MySQLCatalogDiscovery.Source?, on loop: any EventLoop) async throws -> VerifiedJoin {
        guard input.isComplete else { throw Self.invalid }
        guard let target else { throw Self.missingTarget }
        let path = input.ordered
        let baseColumns = try Self.columns(path.pairs.map(\.baseColumn), in: base)
        let targetColumns = try Self.columns(path.pairs.map(\.targetColumn), in: target)
        guard zip(baseColumns, targetColumns).allSatisfy({ Self.compatible($0, $1) }) else { throw Self.invalid }
        let baseKey = Self.uniqueKey(for: baseColumns, in: base)
        let targetKey = Self.uniqueKey(for: targetColumns, in: target)
        let foreignKey = base.foreignKeys.first { key in
            guard key.references == path.target else { return false }
            let mapping = JoinPath(target: key.references, pairs: key.parts.map {
                .init(baseColumn: $0.column, targetColumn: $0.referencedColumn)
            }).ordered
            return mapping.pairs.count == path.pairs.count && zip(mapping.pairs, path.pairs).allSatisfy {
                $0.baseColumn.utf8.elementsEqual($1.baseColumn.utf8) && $0.targetColumn.utf8.elementsEqual($1.targetColumn.utf8)
            }
        }
        let signature: String?
        if target.kind == .view {
            signature = try await datasets.discover(connection) {
                try await $0.viewKeyEvidence(path.target, columns: targetColumns.map(\.name), on: loop)
            }
        } else {
            guard targetKey != nil else { throw Self.incompleteKey }
            signature = nil
        }
        let evidence = KeyEvidence(connectionRevision: connection.revision, base: baseName, baseKind: base.kind,
                                   targetKind: target.kind, path: path, baseColumns: baseColumns, targetColumns: targetColumns,
                                   foreignKey: foreignKey, baseUniqueKey: baseKey, targetUniqueKey: targetKey,
                                   targetViewSignature: signature)
        return VerifiedJoin(id: try Self.fingerprint(path), base: baseName, path: path, direction: .baseToTarget,
                            relationship: baseKey == nil ? .manyToOne : .oneToOne,
                            evidence: .init(method: signature == nil ? .uniqueIndex : .viewScan, foreignKey: foreignKey?.name,
                                            baseUniqueKey: baseKey?.name, targetUniqueKey: targetKey?.name),
                            evidenceRevision: try Self.fingerprint(evidence))
    }

    private static func columns(_ names: [String], in source: MySQLCatalogDiscovery.Source) throws -> [MySQLCatalogDiscovery.Column] {
        try names.map { name in
            guard let column = source.columns.first(where: { $0.name.utf8.elementsEqual(name.utf8) }) else { throw invalid }
            return column
        }
    }

    private static func compatible(_ base: MySQLCatalogDiscovery.Column, _ target: MySQLCatalogDiscovery.Column) -> Bool {
        guard base.dataType == target.dataType, let baseType = base.columnType, let targetType = target.columnType else { return false }
        switch base.dataType {
        case "char", "varchar":
            return base.characterSet != nil && base.collation != nil &&
                base.characterSet == target.characterSet && base.collation == target.collation && baseType == targetType
        case "tinyint", "smallint", "mediumint", "int", "bigint", "decimal", "binary", "varbinary", "date", "datetime":
            return baseType == targetType
        default:
            return false
        }
    }

    private static func uniqueKey(for columns: [MySQLCatalogDiscovery.Column], in source: MySQLCatalogDiscovery.Source)
        -> MySQLCatalogDiscovery.Index? {
        let expected = Set(columns.map { Data($0.name.utf8) })
        return ([source.primaryKey].compactMap { $0 } + source.uniqueIndexes).first { index in
            index.parts.count == expected.count && index.parts.allSatisfy { $0.prefixLength == nil } &&
                Set(index.parts.map { Data($0.column.utf8) }) == expected
        }
    }

    static func fingerprint(_ value: some Encodable) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return SHA256.hash(data: try encoder.encode(value)).map { String(format: "%02x", Int($0)) }.joined()
    }
}
