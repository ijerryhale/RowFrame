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

    func read(for workspace: WorkspaceID, base: DiscoveredDatasetID) throws -> [JoinApproval] {
        do {
            return try readMySQLSettings([JoinApproval].self, from: file(for: workspace, base: base))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return []
        } catch {
            throw Self.unavailable
        }
    }

    func invalidate(_ revisions: Set<String>, for workspace: WorkspaceID, base: DiscoveredDatasetID,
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
                 base: DiscoveredDatasetID, authorize: @Sendable () throws -> Void) throws -> JoinApproval {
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

    private func write(_ approvals: [JoinApproval], for workspace: WorkspaceID, base: DiscoveredDatasetID) throws {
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

    private func file(for workspace: WorkspaceID, base: DiscoveredDatasetID) -> URL {
        let key = SHA256.hash(data: Data(base.value.utf8)).map { String(format: "%02x", Int($0)) }.joined()
        return directory.appendingPathComponent(workspace.rawValue, isDirectory: true).appendingPathComponent(key + ".json")
    }
}

struct JoinReviewRoutes: Sendable {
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

    let datasets: WorkspaceDatasets

    func register(on definitions: any RoutesBuilder) {
        let paths = definitions.grouped("join-paths")
        paths.get(use: review)
        paths.on(.POST, "verify", body: .collect(maxSize: "16kb"), use: verify)
        paths.on(.PUT, body: .collect(maxSize: "16kb"), use: approve)
    }

    private func review(_ request: Request) async throws -> Review {
        let (access, session, id) = try DatasetRoutes.publicationAccess(request)
        let verifier = try await verifier(for: id, access: access, request: request)
        let approvals = try await verifier.datasets.joins.read(for: access.workspace, base: id)
        let proposals = verifier.proposals
        let activePaths = approvals.filter { $0.status == .approved }
        let names = proposals.map(\.target) + activePaths.map { $0.candidate.path.target }
        let targets = try await verifier.targets(for: names, on: request.eventLoop)
        var candidates: [VerifiedJoin] = []
        var seen: Set<String> = []
        for proposal in proposals {
            if let result = try await recheck(proposal, verifier: verifier, targets: targets, request: request),
               seen.insert(result.id).inserted {
                candidates.append(result)
            }
        }
        var stale: Set<String> = []
        for approved in activePaths {
            let old = approved.candidate
            let current = try await recheck(old.path, verifier: verifier, targets: targets, request: request)
            if current?.evidenceRevision != old.evidenceRevision { stale.insert(approved.revision) }
        }
        let updated = try await verifier.datasets.joins.invalidate(stale, for: access.workspace, base: id) {
            try session.requireActive()
            try verifier.datasets.requireCurrent(verifier.connection, access: access)
        }
        return Review(candidates: candidates, approvals: updated)
    }

    private func recheck(_ path: JoinPath, verifier: JoinVerification,
                         targets: [MySQLCatalogDiscovery.SourceName: MySQLCatalogDiscovery.Source],
                         request: Request) async throws -> VerifiedJoin? {
        do {
            return try await verifier.verify(path, against: targets[path.target], on: request.eventLoop)
        } catch let problem as APIProblem where problem.status == .unprocessableEntity || problem.code == "join_evidence_changed" {
            return nil
        }
    }

    private func verify(_ request: Request) async throws -> VerifiedJoin {
        let (access, session, id) = try DatasetRoutes.publicationAccess(request)
        guard let path = try? request.content.decode(JoinPath.self), path.isComplete else { throw JoinVerification.invalid }
        let verifier = try await verifier(for: id, access: access, request: request)
        let targets = try await verifier.targets(for: [path.target], on: request.eventLoop)
        let candidate = try await verifier.verify(path, against: targets[path.target], on: request.eventLoop)
        try session.requireActive()
        try verifier.datasets.requireCurrent(verifier.connection, access: access)
        return candidate
    }

    private func approve(_ request: Request) async throws -> JoinApproval {
        let (access, session, id) = try DatasetRoutes.publicationAccess(request)
        guard let input = try? request.content.decode(ApprovalInput.self), input.path.isComplete,
              (1...240).contains(input.baseGrain.unicodeScalars.count),
              !input.baseGrain.allSatisfy(\.isWhitespace) else { throw JoinVerification.invalid }
        let verifier = try await verifier(for: id, access: access, request: request)
        let targets = try await verifier.targets(for: [input.path.target], on: request.eventLoop)
        let candidate = try await verifier.verify(input.path, against: targets[input.path.target], on: request.eventLoop)
        guard candidate.evidenceRevision == input.evidenceRevision else { throw JoinVerification.changed }
        guard candidate.direction == input.direction, candidate.relationship == input.relationship else {
            throw APIProblem(.unprocessableEntity, code: "join_relationship_unverified",
                             message: "The selected direction and relationship must match the verified keys.")
        }
        let approval = JoinApproval(candidate: candidate, baseGrain: input.baseGrain, joinType: input.joinType)
        return try await verifier.datasets.joins.approve(approval, replacing: input.expectedRevision, for: access.workspace, base: id) {
            try session.requireActive()
            try verifier.datasets.requireCurrent(verifier.connection, access: access)
        }
    }

    private func verifier(for id: DiscoveredDatasetID, access: WorkspaceAccess, request: Request) async throws -> JoinVerification {
        let datasets = try self.datasets.mysqlCuration(for: access.workspace)
        let (base, connection) = try await datasets.discoveredSource(id, for: access, includeKeys: true, on: request.eventLoop)
        return JoinVerification(base: base, connection: connection, datasets: datasets)
    }
}
