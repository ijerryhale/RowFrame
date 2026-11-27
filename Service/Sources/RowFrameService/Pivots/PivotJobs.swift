import Vapor

struct PivotJobStatus: Content {
    enum State: String, Codable, Sendable { case queued, running, cancelled, failed, completed }

    let queryId: String
    let status: State
    var result: PivotResult? = nil
    var error: APIErrorBody? = nil
}

actor PivotJobs {
    private struct Entry {
        let owner: String
        let permissions: PivotPermissions
        let work: MySQLReadControl
        var response: PivotJobStatus
        var finishedAt: ContinuousClock.Instant?
    }

    private let rowPolicy: FixtureRowPolicy
    private let profiles: WorkspaceMySQLProfiles
    private var entries: [String: Entry] = [:]
    private var searches: [UUID: (owner: String, work: MySQLReadControl)] = [:]
    private var activeReads = 0

    init(rowPolicy: FixtureRowPolicy, profiles: WorkspaceMySQLProfiles) {
        self.rowPolicy = rowPolicy
        self.profiles = profiles
    }

    func start(
        _ plan: MySQLPivotPlan, session: BrowserSession, access: WorkspaceAccess, database: MySQLFixtureDatabase,
        on loop: any EventLoop, logger: Logger
    ) throws -> PivotJobStatus {
        try session.requireActive()
        guard try isCurrent(plan.permissions, access: access) else {
            throw APIProblem(.conflict, code: "row_permissions_changed", message: "Workspace query settings changed. Run the pivot again.")
        }
        let owner = session.id
        prune()
        try admit()
        cancelAll(owner: owner)
        if entries.count == 64 {
            let oldest = entries.compactMap { id, entry in entry.finishedAt.map { (id, $0) } }
                .min { $0.1 < $1.1 }
            if let (id, _) = oldest { entries.removeValue(forKey: id) }
        }

        let id = UUID().uuidString.lowercased()
        let work = MySQLReadControl()
        let response = PivotJobStatus(queryId: id, status: .queued)
        entries[id] = Entry(owner: owner, permissions: plan.permissions, work: work, response: response)
        Task { await run(id, work: work, plan: plan, database: database, on: loop, logger: logger) }
        return response
    }

    func search(
        _ plan: MySQLMemberSearch, session: BrowserSession, access: WorkspaceAccess, database: MySQLFixtureDatabase,
        on loop: any EventLoop, logger: Logger
    ) async throws -> MemberPage {
        try session.requireActive()
        try requireCurrentSearch(plan.permissions, access: access)
        try admit()
        let id = UUID()
        let work = MySQLReadControl()
        searches[id] = (session.id, work)
        defer {
            searches.removeValue(forKey: id)
            activeReads -= 1
        }
        let page = try await database.search(plan, on: loop, logger: logger, control: work)
        try session.requireActive()
        try requireCurrentSearch(plan.permissions, access: access)
        return page
    }

    func state(_ id: String, session: BrowserSession, access: WorkspaceAccess) throws -> PivotJobStatus {
        try session.requireActive()
        prune()
        return try entry(id, owner: session.id, access: access).response
    }

    func cancel(_ id: String, session: BrowserSession, access: WorkspaceAccess) throws {
        try session.requireActive()
        prune()
        switch try entry(id, owner: session.id, access: access).response.status {
        case .queued, .running:
            terminate(id, status: .cancelled)
        case .cancelled:
            break
        case .completed, .failed:
            throw APIProblem(.conflict, code: "query_finished", message: "The query already finished.")
        }
    }

    func endSession(owner: String) {
        for (id, entry) in entries where entry.owner == owner {
            terminate(id, status: .cancelled)
            entries.removeValue(forKey: id)
        }
        for search in searches.values where search.owner == owner {
            Task { await search.work.cancel() }
        }
    }

    private func cancelAll(owner: String) {
        for (id, entry) in entries where entry.owner == owner && entry.finishedAt == nil {
            terminate(id, status: .cancelled)
        }
    }

    private func run(
        _ id: String, work: MySQLReadControl, plan: MySQLPivotPlan,
        database: MySQLFixtureDatabase, on loop: any EventLoop, logger: Logger
    ) async {
        defer { activeReads -= 1 }
        guard entries[id]?.response.status == .queued else { return }
        entries[id]?.response = .init(queryId: id, status: .running)

        let deadline = Task {
            do {
                try await Task.sleep(for: .seconds(6))
                terminate(id, status: .failed, error: Self.timeout)
            } catch is CancellationError {
                return
            }
        }
        defer { deadline.cancel() }

        let response: PivotJobStatus
        do {
            let result = try await database.read(plan, on: loop, logger: logger, control: work)
            response = .init(queryId: id, status: .completed, result: result)
        } catch MySQLReadFailure.timedOut {
            response = .init(queryId: id, status: .failed, error: Self.timeout)
        } catch MySQLReadFailure.resultTooLarge {
            response = .init(queryId: id, status: .failed, error: .init(
                code: "result_too_large", message: "The pivot exceeds the result limits. Add filters or remove an axis field."
            ))
        } catch {
            response = .init(queryId: id, status: .failed, error: .init(
                code: "query_failed", message: "The database could not complete the pivot."
            ))
        }
        guard entries[id]?.response.status == .running else { return }
        entries[id]?.response = response
        entries[id]?.finishedAt = .now
    }

    private func terminate(_ id: String, status: PivotJobStatus.State, error: APIErrorBody? = nil) {
        guard let entry = entries[id], entry.finishedAt == nil else { return }
        entries[id]?.response = .init(queryId: id, status: status, error: error)
        entries[id]?.finishedAt = .now
        Task { await entry.work.cancel() }
    }

    private func admit() throws {
        guard activeReads < 8 else {
            throw APIProblem(.serviceUnavailable, code: "query_busy", message: "The database is busy. Try again.")
        }
        activeReads += 1
    }

    private func isCurrent(_ permissions: PivotPermissions, access: WorkspaceAccess) throws -> Bool {
        let source: WorkspaceMySQLSource
        do {
            source = try profiles.source(for: access.workspace, dataset: permissions.dataset)
        } catch {
            throw MySQLProfileError.queryUnavailable
        }
        return try rowPolicy.permissions(for: access, dataset: permissions.dataset, sourceRevision: source.revision) == permissions
    }

    private func requireCurrentSearch(_ permissions: PivotPermissions, access: WorkspaceAccess) throws {
        guard try isCurrent(permissions, access: access) else {
            throw APIProblem(.badRequest, code: "invalid_member_search", message: "Workspace query settings changed. Start the search again.")
        }
    }

    private func entry(_ id: String, owner: String, access: WorkspaceAccess) throws -> Entry {
        guard let entry = entries[id], entry.owner == owner else { throw Self.notFound }
        guard try isCurrent(entry.permissions, access: access) else {
            terminate(id, status: .cancelled)
            entries.removeValue(forKey: id)
            throw Self.notFound
        }
        return entry
    }

    private func prune() {
        let cutoff = ContinuousClock.now.advanced(by: .seconds(-300))
        entries = entries.filter { _, entry in entry.finishedAt.map { $0 >= cutoff } ?? true }
    }

    private static let timeout = APIErrorBody(code: "query_timeout", message: "The query exceeded its time limit.")
    private static let notFound = APIProblem(.notFound, code: "query_not_found", message: "Query not found.")
}
