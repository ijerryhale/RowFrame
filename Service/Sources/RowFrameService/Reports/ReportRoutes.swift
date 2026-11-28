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
        guard pivots.datasets.hasDatasetGrant(access) else { return ReportList(reports: []) }
        let legacy = try await pivots.datasets.legacyList(for: access, on: request.eventLoop)
        let reports = try await withStore { store in
            try await store.list(owner: ReportOwner(access), on: request.eventLoop)
        }
        try session.requireActive()
        var available = Dictionary(uniqueKeysWithValues: legacy.map { ($0.catalog.id.rawValue, $0) })
        var unavailable: Set<String> = []
        var visible: [ReportList.Summary] = []
        for report in reports {
            let pivot = report.definition.pivot
            let dynamic = DiscoveredDatasetID(pivot.datasetId) != nil
            if dynamic, available[pivot.datasetId] == nil, unavailable.insert(pivot.datasetId).inserted {
                do {
                    available[pivot.datasetId] = try await pivots.datasets.resolve(pivot.datasetId, for: access, on: request.eventLoop)
                } catch let problem as APIProblem where [.forbidden, .notFound, .unprocessableEntity].contains(problem.status) {
                    continue
                }
                try session.requireActive()
            }
            guard let dataset = available[pivot.datasetId] else { continue }
            do {
                try pivots.validateReportPivot(pivot, dataset: dataset)
            } catch let problem as APIProblem where [.forbidden, .notFound, .unprocessableEntity].contains(problem.status) {
                // Keep an owned report selectable when its source is readable and a referenced field has changed.
                guard dynamic, problem.status == .unprocessableEntity else { continue }
            }
            visible.append(.init(id: report.id, name: report.name, datasetId: pivot.datasetId, updatedAt: report.updatedAt))
        }
        return ReportList(reports: visible)
    }

    private func open(_ request: Request) async throws -> SavedReport {
        let access = try request.auth.require(WorkspaceAccess.self)
        guard pivots.datasets.hasDatasetGrant(access) else { throw Self.forbidden }
        let session = try request.auth.require(BrowserSession.self)
        let id = try request.parameters.require("reportId")
        let report = try await withStore { store in
            try await store.find(id: id, owner: ReportOwner(access), on: request.eventLoop)
        }
        try session.requireActive()
        do {
            try await pivots.validateReportPivot(report.definition.pivot, access: access, on: request.eventLoop)
        } catch let problem as APIProblem where DiscoveredDatasetID(report.definition.pivot.datasetId) == nil &&
            [.forbidden, .notFound, .unprocessableEntity].contains(problem.status) {
            throw Self.forbidden
        }
        try session.requireActive()
        return report
    }

    private func create(_ request: Request) async throws -> Response {
        let owner = ReportOwner(try request.auth.require(WorkspaceAccess.self))
        let input = try await validatedInput(request)
        try request.auth.require(BrowserSession.self).requireActive()
        let report = try await withStore { store in
            try await store.create(input, owner: owner, on: request.eventLoop)
        }
        let response = Response(status: .created)
        try response.content.encode(report)
        return response
    }

    private func update(_ request: Request) async throws -> SavedReport {
        let current = try await open(request)
        let owner = ReportOwner(try request.auth.require(WorkspaceAccess.self))
        let input = try await validatedInput(request)
        try request.auth.require(BrowserSession.self).requireActive()
        return try await withStore { store in
            try await store.update(input, replacing: current, owner: owner, on: request.eventLoop)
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

    private func validatedInput(_ request: Request) async throws -> SaveReportRequest {
        guard let input = try? request.content.decode(SaveReportRequest.self),
              input.definition.formatVersion == 1 else {
            throw APIProblem(.unprocessableEntity, code: "invalid_report", message: "Check the report definition and format version.")
        }
        let name = input.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.unicodeScalars.count <= 120 else {
            throw APIProblem(.unprocessableEntity, code: "invalid_report", message: "Enter a report name of 1 to 120 characters.")
        }
        try await pivots.validateReportPivot(input.definition.pivot, access: request.auth.require(WorkspaceAccess.self), on: request.eventLoop)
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
