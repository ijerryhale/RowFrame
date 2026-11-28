import RowFrameCore
import Vapor

struct PivotRoutes: Sendable {
    let jobs: PivotJobs
    let datasets: WorkspaceDatasets

    init(datasets: WorkspaceDatasets) {
        self.datasets = datasets
        jobs = PivotJobs(datasets: datasets)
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
        let dataset = try await datasets.resolve(input.datasetId, for: access, on: request.eventLoop)
        let plan = try plan(input, dataset: dataset)
        let session = try request.auth.require(BrowserSession.self)
        return try await jobs.start(plan, session: session, access: access, database: requireDatabase(dataset.source),
                                    on: request.eventLoop, logger: request.logger)
    }

    func validateReportPivot(_ input: PivotRequest, access: WorkspaceAccess, on loop: any EventLoop) async throws {
        let dataset = try await datasets.resolve(input.datasetId, for: access, on: loop)
        try validateReportPivot(input, dataset: dataset)
    }

    func validateReportPivot(_ input: PivotRequest, dataset: AuthorizedDataset) throws {
        _ = try plan(input, dataset: dataset)
    }

    private func plan(_ input: PivotRequest, dataset: AuthorizedDataset) throws -> MySQLPivotPlan {
        let definition = try input.definition()
        do {
            return try MySQLPivotPlan(definition, dataset: dataset)
        } catch let error as PivotValidationError {
            throw Self.validationProblem(error, definition: definition, dataset: dataset)
        } catch MySQLReadFailure.invalidFilter(let field) {
            let index = definition.filters.firstIndex { $0.fieldID == field }
            let detail = APIErrorBody.Detail(
                path: index.map { "/filters/\($0)" } ?? "/filters",
                message: "The value cannot be represented by the dataset field."
            )
            throw APIProblem(.unprocessableEntity, code: "invalid_pivot", message: detail.message, details: [detail])
        } catch MySQLReadFailure.invalidInput(let id) {
            throw Self.inputProblem(.unprocessableEntity, code: "invalid_pivot", id: id, definition: definition,
                                    message: "Choose an approved input value.")
        } catch MySQLReadFailure.deniedInput(let id) {
            throw Self.inputProblem(.forbidden, code: "input_forbidden", id: id, definition: definition,
                                    message: "This account cannot use the selected input value.")
        } catch MySQLReadFailure.invalidPlan {
            throw APIProblem(.serviceUnavailable, code: "dataset_unavailable", message: "The dataset definition could not be used.")
        }
    }

    private static func inputProblem(
        _ status: HTTPResponseStatus, code: String, id: InputID, definition: PivotDefinition, message: String
    ) -> APIProblem {
        let path = definition.inputs.firstIndex { $0.inputID == id }.map { "/inputs/\($0)/value" } ?? "/inputs"
        return APIProblem(status, code: code, message: message, details: [.init(path: path, message: message)])
    }

    private func state(_ request: Request) async throws -> PivotJobStatus {
        let (id, session, access) = try queryIdentity(request)
        return try await jobs.state(id, session: session, access: access, on: request.eventLoop)
    }

    private func cancel(_ request: Request) async throws -> HTTPStatus {
        let (id, session, access) = try queryIdentity(request)
        try await jobs.cancel(id, session: session, access: access, on: request.eventLoop)
        return .noContent
    }

    private func queryIdentity(_ request: Request) throws -> (String, BrowserSession, WorkspaceAccess) {
        let access = try request.auth.require(WorkspaceAccess.self)
        guard datasets.hasDatasetGrant(access) else {
            throw APIProblem(.forbidden, code: "dataset_forbidden", message: "This account cannot read the dataset.")
        }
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
        let dataset = try await datasets.resolve(request.parameters.get("datasetId"), for: access, on: request.eventLoop)
        let field = FieldID(try request.parameters.require("fieldId"))
        guard dataset.catalog.fields.contains(where: { $0.id == field }), dataset.published.fields[field] != nil else {
            throw APIProblem(.notFound, code: "field_not_found", message: "Searchable field not found.")
        }
        let plan: MySQLMemberSearch
        do {
            let parameters = try request.query.decode(SearchParameters.self)
            plan = try MySQLMemberSearch(field: field, query: parameters.q ?? "", cursor: parameters.cursor,
                                         limit: parameters.limit ?? 25, owner: session.id, dataset: dataset)
        } catch {
            throw APIProblem(.badRequest, code: "invalid_member_search", message: "Check the search text, limit, and cursor.")
        }
        do {
            return try await jobs.search(plan, session: session, access: access, database: requireDatabase(dataset.source), on: request.eventLoop, logger: request.logger)
        } catch let problem as APIProblem {
            throw problem
        } catch MySQLReadFailure.timedOut {
            try session.requireActive()
            throw APIProblem(.gatewayTimeout, code: "query_timeout", message: "The member search exceeded its time limit.")
        } catch MySQLReadFailure.sourceChanged {
            try session.requireActive()
            throw WorkspaceDatasets.sourceUnavailable
        } catch {
            try session.requireActive()
            throw APIProblem(.serviceUnavailable, code: "query_failed", message: "The database could not complete the member search.")
        }
    }

    private func requireDatabase(_ source: WorkspaceMySQLSource) throws -> MySQLFixtureDatabase {
        do {
            return try datasets.profiles.database(for: source)
        } catch {
            throw MySQLProfileError.queryUnavailable
        }
    }

    private static func validationProblem(
        _ error: PivotValidationError, definition: PivotDefinition, dataset: AuthorizedDataset
    ) -> APIProblem {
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
            message = dataset.isDiscovered
                ? "A selected field is unavailable or no longer supports this placement. Choose from the current dataset fields."
                : "Check the field and its placement against the dataset catalog."
        case .noMeasures, .unknownMeasure, .duplicateMeasure, .unsupportedAggregation:
            path = "/measures"
            message = dataset.isDiscovered
                ? "Choose a measure from the current dataset. A saved measure may depend on a column that changed."
                : "Choose supported measures from the dataset catalog."
        case .emptyFilter, .wrongValueType(.filter, _, _), .malformedValue(.filter):
            path = "/filters"
            message = "Check the filter values and their field types."
        case .missingInput(let id):
            path = "/inputs"
            let label = dataset.catalog.inputs.first { $0.id == id }?.label ?? id.rawValue
            message = "Choose or enter a value for \(label)."
        case .unknownInput, .duplicateInput, .wrongValueType(.input, _, _), .malformedValue(.input):
            path = "/inputs"
            message = "Check the inputs against the dataset catalog."
        case .wrongDataset:
            path = "/datasetId"
            message = "Choose an approved dataset."
        }
        return APIProblem(.unprocessableEntity, code: "invalid_pivot", message: message, details: [.init(path: path, message: message)])
    }
}
