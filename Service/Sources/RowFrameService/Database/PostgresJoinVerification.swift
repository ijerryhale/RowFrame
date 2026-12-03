//
//  PostgresJoinVerification.swift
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

struct PostgresJoinVerification: WorkspaceJoinVerifier {
    private struct ColumnEvidence: Codable, Equatable {
        let name: String
        let position: Int
        let type: String
        let collation: Int64

        init(_ column: PostgresCatalogDiscovery.Column) {
            name = column.metadata.name
            position = column.metadata.position
            type = column.metadata.dataType
            collation = column.collation
        }
    }

    private struct KeyEvidence: Encodable {
        let id: String
        let baseRelation: Int64
        let targetRelation: Int64
        let baseColumns: [ColumnEvidence]
        let targetColumns: [ColumnEvidence]
        let baseKey: PostgresJoinCatalog.Key?
        let targetKey: PostgresJoinCatalog.Key?
        let foreignKey: PostgresJoinCatalog.ForeignKey?
        let viewSignature: String?
    }

    private struct PathIdentity: Encodable {
        let source: String
        let base: DatasetSourceName
        let path: JoinPath
    }

    let base: PostgresJoinCatalog
    let datasets: PostgresWorkspaceDatasets

    var proposals: [JoinPath] { base.foreignKeys.map(\.path) }

    func requireCurrent(for access: WorkspaceAccess) throws {
        try datasets.requireCurrent(for: access)
    }

    func targets(for names: [DatasetSourceName], on loop: any EventLoop) async throws -> [DatasetSourceName: PostgresJoinCatalog] {
        let names = Array(Set(names))
        guard !names.isEmpty else { return [:] }
        guard names.count <= 128 else {
            throw APIProblem(.unprocessableEntity, code: "catalog_too_large", message: "This join review has too many target sources.")
        }
        return try await datasets.discovery.readCatalog(on: loop) { connection in
            var targets: [DatasetSourceName: PostgresJoinCatalog] = [:]
            for name in names {
                do {
                    let source = try await datasets.discovery.read(name, excluding: nil, using: connection)
                    targets[name] = try await PostgresJoinCatalog.read(source, foreignKeys: false, using: connection)
                } catch let problem as APIProblem where problem.code == WorkspaceDatasets.sourceUnavailable.code {
                    continue
                }
            }
            return targets
        }
    }

    func verify(_ input: JoinPath, against target: PostgresJoinCatalog?, on loop: any EventLoop) async throws -> VerifiedJoin {
        guard input.isComplete else { throw JoinVerification.invalid }
        guard let target else { throw JoinVerification.missingTarget }
        let baseColumns = try Self.columns(input.pairs.map(\.baseColumn), in: base.source)
        let targetColumns = try Self.columns(input.pairs.map(\.targetColumn), in: target.source)
        guard zip(baseColumns, targetColumns).allSatisfy({
            $0.builtin == $1.builtin && $0.collation == $1.collation
        }) else { throw JoinVerification.invalid }
        let baseKey = Self.key(for: input.pairs.map(\.baseColumn), in: base)
        let targetKey = Self.key(for: input.pairs.map(\.targetColumn), in: target)
        let foreignKey = base.foreignKeys.first { $0.path.target == input.target && Self.matching($0.path.pairs, input.pairs) }
        let path: JoinPath
        let signature: String?
        if target.source.candidate.kind == .view {
            path = input.ordered
            signature = try await viewKeyEvidence(path, target: target, on: loop)
        } else {
            guard let targetKey else { throw JoinVerification.incompleteKey }
            let keyedPairs = Dictionary(uniqueKeysWithValues: input.pairs.map { (Data($0.targetColumn.utf8), $0) })
            path = foreignKey?.path ?? .init(target: input.target, pairs: targetKey.columns.compactMap { keyedPairs[Data($0.utf8)] })
            signature = nil
        }
        let name = base.source.candidate.name
        let identity = PathIdentity(source: datasets.discovery.active.sourceID, base: name, path: path.ordered)
        let id = try JoinVerification.fingerprint(identity)
        let evidence = KeyEvidence(id: id, baseRelation: base.source.relation, targetRelation: target.source.relation,
            baseColumns: try Self.columns(path.pairs.map(\.baseColumn), in: base.source).map(ColumnEvidence.init),
            targetColumns: try Self.columns(path.pairs.map(\.targetColumn), in: target.source).map(ColumnEvidence.init),
            baseKey: baseKey, targetKey: targetKey, foreignKey: foreignKey, viewSignature: signature)
        return .init(id: id, base: name, path: path, direction: .baseToTarget,
                     relationship: baseKey == nil ? .manyToOne : .oneToOne,
                     evidence: .init(method: signature == nil ? .uniqueIndex : .viewScan, foreignKey: foreignKey?.name,
                                     baseUniqueKey: baseKey?.name, targetUniqueKey: targetKey?.name),
                     evidenceRevision: try JoinVerification.fingerprint(evidence))
    }

    private func viewKeyEvidence(_ path: JoinPath, target: PostgresJoinCatalog, on loop: any EventLoop) async throws -> String {
        do {
            return try await datasets.discovery.readCatalog(on: loop) { connection in
                let source = try await datasets.discovery.read(path.target, excluding: nil, using: connection)
                let key = path.pairs.map(\.targetColumn)
                let previous = try Self.columns(key, in: target.source).map(ColumnEvidence.init)
                let current = try Self.columns(key, in: source).map(ColumnEvidence.init)
                guard source.relation == target.source.relation, previous == current else { throw JoinVerification.changed }
                let keys = PostgresJoinedSource.keyValues(target: path.target, columns: key)
                let duplicate = PostgresJoinedSource.duplicateKeys(relation: "rf_keys", columns: keys.aliases)
                let query: PostgresQuery = """
                    WITH rf_keys AS MATERIALIZED (\(unescaped: keys.select))
                    SELECT pg_catalog.encode(pg_catalog.sha256(pg_catalog.convert_to(
                               pg_catalog.pg_get_viewdef((\(source.relation)::bigint)::pg_catalog.oid, false), 'UTF8')), 'hex'),
                           EXISTS (\(unescaped: duplicate))
                    """
                let rows = try await connection.query(query, logger: LocalPostgres.driverLogger).collect()
                guard let row = rows.first else { throw JoinVerification.viewUnverified }
                let (signature, repeated) = try row.decode((String?, Bool).self)
                guard let signature else { throw JoinVerification.viewUnverified }
                guard !repeated else { throw JoinVerification.fanOut }
                return signature
            }
        } catch let problem as APIProblem where problem.code == WorkspaceDatasets.sourceUnavailable.code {
            throw JoinVerification.viewUnverified
        }
    }

    private static func columns(_ names: [String], in source: PostgresCatalogDiscovery.Source) throws -> [PostgresCatalogDiscovery.Column] {
        try names.map { name in
            guard let column = source.columns.first(where: { $0.metadata.name.utf8.elementsEqual(name.utf8) }),
                  column.valueType != nil else { throw JoinVerification.invalid }
            return column
        }
    }

    private static func key(for columns: [String], in catalog: PostgresJoinCatalog) -> PostgresJoinCatalog.Key? {
        let expected = Set(columns.map { Data($0.utf8) })
        return catalog.keys.first { $0.columns.count == expected.count && Set($0.columns.map { Data($0.utf8) }) == expected }
    }

    private static func matching(_ left: [JoinPath.Pair], _ right: [JoinPath.Pair]) -> Bool {
        let mapping = Dictionary(uniqueKeysWithValues: right.map { (Data($0.baseColumn.utf8), Data($0.targetColumn.utf8)) })
        return left.count == right.count && left.allSatisfy { mapping[Data($0.baseColumn.utf8)] == Data($0.targetColumn.utf8) }
    }
}
