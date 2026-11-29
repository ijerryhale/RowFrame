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
}

actor PivotJobs {
    private static let maxConcurrentReads = 8
    private static let pivotDeadline = Duration.seconds(6)

    private struct Entry {
        let owner: String
        let reportScope: UUID?
        let permissions: PivotPermissions
        let work: MySQLReadControl
        let diagnostics: PivotDiagnostics
        var response: PivotJobStatus
        var executionStarted: ContinuousClock.Instant?
        var finishedAt: ContinuousClock.Instant?
    }

    private let datasets: WorkspaceDatasets
    private var entries: [String: Entry] = [:]
    private var directReads: [UUID: (owner: String, work: MySQLReadControl)] = [:]
    private var activeReads = 0

    init(datasets: WorkspaceDatasets) {
        self.datasets = datasets
    }

    func start(
        _ plan: MySQLPivotPlan, session: BrowserSession, reportScope: UUID?, access: WorkspaceAccess, database: MySQLFixtureDatabase,
        on loop: any EventLoop, diagnostics: PivotDiagnostics
    ) async throws -> PivotJobStatus {
        try session.requireActive()
        guard try await isCurrent(plan.permissions, access: access, on: loop) else {
            throw APIProblem(.conflict, code: "row_permissions_changed", message: "Workspace query settings changed. Run the pivot again.")
        }
        try session.requireActive()
        let owner = session.id
        prune()
        try admit()
        supersede(owner: owner, reportScope: reportScope)
        if entries.count == 64 {
            let oldest = entries.compactMap { id, entry in entry.finishedAt.map { (id, $0) } }
                .min { $0.1 < $1.1 }
            if let (id, _) = oldest { entries.removeValue(forKey: id) }
        }

        let id = UUID().uuidString.lowercased()
        let work = MySQLReadControl()
        let response = PivotJobStatus(queryId: id, status: .queued)
        entries[id] = Entry(owner: owner, reportScope: reportScope, permissions: plan.permissions, work: work,
                            diagnostics: diagnostics, response: response)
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
        prune()
        return try await entry(id, session: session, access: access, on: loop).response
    }

    func cancel(_ id: String, session: BrowserSession, access: WorkspaceAccess, on loop: any EventLoop, requestID: UUID) async throws {
        try session.requireActive()
        prune()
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
        for (id, entry) in entries where entry.owner == owner {
            terminate(id, status: .cancelled, reason: .sessionEnded)
            entries.removeValue(forKey: id)
        }
        for read in directReads.values where read.owner == owner {
            Task { await read.work.cancel() }
        }
    }

    private func supersede(owner: String, reportScope: UUID?) {
        for (id, entry) in entries where entry.owner == owner && entry.reportScope == reportScope && entry.finishedAt == nil {
            terminate(id, status: .cancelled, reason: .superseded)
        }
    }

    private func run(
        _ id: String, work: MySQLReadControl, plan: MySQLPivotPlan,
        database: MySQLFixtureDatabase, on loop: any EventLoop
    ) async {
        defer { activeReads -= 1 }
        guard entries[id]?.response.status == .queued else { return }
        entries[id]?.response = .init(queryId: id, status: .running)
        let started = ContinuousClock.now
        entries[id]?.executionStarted = started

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
            counts = reading.counts
            response = .init(queryId: id, status: .completed, result: reading.result)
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
        guard entries[id]?.response.status == .running else { return }
        guard ContinuousClock.now < expires else {
            terminate(id, status: .failed, reason: .serviceDeadline, error: Self.timeout)
            return
        }
        finish(response, reason: reason, counts: counts)
    }

    private func finish(_ response: PivotJobStatus, reason: PivotDiagnostics.Reason?, counts: PivotDiagnostics.Counts? = nil) {
        let id = response.queryId
        guard let entry = entries[id], entry.finishedAt == nil else { return }
        entries[id]?.response = response
        entries[id]?.finishedAt = .now
        entry.diagnostics.terminal(queryID: id, status: response.status, executionStarted: entry.executionStarted,
                                   reason: reason, counts: counts)
    }

    private func terminate(_ id: String, status: PivotJobStatus.State, reason: PivotDiagnostics.Reason, error: APIErrorBody? = nil) {
        guard let entry = entries[id], entry.finishedAt == nil else { return }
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
        do {
            return try await datasets.resolve(permissions.dataset, for: access, on: loop).permissions == permissions
        } catch let problem as APIProblem where [.notFound, .forbidden, .unprocessableEntity].contains(problem.status) {
            return false
        }
    }

    private func requireCurrentSearch(_ permissions: PivotPermissions, access: WorkspaceAccess, on loop: any EventLoop) async throws {
        guard try await isCurrent(permissions, access: access, on: loop) else {
            throw APIProblem(.badRequest, code: "invalid_member_search", message: "Workspace query settings changed. Start the search again.")
        }
    }

    private func entry(_ id: String, session: BrowserSession, access: WorkspaceAccess, on loop: any EventLoop) async throws -> Entry {
        guard let entry = entries[id], entry.owner == session.id else { throw Self.notFound }
        guard try await isCurrent(entry.permissions, access: access, on: loop) else {
            terminate(id, status: .cancelled, reason: .accessChanged)
            entries.removeValue(forKey: id)
            throw Self.notFound
        }
        try session.requireActive()
        guard let current = entries[id] else { throw Self.notFound }
        return current
    }

    private func prune() {
        let cutoff = ContinuousClock.now.advanced(by: .seconds(-300))
        entries = entries.filter { _, entry in entry.finishedAt.map { $0 >= cutoff } ?? true }
    }

    private static let timeout = APIErrorBody(code: "query_timeout", message: "The query exceeded its time limit.")
    private static let profileChanged = APIProblem(.conflict, code: "row_permissions_changed",
                                                   message: "Workspace query settings changed. Request the estimates again.")
    private static let notFound = APIProblem(.notFound, code: "query_not_found", message: "Query not found.")
}
