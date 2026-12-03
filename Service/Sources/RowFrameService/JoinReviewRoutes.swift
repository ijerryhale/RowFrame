//
//  JoinReviewRoutes.swift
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
import Vapor

struct JoinApproval: Content {
    enum JoinType: String, Codable, Sendable { case left, inner }
    enum Status: String, Codable, Sendable { case approved, needsReview }

    let revision: String
    let candidate: VerifiedJoin
    let baseGrain: String
    let joinType: JoinType
    let preserveUnmatched: Bool
    let status: Status

    init(candidate: VerifiedJoin, baseGrain: String, joinType: JoinType, status: Status = .approved) {
        revision = UUID().uuidString.lowercased()
        self.candidate = candidate
        self.baseGrain = baseGrain
        self.joinType = joinType
        preserveUnmatched = joinType == .left
        self.status = status
    }
}

actor JoinReviewStore {
    private let directory: URL
    private static let unavailable = APIProblem(.serviceUnavailable, code: "join_storage_unavailable",
                                                 message: "The workspace join reviews could not be read or saved.")

    init(directory: URL) {
        self.directory = directory
    }

    func read(for workspace: WorkspaceID, base: String) throws -> [JoinApproval] {
        do {
            return try readMySQLSettings([JoinApproval].self, from: file(for: workspace, base: base))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return []
        } catch {
            throw Self.unavailable
        }
    }

    func invalidate(_ revisions: Set<String>, for workspace: WorkspaceID, base: String,
                    authorize: @Sendable () throws -> Void) throws -> [JoinApproval] {
        try authorize()
        let current = try read(for: workspace, base: base)
        guard current.contains(where: { revisions.contains($0.revision) }) else { return current }
        let updated = current.map { saved in
            revisions.contains(saved.revision)
                ? JoinApproval(candidate: saved.candidate, baseGrain: saved.baseGrain, joinType: saved.joinType, status: .needsReview)
                : saved
        }
        try write(updated, for: workspace, base: base)
        return updated
    }

    func approve(_ approval: JoinApproval, replacing expectedRevision: String?, for workspace: WorkspaceID,
                 base: String, authorize: @Sendable () throws -> Void) throws -> JoinApproval {
        try authorize()
        var approvals = try read(for: workspace, base: base)
        let position = approvals.firstIndex { $0.candidate.id == approval.candidate.id }
        guard position.map({ approvals[$0].revision }) == expectedRevision else {
            throw APIProblem(.conflict, code: "join_approval_changed", message: "The join review changed. Reload it and review it again.")
        }
        if let position {
            approvals[position] = approval
        } else {
            approvals.append(approval)
        }
        try write(approvals, for: workspace, base: base)
        return approval
    }

    private func write(_ approvals: [JoinApproval], for workspace: WorkspaceID, base: String) throws {
        let path = file(for: workspace, base: base)
        let data = try JSONEncoder().encode(approvals)
        guard data.count <= 16_384 else {
            throw APIProblem(.unprocessableEntity, code: "join_review_limit", message: "This source has reached its join review storage limit.")
        }
        do {
            try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try data.write(to: path, options: .atomic)
        } catch {
            throw Self.unavailable
        }
    }

    private func file(for workspace: WorkspaceID, base: String) -> URL {
        let key = SHA256.hash(data: Data(base.utf8)).map { String(format: "%02x", Int($0)) }.joined()
        return directory.appendingPathComponent(workspace.rawValue, isDirectory: true).appendingPathComponent(key + ".json")
    }
}

struct JoinReviewRoutes: Sendable {
    private struct Context: Sendable {
        let access: WorkspaceAccess
        let session: BrowserSession
        let baseID: String
        let store: JoinReviewStore
        let verifier: any WorkspaceJoinVerifier

        func requireCurrent() throws {
            try session.requireActive()
            try verifier.requireCurrent(for: access)
        }
    }

    private struct Review: Content {
        let candidates: [VerifiedJoin]
        let approvals: [JoinApproval]
    }

    private struct ApprovalInput: Content {
        let path: JoinPath
        let direction: VerifiedJoin.Direction
        let relationship: VerifiedJoin.Relationship
        let joinType: JoinApproval.JoinType
        let baseGrain: String
        let evidenceRevision: String
        let expectedRevision: String?
    }

    private struct TargetFields: Content {
        let columns: [DatasetSourceColumn]
    }

    let datasets: WorkspaceDatasets

    func register(on definitions: any RoutesBuilder) {
        let paths = definitions.grouped("join-paths")
        paths.get(use: review)
        paths.get("target", use: targetFields)
        paths.on(.POST, "verify", body: .collect(maxSize: "16kb"), use: verify)
        paths.on(.PUT, body: .collect(maxSize: "16kb"), use: approve)
    }

    private func review(_ request: Request) async throws -> Review {
        let authorization = try DatasetRoutes.publicationRequest(request)
        let context = try await context(for: authorization, on: request.eventLoop)
        return try await review(context.verifier, context: context, on: request.eventLoop)
    }

    private func review<V: WorkspaceJoinVerifier>(_ verifier: V, context: Context, on loop: any EventLoop) async throws -> Review {
        let approvals = try await context.store.read(for: context.access.workspace, base: context.baseID)
        let proposals = verifier.proposals
        let activePaths = approvals.filter { $0.status == .approved }
        let names = proposals.map(\.target) + activePaths.map { $0.candidate.path.target }
        let targets = try await verifier.targets(for: names, on: loop)
        var candidates: [VerifiedJoin] = []
        var seen: Set<String> = []
        for proposal in proposals {
            if let result = try await recheck(proposal, verifier: verifier, targets: targets, on: loop),
               seen.insert(result.id).inserted {
                candidates.append(result)
            }
        }
        var stale: Set<String> = []
        for approved in activePaths {
            let old = approved.candidate
            let current = try await recheck(old.path, verifier: verifier, targets: targets, on: loop)
            if current?.evidenceRevision != old.evidenceRevision { stale.insert(approved.revision) }
        }
        let updated = try await context.store.invalidate(stale, for: context.access.workspace, base: context.baseID) {
            try context.requireCurrent()
        }
        return Review(candidates: candidates, approvals: updated)
    }

    private func recheck<V: WorkspaceJoinVerifier>(_ path: JoinPath, verifier: V,
                         targets: [DatasetSourceName: V.Target], on loop: any EventLoop) async throws -> VerifiedJoin? {
        do {
            return try await verifier.verify(path, against: targets[path.target], on: loop)
        } catch let problem as APIProblem where problem.status == .unprocessableEntity || problem.code == "join_evidence_changed" {
            return nil
        }
    }

    private func verify(_ request: Request) async throws -> VerifiedJoin {
        let authorization = try DatasetRoutes.publicationRequest(request)
        guard let path = try? request.content.decode(JoinPath.self), path.isComplete else { throw JoinVerification.invalid }
        let context = try await context(for: authorization, on: request.eventLoop)
        let candidate = try await verify(path, using: context.verifier, on: request.eventLoop)
        try context.requireCurrent()
        return candidate
    }

    private func approve(_ request: Request) async throws -> JoinApproval {
        let authorization = try DatasetRoutes.publicationRequest(request)
        guard let input = try? request.content.decode(ApprovalInput.self), input.path.isComplete,
              (1...240).contains(input.baseGrain.unicodeScalars.count),
              !input.baseGrain.allSatisfy(\.isWhitespace) else { throw JoinVerification.invalid }
        let context = try await context(for: authorization, on: request.eventLoop)
        let candidate = try await verify(input.path, using: context.verifier, on: request.eventLoop)
        guard candidate.evidenceRevision == input.evidenceRevision else { throw JoinVerification.changed }
        guard candidate.direction == input.direction, candidate.relationship == input.relationship else {
            throw APIProblem(.unprocessableEntity, code: "join_relationship_unverified",
                             message: "The selected direction and relationship must match the verified keys.")
        }
        let approval = JoinApproval(candidate: candidate, baseGrain: input.baseGrain, joinType: input.joinType)
        return try await context.store.approve(approval, replacing: input.expectedRevision, for: context.access.workspace, base: context.baseID) {
            try context.requireCurrent()
        }
    }

    private func verify<V: WorkspaceJoinVerifier>(_ path: JoinPath, using verifier: V, on loop: any EventLoop) async throws -> VerifiedJoin {
        let targets = try await verifier.targets(for: [path.target], on: loop)
        return try await verifier.verify(path, against: targets[path.target], on: loop)
    }

    private func context(for authorization: (WorkspaceAccess, BrowserSession, String), on loop: any EventLoop) async throws -> Context {
        let (access, session, sourceID) = authorization
        if let id = DatasetRoutes.postgresPublicationID(sourceID) {
            let postgres = try datasets.postgresCuration(for: access.workspace)
            let verifier = try await postgres.joinVerifier(for: id, access: access, on: loop)
            return .init(access: access, session: session, baseID: id.value, store: postgres.joins, verifier: verifier)
        }
        let id = try DatasetRoutes.mysqlPublicationID(sourceID)
        let mysql = try datasets.mysqlCuration(for: access.workspace)
        let (base, connection) = try await mysql.discoveredSource(id, for: access, includeKeys: true, on: loop)
        let verifier = JoinVerification(base: base, connection: connection, datasets: mysql)
        return .init(access: access, session: session, baseID: id.value, store: mysql.joins, verifier: verifier)
    }

    private func targetFields(_ request: Request) async throws -> TargetFields {
        let (access, session, sourceID) = try DatasetRoutes.publicationRequest(request)
        guard let id = DatasetRoutes.postgresPublicationID(sourceID),
              let schema = request.query[String.self, at: "schema"], PostgresConnectionProfile.isIdentifier(schema),
              let name = request.query[String.self, at: "source"], PostgresConnectionProfile.isIdentifier(name) else {
            throw JoinVerification.invalid
        }
        let postgres = try datasets.postgresCuration(for: access.workspace)
        _ = try await postgres.visibleSource(id, for: access, on: request.eventLoop)
        let target = try await postgres.discovery.read(.init(schema: schema, name: name), excluding: nil, on: request.eventLoop)
        try session.requireActive()
        try postgres.requireCurrent(for: access)
        return .init(columns: target.columns.compactMap { $0.valueType == nil ? nil : $0.metadata })
    }
}
