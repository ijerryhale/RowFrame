//
//  PivotJobs.swift
//  RowFrame
//
//  Copyright (c) 2026 Jerry Hale.
//
//  This file is part of RowFrame and is licensed under the GNU Affero
//  General Public License, version 3 only. See LICENSE for the full text.
//
//  SPDX-License-Identifier: AGPL-3.0-only
//

import Vapor

struct PivotJobStatus: Content {
    enum State: String, Codable, Sendable { case queued, running, cancelled, failed, completed }

    let queryId: String
    let status: State
    var result: PivotResult? = nil
    var error: APIErrorBody? = nil
    var resultProof: String? = nil
}

actor PivotJobs {
    private static let maxConcurrentReads = 8
    private static let pivotDeadline = Duration.seconds(6)

    private struct Entry: PivotJobCacheEntry {
        let owner: String
        let reportScope: UUID?
        let permissions: PivotPermissions
        let proofBinding: Data
        let sessionExpiresAt: ContinuousClock.Instant
        let work: MySQLReadControl
        let diagnostics: PivotDiagnostics
        var response: PivotJobStatus
        var executionStarted: ContinuousClock.Instant?
        var finishedAt: ContinuousClock.Instant?
    }

    private let datasets: WorkspaceDatasets
    private let proofs = PivotResultProofs()
    private var cache = PivotJobCache<Entry>()
    private var directReads: [UUID: (owner: String, work: MySQLReadControl)] = [:]
    private var activeReads = 0

    init(datasets: WorkspaceDatasets) {
        self.datasets = datasets
    }

    func start(
        _ plan: MySQLPivotPlan, definition: PivotRequest, session: BrowserSession, reportScope: UUID?,
        access: WorkspaceAccess, database: MySQLFixtureDatabase,
        on loop: any EventLoop, diagnostics: PivotDiagnostics
    ) async throws -> PivotJobStatus {
        try session.requireActive()
        guard try await isCurrent(plan.permissions, access: access, on: loop) else {
            throw APIProblem(.conflict, code: "row_permissions_changed", message: "Workspace query settings changed. Run the pivot again.")
        }
        try session.requireActive()
        let owner = session.id
        let id = UUID().uuidString.lowercased()
        let proofBinding = try PivotResultProofs.binding(queryID: id, definition: definition, session: session)
        cache.prune(at: .now)
        try admit()
        supersede(owner: owner, reportScope: reportScope)
        let work = MySQLReadControl()
        let response = PivotJobStatus(queryId: id, status: .queued)
        cache.insert(Entry(owner: owner, reportScope: reportScope, permissions: plan.permissions,
                           proofBinding: proofBinding, sessionExpiresAt: session.expiresAt, work: work,
                           diagnostics: diagnostics, response: response), id: id)
        diagnostics.accepted(queryID: id)
        Task { await run(id, work: work, plan: plan, database: database, on: loop) }
        return response
    }

    func search(
        _ plan: MySQLMemberSearch, session: BrowserSession, access: WorkspaceAccess, database: MySQLFixtureDatabase,
        on loop: any EventLoop, logger: Logger
    ) async throws -> MemberPage {
        try session.requireActive()
        try await requireCurrentSearch(plan.permissions, access: access, on: loop)
        try session.requireActive()
        try admit()
        let id = UUID()
        let work = MySQLReadControl()
        directReads[id] = (session.id, work)
        defer {
            directReads.removeValue(forKey: id)
            activeReads -= 1
        }
        let page = try await database.search(plan, on: loop, logger: logger, control: work)
        try session.requireActive()
        try await requireCurrentSearch(plan.permissions, access: access, on: loop)
        try session.requireActive()
        return page
    }

    func profile(
        _ plan: MySQLFieldProfile, session: BrowserSession, access: WorkspaceAccess, database: MySQLFixtureDatabase?,
        on loop: any EventLoop, logger: Logger
    ) async throws -> FieldProfileResponse {
        try session.requireActive()
        guard try await isCurrent(plan.permissions, access: access, on: loop) else { throw Self.profileChanged }
        try session.requireActive()
        guard let database else { return .unavailable(.sourceUnavailable) }
        do {
            try admit()
        } catch {
            return .unavailable(.busy)
        }
        let id = UUID()
        let work = MySQLReadControl()
        directReads[id] = (session.id, work)
        let budget = Duration.milliseconds(MySQLFieldProfile.statementMilliseconds)
        let deadline = ContinuousClock.now.advanced(by: budget)
        let timeout = Task {
            do {
                try await Task.sleep(until: deadline, clock: .continuous)
                await work.cancel()
            } catch is CancellationError {
                return
            }
        }
        defer {
            timeout.cancel()
            directReads.removeValue(forKey: id)
            activeReads -= 1
        }
        let result: FieldProfileResponse
        do {
            let sample = try await database.profile(plan, on: loop, logger: logger, control: work)
            result = ContinuousClock.now < deadline ? sample : .unavailable(.timeout)
        } catch MySQLReadFailure.timedOut {
            result = .unavailable(.timeout)
        } catch {
            result = .unavailable(ContinuousClock.now < deadline ? .sourceUnavailable : .timeout)
        }
        timeout.cancel()
        try session.requireActive()
        guard try await isCurrent(plan.permissions, access: access, on: loop) else { throw Self.profileChanged }
        try session.requireActive()
        return result
    }

    func state(_ id: String, session: BrowserSession, access: WorkspaceAccess, on loop: any EventLoop) async throws -> PivotJobStatus {
        try session.requireActive()
        cache.prune(at: .now)
        return try await entry(id, session: session, access: access, on: loop).response
    }

    func verifyResult(_ id: String, proof: String, definition: PivotRequest, session: BrowserSession,
                      access: WorkspaceAccess, on loop: any EventLoop) async throws -> Int64 {
        try session.requireActive()
        let binding = try PivotResultProofs.binding(queryID: id, definition: definition, session: session)
        guard let authorization = proofs.open(proof, for: binding, now: .now),
              let dataset = try await currentDataset(definition.datasetId, access: access, on: loop),
              try proofs.matches(authorization, permissions: dataset.permissions) else {
            throw Self.proofUnavailable
        }
        // Fixture bindings are static, so resolving one cannot detect SQL grant removal by itself.
        if let columns = authorization.fixtureColumns {
            let source = dataset.source
            let parameters = MySQLCatalogDiscovery.Parameters(schema: source.view.schema, source: source.view.view, cursor: nil, limit: 1)
            let page = try await datasets.discover(source.connection) { try await $0.read(parameters, includeKeys: false, on: loop) }
            guard let metadata = page.sources.first, metadata.kind == .view,
                  Set(columns).isSubset(of: Set(metadata.columns.map(\.name))),
                  let current = try await currentDataset(definition.datasetId, access: access, on: loop),
                  try proofs.matches(authorization, permissions: current.permissions) else {
                throw Self.proofUnavailable
            }
        }
        try session.requireActive()
        let remaining = proofs.remaining(authorization, now: .now)
        guard remaining > .zero else { throw Self.proofUnavailable }
        let (seconds, attoseconds) = remaining.components
        return seconds * 1_000 + attoseconds / 1_000_000_000_000_000
    }

    func cancel(_ id: String, session: BrowserSession, access: WorkspaceAccess, on loop: any EventLoop, requestID: UUID) async throws {
        try session.requireActive()
        cache.prune(at: .now)
        switch try await entry(id, session: session, access: access, on: loop).response.status {
        case .queued, .running:
            PivotDiagnostics.cancel(requestID: requestID, queryID: id)
            terminate(id, status: .cancelled, reason: .requested)
        case .cancelled:
            PivotDiagnostics.cancel(requestID: requestID, queryID: id)
        case .completed, .failed:
            throw APIProblem(.conflict, code: "query_finished", message: "The query already finished.")
        }
    }

    func endSession(owner: String) {
        for (id, entry) in cache.entries where entry.owner == owner {
            terminate(id, status: .cancelled, reason: .sessionEnded)
            cache[id] = nil
        }
        for read in directReads.values where read.owner == owner {
            Task { await read.work.cancel() }
        }
    }

    private func supersede(owner: String, reportScope: UUID?) {
        for (id, entry) in cache.entries where entry.owner == owner && entry.reportScope == reportScope && entry.finishedAt == nil {
            terminate(id, status: .cancelled, reason: .superseded)
        }
    }

    private func run(
        _ id: String, work: MySQLReadControl, plan: MySQLPivotPlan,
        database: MySQLFixtureDatabase, on loop: any EventLoop
    ) async {
        defer { activeReads -= 1 }
        guard cache[id]?.response.status == .queued else { return }
        cache[id]?.response = .init(queryId: id, status: .running)
        let started = ContinuousClock.now
        cache[id]?.executionStarted = started

        let expires = started.advanced(by: Self.pivotDeadline)
        let deadline = Task {
            do {
                try await Task.sleep(until: expires, clock: .continuous)
                terminate(id, status: .failed, reason: .serviceDeadline, error: Self.timeout)
            } catch is CancellationError {
                return
            }
        }
        defer { deadline.cancel() }

        let response: PivotJobStatus
        var reason: PivotDiagnostics.Reason?
        var counts: PivotDiagnostics.Counts?
        do {
            let reading = try await database.read(plan, on: loop, logger: PivotDiagnostics.logger, control: work)
            guard let entry = cache[id], entry.response.status == .running else { return }
            counts = reading.counts
            guard let proof = try proofs.issue(for: entry.proofBinding, permissions: entry.permissions,
                                               fixtureColumns: plan.fixtureReadColumns, completedAt: .now,
                                               sessionExpiresAt: entry.sessionExpiresAt) else { throw Self.proofUnavailable }
            response = .init(queryId: id, status: .completed, result: reading.result, resultProof: proof)
        } catch MySQLReadFailure.timedOut {
            reason = .databaseTimeout
            response = .init(queryId: id, status: .failed, error: Self.timeout)
        } catch MySQLReadFailure.sourceChanged {
            reason = .sourceChanged
            response = .init(queryId: id, status: .failed, error: .init(
                code: "dataset_source_changed", message: "The source columns or grants changed. Reopen the dataset and check its fields."
            ))
        } catch let failure as PivotBudgetFailure {
            reason = .resultBudget
            response = .init(queryId: id, status: .failed, error: failure.errorBody)
        } catch MySQLReadFailure.currencyScopeRequired {
            reason = .currencyScope
            response = .init(queryId: id, status: .failed, error: .init(
                code: "currency_scope_required", message: "Filter to a single known currency or choose an approved normalized measure."
            ))
        } catch MySQLReadFailure.joinFanOut {
            reason = .joinFanOut
            response = .init(queryId: id, status: .failed, error: .init(
                code: "join_fanout", message: "An attached join target contains repeated keys. Review the join before running the report."
            ))
        } catch {
            reason = .queryFailed
            response = .init(queryId: id, status: .failed, error: .init(
                code: "query_failed", message: "The database could not complete the pivot."
            ))
        }
        guard cache[id]?.response.status == .running else { return }
        guard ContinuousClock.now < expires else {
            terminate(id, status: .failed, reason: .serviceDeadline, error: Self.timeout)
            return
        }
        finish(response, reason: reason, counts: counts)
    }

    private func finish(_ response: PivotJobStatus, reason: PivotDiagnostics.Reason?, counts: PivotDiagnostics.Counts? = nil) {
        let id = response.queryId
        guard let entry = cache[id], entry.finishedAt == nil else { return }
        cache[id]?.response = response
        cache[id]?.finishedAt = .now
        entry.diagnostics.terminal(queryID: id, status: response.status, executionStarted: entry.executionStarted,
                                   reason: reason, counts: counts)
    }

    private func terminate(_ id: String, status: PivotJobStatus.State, reason: PivotDiagnostics.Reason, error: APIErrorBody? = nil) {
        guard let entry = cache[id], entry.finishedAt == nil else { return }
        finish(.init(queryId: id, status: status, error: error), reason: reason)
        Task { await entry.work.cancel() }
    }

    private func admit() throws {
        guard activeReads < Self.maxConcurrentReads else {
            throw APIProblem(.serviceUnavailable, code: "query_busy", message: "The database is busy. Try again.")
        }
        activeReads += 1
    }

    private func isCurrent(_ permissions: PivotPermissions, access: WorkspaceAccess, on loop: any EventLoop) async throws -> Bool {
        try await currentDataset(permissions.dataset, access: access, on: loop)?.permissions == permissions
    }

    private func currentDataset(_ id: String, access: WorkspaceAccess, on loop: any EventLoop) async throws -> AuthorizedDataset? {
        do {
            return try await datasets.resolve(id, for: access, on: loop)
        } catch let problem as APIProblem where [.notFound, .forbidden, .unprocessableEntity].contains(problem.status) {
            return nil
        }
    }

    private func requireCurrentSearch(_ permissions: PivotPermissions, access: WorkspaceAccess, on loop: any EventLoop) async throws {
        guard try await isCurrent(permissions, access: access, on: loop) else {
            throw APIProblem(.badRequest, code: "invalid_member_search", message: "Workspace query settings changed. Start the search again.")
        }
    }

    private func entry(_ id: String, session: BrowserSession, access: WorkspaceAccess, on loop: any EventLoop) async throws -> Entry {
        guard let entry = cache[id], entry.owner == session.id else { throw Self.notFound }
        guard try await isCurrent(entry.permissions, access: access, on: loop) else {
            terminate(id, status: .cancelled, reason: .accessChanged)
            cache[id] = nil
            throw Self.notFound
        }
        try session.requireActive()
        guard let current = cache[id] else { throw Self.notFound }
        return current
    }

    private static let timeout = APIErrorBody(code: "query_timeout", message: "The query exceeded its time limit.")
    private static let profileChanged = APIProblem(.conflict, code: "row_permissions_changed",
                                                   message: "Workspace query settings changed. Request the estimates again.")
    private static let notFound = APIProblem(.notFound, code: "query_not_found", message: "Query not found.")
    static let proofUnavailable = APIProblem(.notFound, code: "result_proof_unavailable",
                                             message: "The completed result can no longer be verified.")
}
