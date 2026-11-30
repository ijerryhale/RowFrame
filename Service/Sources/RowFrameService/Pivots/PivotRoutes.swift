//
//  PivotRoutes.swift
//  RowFrame
//
//  Copyright (c) 2026 Jerry Hale.
//
//  This file is part of RowFrame and is licensed under the GNU Affero
//  General Public License, version 3 only. See LICENSE for the full text.
//
//  SPDX-License-Identifier: AGPL-3.0-only
//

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
        signedIn.on(.POST, "pivots", body: .collect(maxSize: "32kb"), use: start)
        signedIn.on(.POST, "pivots", ":queryId", "verify-result", body: .collect(maxSize: "40kb"), use: verifyResult)
        signedIn.on(.POST, "datasets", ":datasetId", "field-profile", body: .collect(maxSize: "32kb"), use: profile)
        signedIn.on(.POST, "datasets", ":datasetId", "fields", ":fieldId", "members", body: .collect(maxSize: "32kb"), use: filterMembers)
        signedIn.delete("pivots", ":queryId", use: cancel)
    }

    private func start(_ request: Request) async throws -> Response {
        let planningStarted = ContinuousClock.now
        let input: PivotRequest
        do {
            input = try request.content.decode(PivotRequest.self)
        } catch {
            throw APIProblem(.unprocessableEntity, code: "invalid_pivot", message: "Check the pivot definition and value types.")
        }
        let receipt = try await start(input, for: request, operation: .run, planningStarted: planningStarted)
        let response = Response(status: .accepted)
        try response.content.encode(receipt)
        return response
    }

    func start(_ input: PivotRequest, for request: Request, operation: PivotDiagnostics.Operation,
               planningStarted: ContinuousClock.Instant) async throws -> PivotJobStatus {
        let access = try request.auth.require(WorkspaceAccess.self)
        let scopeHeaders = request.headers["X-RowFrame-Report-Scope"]
        let reportScope: UUID?
        if scopeHeaders.isEmpty {
            reportScope = nil
        } else if scopeHeaders.count == 1, let scope = UUID(uuidString: scopeHeaders[0]) {
            reportScope = scope
        } else {
            throw APIProblem(.badRequest, code: "invalid_report_scope", message: "Provide one valid report scope UUID.")
        }
        let dataset = try await datasets.resolve(input.datasetId, for: access, on: request.eventLoop)
        let plan = try plan(input, dataset: dataset)
        if case .overBudget(let failure) = plan.execution {
            let error = failure.errorBody
            throw APIProblem(.unprocessableEntity, code: error.code, message: error.message, budget: failure)
        }
        let session = try request.auth.require(BrowserSession.self)
        return try await jobs.start(plan, definition: input, session: session, reportScope: reportScope, access: access,
                                    database: requireDatabase(dataset.source),
                                    on: request.eventLoop, diagnostics: .init(requestID: RequestCorrelation.id(for: request),
                                                                              operation: operation, planningStarted: planningStarted))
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
        return try withValidation(dataset: dataset, inputs: definition.inputs, definition: definition) {
            try MySQLPivotPlan(definition, dataset: dataset)
        }
    }

    private func withValidation<Result>(
        dataset: AuthorizedDataset, inputs: [PivotInput], definition: PivotDefinition? = nil,
        _ build: () throws -> Result
    ) throws -> Result {
        do {
            return try build()
        } catch let error as PivotValidationError {
            throw Self.validationProblem(error, definition: definition, inputs: inputs, dataset: dataset)
        } catch MySQLReadFailure.invalidFilter(let field) {
            let index = definition?.filters.firstIndex { $0.fieldID == field }
            let detail = APIErrorBody.Detail(
                path: index.map { "/filters/\($0)" } ?? "/filters",
                message: "The value cannot be represented by the dataset field."
            )
            throw APIProblem(.unprocessableEntity, code: "invalid_pivot", message: detail.message, details: [detail])
        } catch MySQLReadFailure.deniedFilter(let field) {
            let index = definition?.filters.firstIndex { $0.fieldID == field }
            let message = "This account cannot use the selected filter value."
            throw APIProblem(.forbidden, code: "filter_forbidden", message: message,
                             details: [.init(path: index.map { "/filters/\($0)" } ?? "/filters", message: message)])
        } catch MySQLReadFailure.invalidInput(let id) {
            throw Self.inputProblem(.unprocessableEntity, code: "invalid_pivot", id: id, inputs: inputs,
                                    message: "Choose an approved input value.")
        } catch MySQLReadFailure.deniedInput(let id) {
            throw Self.inputProblem(.forbidden, code: "input_forbidden", id: id, inputs: inputs,
                                    message: "This account cannot use the selected input value.")
        } catch MySQLReadFailure.invalidPlan {
            throw APIProblem(.serviceUnavailable, code: "dataset_unavailable", message: "The dataset definition could not be used.")
        } catch MySQLReadFailure.currencyPolicyRequired {
            throw APIProblem(.unprocessableEntity, code: "currency_policy_required",
                             message: "Choose a measure with a readable currency field or ask an administrator to approve a normalized measure.")
        }
    }

    private static func inputProblem(
        _ status: HTTPResponseStatus, code: String, id: InputID, inputs: [PivotInput], message: String
    ) -> APIProblem {
        var path = "/inputs"
        if let index = inputs.firstIndex(where: { $0.inputID == id }) {
            path += "/\(index)"
            if case .scalar = inputs[index].selection { path += "/value" }
        }
        return APIProblem(status, code: code, message: message, details: [.init(path: path, message: message)])
    }

    private func state(_ request: Request) async throws -> PivotJobStatus {
        let (id, session, access) = try queryIdentity(request)
        return try await jobs.state(id, session: session, access: access, on: request.eventLoop)
    }

    private struct ResultVerification: Content {
        let proof: String
        let definition: PivotRequest
    }

    private func verifyResult(_ request: Request) async throws -> Response {
        let (id, session, access) = try queryIdentity(request)
        guard let input = try? request.content.decode(ResultVerification.self) else { throw PivotJobs.proofUnavailable }
        let remaining = try await jobs.verifyResult(id, proof: input.proof, definition: input.definition,
                                                    session: session, access: access, on: request.eventLoop)
        return Response(status: .noContent, headers: ["X-RowFrame-Result-Proof-TTL-Ms": String(remaining)])
    }

    private func cancel(_ request: Request) async throws -> HTTPStatus {
        let (id, session, access) = try queryIdentity(request)
        try await jobs.cancel(id, session: session, access: access, on: request.eventLoop,
                              requestID: RequestCorrelation.id(for: request))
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

    private struct FilterMemberRequest: Content {
        let q: String?
        let cursor: String?
        let limit: Int?
        let inputs: [PivotRequest.Input]
    }

    private struct ProfileRequest: Content {
        let fieldIds: [String]
        let inputs: [PivotRequest.Input]
    }

    private static let invalidMemberSearch = APIProblem(.badRequest, code: "invalid_member_search",
                                                       message: "Check the search text, limit, and cursor.")

    private func profile(_ request: Request) async throws -> FieldProfileResponse {
        let session = try request.auth.require(BrowserSession.self)
        let access = try request.auth.require(WorkspaceAccess.self)
        guard let input = try? request.content.decode(ProfileRequest.self) else { throw MySQLFieldProfile.invalidFields }
        do {
            let dataset = try await datasets.resolve(request.parameters.get("datasetId"), for: access, on: request.eventLoop)
            let scope = try inputScope(input.inputs, dataset: dataset)
            let plan = try MySQLFieldProfile(ids: input.fieldIds, dataset: dataset, scope: scope)
            let database = try? datasets.profiles.database(for: dataset.source)
            return try await jobs.profile(plan, session: session, access: access, database: database,
                                          on: request.eventLoop, logger: request.logger)
        } catch let problem as APIProblem where ["catalog_timeout", "database_unavailable"].contains(problem.code) {
            try session.requireActive()
            return .unavailable(problem.code == "catalog_timeout" ? .timeout : .sourceUnavailable)
        }
    }

    private func members(_ request: Request) async throws -> MemberPage {
        guard let parameters = try? request.query.decode(SearchParameters.self) else { throw Self.invalidMemberSearch }
        return try await searchMembers(request, parameters: parameters, inputs: nil)
    }

    private func filterMembers(_ request: Request) async throws -> MemberPage {
        guard let input = try? request.content.decode(FilterMemberRequest.self) else { throw Self.invalidMemberSearch }
        return try await searchMembers(
            request, parameters: SearchParameters(q: input.q, cursor: input.cursor, limit: input.limit), inputs: input.inputs
        )
    }

    private func inputScope(_ transport: [PivotRequest.Input]?, dataset: AuthorizedDataset) throws -> MySQLPivotSQL.Predicates {
        let inputs = try PivotRequest.inputDefinitions(transport ?? [])
        return try withValidation(dataset: dataset, inputs: inputs) {
            if transport != nil { try dataset.catalog.validateInputs(inputs) }
            return try MySQLPivotSQL.predicates(for: dataset, inputs: inputs)
        }
    }

    private func searchMembers(_ request: Request, parameters: SearchParameters, inputs: [PivotRequest.Input]?) async throws -> MemberPage {
        let session = try request.auth.require(BrowserSession.self)
        let access = try request.auth.require(WorkspaceAccess.self)
        let dataset = try await datasets.resolve(request.parameters.get("datasetId"), for: access, on: request.eventLoop)
        let field = FieldID(try request.parameters.require("fieldId"))
        guard dataset.catalog.fields.contains(where: { $0.id == field && (inputs == nil || $0.allowedPlacements.contains(.filters)) }),
              dataset.published.fields[field] != nil else {
            throw APIProblem(.notFound, code: "field_not_found", message: "Searchable field not found.")
        }
        let scope = try inputScope(inputs, dataset: dataset)
        let plan: MySQLMemberSearch
        do {
            plan = try MySQLMemberSearch(field: field, query: parameters.q ?? "", cursor: parameters.cursor,
                                         limit: parameters.limit ?? 25, owner: session.id, dataset: dataset, scope: scope, inputs: inputs)
        } catch {
            throw Self.invalidMemberSearch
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
        } catch MySQLReadFailure.joinFanOut {
            try session.requireActive()
            throw JoinVerification.fanOut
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
        _ error: PivotValidationError, definition: PivotDefinition?, inputs: [PivotInput], dataset: AuthorizedDataset
    ) -> APIProblem {
        let path: String
        let message: String
        switch error {
        case .unknownField(let id), .duplicateAxisField(let id), .invalidPlacement(let id, _):
            if let index = definition?.rows.firstIndex(of: id) {
                path = "/rows/\(index)"
            } else if let index = definition?.columns.firstIndex(of: id) {
                path = "/columns/\(index)"
            } else {
                path = "/filters"
            }
            message = dataset.isDiscovered
                ? "A selected field is unavailable or no longer supports this placement. Choose from the current dataset fields."
                : "Check the field and its placement against the dataset catalog."
        case .noMeasures, .unknownMeasure, .duplicateMeasure, .unsupportedAggregation, .invalidMeasureDefinition:
            path = "/measures"
            message = dataset.isDiscovered
                ? "Choose a measure from the current dataset. A saved measure may depend on a column that changed."
                : "Choose supported measures from the dataset catalog."
        case .emptyFilter, .wrongValueType(.filter, _, _), .malformedValue(.filter):
            path = "/filters"
            message = "Check the filter values and their field types."
        case .unsupportedFilterOperator(let id, _):
            let index = definition?.filters.firstIndex { $0.fieldID == id }
            path = index.map { "/filters/\($0)/operator" } ?? "/filters"
            message = "Choose a filter operator supported by the field type."
        case .reversedRange(.filter(let id)):
            let index = definition?.filters.firstIndex { $0.fieldID == id }
            path = index.map { "/filters/\($0)" } ?? "/filters"
            message = "The filter range lower endpoint must be at or below its upper endpoint."
        case .reversedRange(.input(let id)):
            return inputProblem(.unprocessableEntity, code: "invalid_pivot", id: id, inputs: inputs,
                                message: "The input range lower endpoint must be at or below its upper endpoint.")
        case .invalidInputSelection(let id):
            return inputProblem(.unprocessableEntity, code: "invalid_pivot", id: id, inputs: inputs,
                                message: "Choose a selection supported by the dataset input.")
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
