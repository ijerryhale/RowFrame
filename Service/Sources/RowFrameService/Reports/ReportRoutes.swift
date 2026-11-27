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
    private static let forbidden = APIProblem(.forbidden, code: "report_forbidden", message: "This account cannot access the saved report.")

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
        let access = try request.auth.require(WorkspaceAccess.self)
        let datasets = access.datasets.map { $0.id.rawValue }
        guard !datasets.isEmpty else { return ReportList(reports: []) }
        let reports = try await withStore { store in
            try await store.list(owner: ReportOwner(access), datasets: datasets, on: request.eventLoop, logger: request.logger)
        }
        try session.requireActive()
        return ReportList(reports: reports.compactMap { report in
            guard Self.permits(report, access: access) else { return nil }
            return .init(id: report.id, name: report.name, datasetId: report.definition.pivot.datasetId, updatedAt: report.updatedAt)
        })
    }

    private func open(_ request: Request) async throws -> SavedReport {
        let access = try request.auth.require(WorkspaceAccess.self)
        guard !access.datasets.isEmpty else { throw Self.forbidden }
        let session = try request.auth.require(BrowserSession.self)
        let id = try request.parameters.require("reportId")
        let report = try await withStore { store in
            try await store.find(id: id, owner: ReportOwner(access), on: request.eventLoop, logger: request.logger)
        }
        try session.requireActive()
        guard Self.permits(report, access: access) else { throw Self.forbidden }
        return report
    }

    private static func permits(_ report: SavedReport, access: WorkspaceAccess) -> Bool {
        let input = report.definition.pivot
        guard let catalog = try? access.dataset(input.datasetId), let definition = try? input.definition() else { return false }
        return (try? definition.validate(against: catalog)) != nil
    }

    private func create(_ request: Request) async throws -> Response {
        let owner = ReportOwner(try request.auth.require(WorkspaceAccess.self))
        let input = try validatedInput(request)
        try request.auth.require(BrowserSession.self).requireActive()
        let report = try await withStore { store in
            try await store.create(input, owner: owner, on: request.eventLoop, logger: request.logger)
        }
        let response = Response(status: .created)
        try response.content.encode(report)
        return response
    }

    private func update(_ request: Request) async throws -> SavedReport {
        let current = try await open(request)
        let owner = ReportOwner(try request.auth.require(WorkspaceAccess.self))
        let input = try validatedInput(request)
        try request.auth.require(BrowserSession.self).requireActive()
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
        _ = try pivots.authorizedPlan(input.definition.pivot, access: request.auth.require(WorkspaceAccess.self))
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
        } catch ReportStoreError.changed {
            throw APIProblem(.conflict, code: "report_changed", message: "The saved report changed. Reopen it and try again.")
        } catch {
            throw APIProblem(.serviceUnavailable, code: "report_store_unavailable", message: "The report store could not complete the request.")
        }
    }
}
