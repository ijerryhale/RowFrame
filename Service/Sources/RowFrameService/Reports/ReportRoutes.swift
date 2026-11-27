import Foundation
import Vapor

struct ReportDefinition: Content {
    struct Display: Codable, Sendable {
        enum MemberLabels: String, Codable, Sendable { case label, id, both }
        enum MeasureAxis: String, Codable, Sendable { case rows, columns }
        let memberLabels: MemberLabels
        let measureAxis: MeasureAxis
        let excludeZeros: Bool
    }

    let formatVersion: Int
    let pivot: PivotRequest
    let display: Display
}

struct SaveReportRequest: Content {
    let name: String
    let definition: ReportDefinition
}

struct SavedReport: Content {
    let id: String
    let name: String
    let updatedAt: String
    let definition: ReportDefinition
}

struct ReportList: Content {
    struct Summary: Content {
        let id: String
        let name: String
        let datasetId: String
        let updatedAt: String
    }

    let reports: [Summary]
}

struct ReportRoutes: Sendable {
    let pivots: PivotRoutes
    private let store = try? MySQLReportStore()

    func register(on signedIn: any RoutesBuilder) {
        let reports = signedIn.grouped("reports")
        reports.get(use: list)
        reports.get(":reportId", use: open)
        let writable = reports.grouped(RequireCSRF())
        writable.on(.POST, body: .collect(maxSize: "32kb"), use: create)
        writable.on(.PUT, ":reportId", body: .collect(maxSize: "32kb"), use: update)
        writable.post(":reportId", "refresh", use: refresh)
    }

    private func list(_ request: Request) async throws -> ReportList {
        let session = try request.auth.require(BrowserSession.self)
        let dataset = FixtureWorkspace.dataset.id
        guard FixtureWorkspace.canReadDataset(session) else { return ReportList(reports: []) }
        let reports = try await withStore { store in
            try await store.list(owner: session.account.rawValue, dataset: dataset.rawValue, on: request.eventLoop, logger: request.logger)
        }
        try session.requireActive()
        return ReportList(reports: reports)
    }

    private func open(_ request: Request) async throws -> SavedReport {
        _ = try FixtureWorkspace.authorizedDataset(FixtureWorkspace.dataset.id.rawValue, for: request)
        let session = try request.auth.require(BrowserSession.self)
        let id = try request.parameters.require("reportId")
        let report = try await withStore { store in
            try await store.find(id: id, owner: session.account.rawValue, on: request.eventLoop, logger: request.logger)
        }
        try session.requireActive()
        _ = try FixtureWorkspace.authorizedDataset(report.definition.pivot.datasetId, for: request)
        return report
    }

    private func create(_ request: Request) async throws -> Response {
        let owner = try request.auth.require(BrowserSession.self).account.rawValue
        let input = try validatedInput(request)
        let report = try await withStore { store in
            try await store.create(input, owner: owner, on: request.eventLoop, logger: request.logger)
        }
        let response = Response(status: .created)
        try response.content.encode(report)
        return response
    }

    private func update(_ request: Request) async throws -> SavedReport {
        let current = try await open(request)
        let owner = try request.auth.require(BrowserSession.self).account.rawValue
        let input = try validatedInput(request)
        return try await withStore { store in
            try await store.update(input, replacing: current, owner: owner, on: request.eventLoop, logger: request.logger)
        }
    }

    private struct RefreshReceipt: Content {
        let queryId: String
        let status: PivotJobStatus.State
        let report: SavedReport
    }

    private func refresh(_ request: Request) async throws -> Response {
        let report = try await open(request)
        let job = try await pivots.start(report.definition.pivot, for: request)
        let response = Response(status: .accepted)
        try response.content.encode(RefreshReceipt(queryId: job.queryId, status: job.status, report: report))
        return response
    }

    private func validatedInput(_ request: Request) throws -> SaveReportRequest {
        guard let input = try? request.content.decode(SaveReportRequest.self),
              input.definition.formatVersion == 1 else {
            throw APIProblem(.unprocessableEntity, code: "invalid_report", message: "Check the report definition and format version.")
        }
        let name = input.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.unicodeScalars.count <= 120 else {
            throw APIProblem(.unprocessableEntity, code: "invalid_report", message: "Enter a report name of 1 to 120 characters.")
        }
        _ = try PivotRoutes.authorizedPlan(input.definition.pivot, for: request)
        return SaveReportRequest(name: name, definition: input.definition)
    }

    private func withStore<T>(_ perform: (MySQLReportStore) async throws -> T) async throws -> T {
        guard let store else {
            throw APIProblem(.serviceUnavailable, code: "report_store_unavailable", message: "The report store is not configured.")
        }
        do {
            return try await perform(store)
        } catch ReportStoreError.notFound {
            throw APIProblem(.notFound, code: "report_not_found", message: "Report not found.")
        } catch {
            throw APIProblem(.serviceUnavailable, code: "report_store_unavailable", message: "The report store could not complete the request.")
        }
    }
}
