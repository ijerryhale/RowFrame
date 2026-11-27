import RowFrameCore
import Vapor

struct PivotRoutes: Sendable {
    let jobs: PivotJobs
    private let rowPolicy: FixtureRowPolicy
    private let profiles: WorkspaceMySQLProfiles

    init(rowPolicy: FixtureRowPolicy) {
        let profiles = WorkspaceMySQLProfiles()
        self.rowPolicy = rowPolicy
        self.profiles = profiles
        jobs = PivotJobs(rowPolicy: rowPolicy, profiles: profiles)
    }

    func register(on signedIn: any RoutesBuilder) {
        signedIn.get("datasets", ":datasetId", "fields", ":fieldId", "members", use: members)
        signedIn.get("pivots", ":queryId", use: state)
        let writable = signedIn.grouped(RequireCSRF())
        writable.on(.POST, "pivots", body: .collect(maxSize: "32kb"), use: start)
        writable.delete("pivots", ":queryId", use: cancel)
    }

    private func start(_ request: Request) async throws -> Response {
        let input: PivotRequest
        do {
            input = try request.content.decode(PivotRequest.self)
        } catch {
            throw APIProblem(.unprocessableEntity, code: "invalid_pivot", message: "Check the pivot definition and value types.")
        }
        let receipt = try await start(input, for: request)
        let response = Response(status: .accepted)
        try response.content.encode(receipt)
        return response
    }

    func start(_ input: PivotRequest, for request: Request) async throws -> PivotJobStatus {
        let access = try request.auth.require(WorkspaceAccess.self)
        let (plan, source) = try authorizedPlan(input, access: access)
        let session = try request.auth.require(BrowserSession.self)
        return try await jobs.start(plan, session: session, access: access, database: requireDatabase(source), on: request.eventLoop, logger: request.logger)
    }

    func validateReportPivot(_ input: PivotRequest, access: WorkspaceAccess) throws {
        try withAuthorizedDefinition(input, access: access) { definition, catalog in
            _ = try rowPolicy.permissions(for: access, dataset: input.datasetId)
            try definition.validate(against: catalog)
            _ = try MySQLPivotPlan.filterConditions(for: definition)
        }
    }

    private func authorizedPlan(_ input: PivotRequest, access: WorkspaceAccess) throws -> (MySQLPivotPlan, WorkspaceMySQLSource) {
        try withAuthorizedDefinition(input, access: access) { definition, catalog in
            let source = try requireSource(for: access, dataset: input.datasetId)
            let permissions = try rowPolicy.permissions(for: access, dataset: input.datasetId, sourceRevision: source.revision)
            return (try MySQLPivotPlan(definition, catalog: catalog, source: source.view, permissions: permissions), source)
        }
    }

    private func withAuthorizedDefinition<Result>(
        _ input: PivotRequest, access: WorkspaceAccess,
        _ run: (PivotDefinition, DatasetDefinition) throws -> Result
    ) throws -> Result {
        let catalog = try access.dataset(input.datasetId)
        let definition = try input.definition()
        do {
            return try run(definition, catalog)
        } catch let error as PivotValidationError {
            throw Self.validationProblem(error, definition: definition)
        } catch MySQLReadFailure.invalidFilter(let field) {
            let index = definition.filters.firstIndex { $0.fieldID == field }
            let detail = APIErrorBody.Detail(
                path: index.map { "/filters/\($0)" } ?? "/filters",
                message: "The value cannot be represented by this fixture field."
            )
            throw APIProblem(.unprocessableEntity, code: "invalid_pivot", message: detail.message, details: [detail])
        }
    }

    private func state(_ request: Request) async throws -> PivotJobStatus {
        let (id, session, access) = try queryIdentity(request)
        return try await jobs.state(id, session: session, access: access)
    }

    private func cancel(_ request: Request) async throws -> HTTPStatus {
        let (id, session, access) = try queryIdentity(request)
        try await jobs.cancel(id, session: session, access: access)
        return .noContent
    }

    private func queryIdentity(_ request: Request) throws -> (String, BrowserSession, WorkspaceAccess) {
        let access = try request.auth.require(WorkspaceAccess.self)
        _ = try access.dataset(FixtureWorkspace.dataset.id.rawValue)
        let session = try request.auth.require(BrowserSession.self)
        return (try request.parameters.require("queryId"), session, access)
    }

    private struct SearchParameters: Content {
        let q: String?
        let cursor: String?
        let limit: Int?
    }

    private func members(_ request: Request) async throws -> MemberPage {
        let session = try request.auth.require(BrowserSession.self)
        let access = try request.auth.require(WorkspaceAccess.self)
        let catalog = try access.dataset(request.parameters.get("datasetId"))
        let field = FieldID(try request.parameters.require("fieldId"))
        guard catalog.fields.contains(where: { $0.id == field && $0.valueType == .member }),
              MySQLMemberSearch.supports(field) else {
            throw APIProblem(.notFound, code: "field_not_found", message: "Searchable field not found.")
        }
        let source = try requireSource(for: access, dataset: catalog.id.rawValue)
        let permissions = try rowPolicy.permissions(for: access, dataset: catalog.id.rawValue, sourceRevision: source.revision)
        let plan: MySQLMemberSearch
        do {
            let parameters = try request.query.decode(SearchParameters.self)
            plan = try MySQLMemberSearch(field: field, query: parameters.q ?? "", cursor: parameters.cursor,
                                         limit: parameters.limit ?? 25, owner: session.id, source: source.view, permissions: permissions)
        } catch {
            throw APIProblem(.badRequest, code: "invalid_member_search", message: "Check the search text, limit, and cursor.")
        }
        do {
            return try await jobs.search(plan, session: session, access: access, database: requireDatabase(source), on: request.eventLoop, logger: request.logger)
        } catch let problem as APIProblem {
            throw problem
        } catch MySQLReadFailure.timedOut {
            try session.requireActive()
            throw APIProblem(.gatewayTimeout, code: "query_timeout", message: "The member search exceeded its time limit.")
        } catch {
            try session.requireActive()
            throw APIProblem(.serviceUnavailable, code: "query_failed", message: "The database could not complete the member search.")
        }
    }

    private func requireSource(for access: WorkspaceAccess, dataset: String) throws -> WorkspaceMySQLSource {
        do {
            return try profiles.source(for: access.workspace, dataset: dataset)
        } catch {
            throw MySQLProfileError.queryUnavailable
        }
    }

    private func requireDatabase(_ source: WorkspaceMySQLSource) throws -> MySQLFixtureDatabase {
        do {
            return try profiles.database(for: source)
        } catch {
            throw MySQLProfileError.queryUnavailable
        }
    }

    private static func validationProblem(_ error: PivotValidationError, definition: PivotDefinition) -> APIProblem {
        let path: String
        let message: String
        switch error {
        case .unknownField(let id), .duplicateAxisField(let id), .invalidPlacement(let id, _):
            if let index = definition.rows.firstIndex(of: id) {
                path = "/rows/\(index)"
            } else if let index = definition.columns.firstIndex(of: id) {
                path = "/columns/\(index)"
            } else {
                path = "/filters"
            }
            message = "Check the field and its placement against the dataset catalog."
        case .noMeasures, .unknownMeasure, .duplicateMeasure, .unsupportedAggregation:
            path = "/measures"
            message = "Choose supported measures from the dataset catalog."
        case .emptyFilter, .wrongValueType(.filter, _, _), .malformedValue(.filter):
            path = "/filters"
            message = "Check the filter values and their field types."
        case .unknownInput, .duplicateInput, .missingInput, .wrongValueType(.input, _, _), .malformedValue(.input):
            path = "/inputs"
            message = "Check the inputs against the dataset catalog."
        case .wrongDataset:
            path = "/datasetId"
            message = "Choose an approved dataset."
        }
        return APIProblem(.unprocessableEntity, code: "invalid_pivot", message: message, details: [.init(path: path, message: message)])
    }
}
