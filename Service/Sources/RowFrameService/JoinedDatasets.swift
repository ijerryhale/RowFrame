//
//  JoinedDatasets.swift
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
import RowFrameCore
import Vapor

extension MySQLWorkspaceDatasets {
    static let joinApprovalRequired = APIProblem(.unprocessableEntity, code: "join_approval_required",
        message: "An attached join needs a current approval for this base grain and join type. Review the path in connection setup.")
    static let invalidJoinedField = APIProblem(.unprocessableEntity, code: "invalid_joined_field",
        message: "Choose distinct, readable target dimensions from the approved path and give each one a label.")

    func attachJoins(
        _ requests: [CuratedJoin], to binding: DatasetBinding, base: MySQLCatalogDiscovery.Source, id: DiscoveredDatasetID,
        connection: WorkspaceMySQLConnection, access: WorkspaceAccess, publishing: Bool, on loop: any EventLoop
    ) async throws -> DatasetBinding {
        guard !requests.isEmpty else { return binding }
        guard requests.count <= 8, Set(requests.map(\.pathId)).count == requests.count else { throw Self.joinApprovalRequired }
        let approvals = try await joins.read(for: access.workspace, base: id)
        let selected = try requests.map { request in
            guard let approval = approvals.first(where: { $0.candidate.id == request.pathId && $0.status == .approved }),
                  approval.baseGrain == binding.definition.grain, approval.joinType == request.joinType else {
                throw Self.joinApprovalRequired
            }
            return approval
        }
        let verifier = JoinVerification(base: base, connection: connection, datasets: self)
        let targets = try await verifier.targets(for: selected.map { $0.candidate.path.target }, on: loop)
        var stale: Set<String> = []
        for approval in selected {
            let candidate = approval.candidate
            do {
                let current = try await verifier.verify(candidate.path, against: targets[candidate.path.target], on: loop)
                if current.evidenceRevision != candidate.evidenceRevision { stale.insert(approval.revision) }
            } catch let problem as APIProblem where problem.status == .unprocessableEntity || problem.code == "join_evidence_changed" {
                stale.insert(approval.revision)
            }
        }
        let latest = try await joins.invalidate(stale, for: access.workspace, base: id) {
            try requireCurrent(connection, access: access)
        }
        let current = Set(latest.filter { $0.status == .approved }.map(\.revision))
        guard stale.isEmpty, selected.allSatisfy({ current.contains($0.revision) }) else { throw Self.joinApprovalRequired }

        var occupied = Set(base.columns.map { $0.name.lowercased() })
        var aliasNumber = 0
        func allocateAlias() -> String {
            while true {
                defer { aliasNumber += 1 }
                let alias = "rf_join_column_\(aliasNumber)"
                if occupied.insert(alias).inserted { return alias }
            }
        }
        var fields = binding.fields
        var definitions = binding.definition.fields
        var added: Set<FieldID> = []
        var paths: [AttachedJoin] = []
        var evidence: [JoinBindingRevision] = []
        for (request, approval) in zip(requests, selected) {
            guard let source = targets[approval.candidate.path.target] else { throw Self.joinApprovalRequired }
            guard request.fields.count <= 64, Set(request.fields.map { Data($0.column.utf8) }).count == request.fields.count else {
                throw Self.invalidJoinedField
            }
            let missing = allocateAlias()
            var visible: [AttachedJoin.Field] = []
            for field in request.fields {
                guard let column = source.columns.first(where: { $0.name.utf8.elementsEqual(field.column.utf8) }),
                      let targetBinding = DiscoveredDatasetFactory.field(column) else {
                    if publishing { throw Self.invalidJoinedField }
                    continue
                }
                guard (1...120).contains(field.label.unicodeScalars.count), !field.label.allSatisfy(\.isWhitespace) else {
                    throw Self.invalidJoinedField
                }
                let id = FieldID("join.\(request.pathId).\(DiscoveredDatasetID.encode(column.name))")
                let alias = allocateAlias()
                let exported = AttachedJoin.Field(id: id, column: column.name, alias: alias)
                visible.append(exported)
                added.insert(id)
                fields[id] = .joinedDimension(column: alias, missing: missing)
                definitions.append(.init(id: id, label: field.label, valueType: .member, allowedPlacements: [.rows, .columns, .filters],
                                         supportsBlankSelection: targetBinding.valueType == .text))
            }
            paths.append(.init(approval: approval, missing: missing, fields: visible))
            evidence.append(.init(approval: approval.revision, columns: source.columns.filter { column in
                visible.contains { $0.column.utf8.elementsEqual(column.name.utf8) }
            }))
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let joinedRevision = Data(SHA256.hash(data: try encoder.encode(evidence))).base64EncodedString()
        let original = binding.definition
        let definition = DatasetDefinition(id: original.id, label: original.label, grain: original.grain, fields: definitions,
                                           measures: original.measures, inputs: original.inputs)
        return DatasetBinding(definition: definition, revision: binding.revision + ":" + joinedRevision, viewName: binding.viewName,
                              fields: fields, inputs: binding.inputs, rowPolicy: binding.rowPolicy,
                              fieldGrants: binding.fieldGrants.mapValues { $0.union(added) }, schema: binding.schema,
                              suggestedMeasures: binding.suggestedMeasures, joinPaths: paths)
    }
}

private struct JoinBindingRevision: Encodable {
    let approval: String
    let columns: [MySQLCatalogDiscovery.Column]
}
