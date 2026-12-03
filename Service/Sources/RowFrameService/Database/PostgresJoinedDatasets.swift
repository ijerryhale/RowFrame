//
//  PostgresJoinedDatasets.swift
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
import RowFrameCore
import Vapor

struct PostgresJoinBindings: Sendable {
    var paths: [AttachedJoin] = []
    var fields: [FieldDefinition] = []
    var metadata: [FieldID: DatasetSourceColumn] = [:]
    var revision = ""
}

extension PostgresWorkspaceDatasets {
    func joinVerifier(for id: PostgresDatasetID, access: WorkspaceAccess, on loop: any EventLoop) async throws
        -> PostgresJoinVerification {
        try requireVisibleSource(id, for: access)
        let catalog = try await discovery.readCatalog(on: loop) { connection in
            let source = try await discovery.read(id.name, excluding: reservedSource, using: connection)
            return try await PostgresJoinCatalog.read(source, foreignKeys: true, using: connection)
        }
        try requireCurrent(for: access)
        return .init(base: catalog, datasets: self)
    }

    func bindJoins(_ requests: [CuratedJoin], id: PostgresDatasetID, grain: String, access: WorkspaceAccess,
                   publishing: Bool, on loop: any EventLoop) async throws -> PostgresJoinBindings {
        guard !requests.isEmpty else { return .init() }
        guard requests.count <= 8, Set(requests.map(\.pathId)).count == requests.count else {
            throw JoinVerification.approvalRequired
        }
        let approvals = try await joins.read(for: access.workspace, base: id.value)
        let selected = try requests.map { request in
            guard let approval = approvals.first(where: { $0.candidate.id == request.pathId && $0.status == .approved }),
                  approval.baseGrain == grain, approval.joinType == request.joinType else {
                throw JoinVerification.approvalRequired
            }
            return approval
        }
        let verifier = try await joinVerifier(for: id, access: access, on: loop)
        let targets = try await verifier.targets(for: selected.map { $0.candidate.path.target }, on: loop)
        var stale: Set<String> = []
        for approval in selected {
            let candidate = approval.candidate
            do {
                let checked = try await verifier.verify(candidate.path, against: targets[candidate.path.target], on: loop)
                if checked.evidenceRevision != candidate.evidenceRevision { stale.insert(approval.revision) }
            } catch let problem as APIProblem where problem.status == .unprocessableEntity || problem.code == "join_evidence_changed" {
                stale.insert(approval.revision)
            }
        }
        let latest = try await joins.invalidate(stale, for: access.workspace, base: id.value) {
            try requireCurrent(for: access)
        }
        let current = Set(latest.filter { $0.status == .approved }.map(\.revision))
        guard stale.isEmpty, selected.allSatisfy({ current.contains($0.revision) }) else {
            throw JoinVerification.approvalRequired
        }
        return try boundFields(requests, selected: selected, targets: targets, base: verifier.base.source, publishing: publishing)
    }

    private func boundFields(_ requests: [CuratedJoin], selected: [JoinApproval], targets: [DatasetSourceName: PostgresJoinCatalog],
                             base: PostgresCatalogDiscovery.Source, publishing: Bool) throws -> PostgresJoinBindings {
        struct Binding: Encodable {
            let approval: String
            let columns: [DatasetSourceColumn]
        }
        var occupied = Set(base.columns.map { Data($0.metadata.name.utf8) })
        var position = 0
        func allocateAlias() -> String {
            while true {
                defer { position += 1 }
                let alias = "rf_join_column_\(position)"
                if occupied.insert(Data(alias.utf8)).inserted { return alias }
            }
        }
        var joins = PostgresJoinBindings()
        var evidence: [Binding] = []
        for (request, approval) in zip(requests, selected) {
            guard let target = targets[approval.candidate.path.target] else { throw JoinVerification.approvalRequired }
            guard request.fields.count <= 64, Set(request.fields.map { Data($0.column.utf8) }).count == request.fields.count else {
                throw JoinVerification.invalidJoinedField
            }
            let missing = allocateAlias()
            var exported: [AttachedJoin.Field] = []
            var metadata: [DatasetSourceColumn] = []
            for field in request.fields {
                guard DiscoveredDatasetFactory.label(field.label) else { throw JoinVerification.invalidJoinedField }
                guard let targetColumn = target.source.columns.first(where: { $0.metadata.name.utf8.elementsEqual(field.column.utf8) }),
                      targetColumn.valueType != nil else {
                    if publishing { throw JoinVerification.invalidJoinedField }
                    continue
                }
                let column = targetColumn.metadata
                let id = FieldID("join.\(request.pathId).\(DiscoveredDatasetID.encode(column.name))")
                let alias = allocateAlias()
                exported.append(.init(id: id, column: column.name, alias: alias))
                metadata.append(column)
                joins.fields.append(.init(id: id, label: field.label, valueType: .member, allowedPlacements: [.rows, .columns, .filters],
                                          supportsBlankSelection: targetColumn.valueType == .text))
                joins.metadata[id] = column
            }
            joins.paths.append(.init(approval: approval, missing: missing, fields: exported))
            evidence.append(.init(approval: approval.revision, columns: metadata))
        }
        joins.revision = try JoinVerification.fingerprint(evidence)
        return joins
    }
}
