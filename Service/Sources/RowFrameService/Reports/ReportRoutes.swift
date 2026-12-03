//
//  ReportRoutes.swift
//  RowFrame
//
//  Copyright (c) 2026 Jerry Hale.
//
//  This file is part of RowFrame and is licensed under the GNU Affero
//  General Public License, version 3 only. See LICENSE for the full text.
//
//  SPDX-License-Identifier: AGPL-3.0-only
//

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

    struct Layout: Codable, Sendable {
        struct Level: Codable, Sendable {
            enum Direction: String, Codable, Sendable { case asc, desc }
            let fieldId: String
            let direction: Direction
            let measureId: String?
            let subtotal: Bool
        }

        let levels: [Level]
        let showRowTotals: Bool
        let showColumnTotals: Bool
        let showGrandTotal: Bool

        func applies(to pivot: PivotRequest) -> Bool {
            let axes = Set(pivot.rows + pivot.columns)
            let measures = Set(pivot.measures)
            let fields = Set(levels.map(\.fieldId))
            return fields.count == levels.count && fields.isSubset(of: axes) &&
                levels.allSatisfy { level in level.measureId.map(measures.contains) ?? true }
        }
    }

    let formatVersion: Int
    let pivot: PivotRequest
    let display: Display
    let layout: Layout

    var isSupported: Bool {
        formatVersion == 2 && layout.applies(to: pivot)
    }
}

struct SaveReportRequest: Content {
    let name: String
    let definition: ReportDefinition
}

struct ReportNameRequest: Content {
    let name: String
}

struct SavedReport: Content {
    let id: String
    let name: String
    let updatedAt: String
    let definition: ReportDefinition
    var repairIssues: [APIErrorBody.Detail]? = nil

    var entityTag: String { "\"\(updatedAt)\"" }

    func response(status: HTTPResponseStatus = .ok) throws -> Response {
        let response = Response(status: status)
        try response.content.encode(self)
        response.headers.replaceOrAdd(name: "ETag", value: entityTag)
        return response
    }
}

struct ReportList: Content {
    struct Summary: Content {
        let id: String
        let name: String
        let datasetId: String
        let updatedAt: String
        var sourceUnavailable: Bool? = nil
    }

    let reports: [Summary]
}

struct ReportRoutes: Sendable {
    let pivots: PivotRoutes
    private let store = try? MySQLReportStore()
    private static let forbidden = APIProblem(.forbidden, code: "report_forbidden", message: "This account cannot access the saved report.")
    private static let changed = APIProblem(.preconditionFailed, code: "report_changed", message: "The saved report changed. Reopen it and try again.")

    func register(on signedIn: any RoutesBuilder) {
        let reports = signedIn.grouped("reports")
        reports.get(use: list)
        reports.get(":reportId", use: read)
        reports.on(.POST, body: .collect(maxSize: "32kb"), use: create)
        reports.on(.PUT, ":reportId", body: .collect(maxSize: "32kb"), use: update)
        reports.on(.PATCH, ":reportId", body: .collect(maxSize: "2kb"), use: rename)
        reports.on(.POST, ":reportId", "duplicate", body: .collect(maxSize: "2kb"), use: duplicate)
        reports.delete(":reportId", use: delete)
        reports.post(":reportId", "refresh", use: refresh)
    }

    private func list(_ request: Request) async throws -> ReportList {
        let session = try request.auth.require(BrowserSession.self)
        let access = try request.auth.require(WorkspaceAccess.self)
        guard pivots.datasets.hasDatasetGrant(access) else { return ReportList(reports: []) }
        let activation = try pivots.datasets.connectionActivation(for: access.workspace)
        let published = try await pivots.datasets.publishedList(for: access, on: request.eventLoop)
        let reports = try await withStore { store in
            try await store.list(owner: ReportOwner(access), on: request.eventLoop)
        }
        try session.requireActive()
        var available = Dictionary(uniqueKeysWithValues: published.map { ($0.catalog.id.rawValue, $0) })
        var checked: Set<String> = []
        var inactive: Set<String> = []
        var visible: [ReportList.Summary] = []
        for report in reports {
            let pivot = report.definition.pivot
            if available[pivot.datasetId] == nil, checked.insert(pivot.datasetId).inserted {
                do {
                    available[pivot.datasetId] = try await pivots.datasets.resolve(pivot.datasetId, for: access, on: request.eventLoop)
                } catch let problem as APIProblem where problem.code == WorkspaceDatasets.inactiveSource.code {
                    inactive.insert(pivot.datasetId)
                } catch let problem as APIProblem where [.forbidden, .notFound, .unprocessableEntity].contains(problem.status) {
                    continue
                }
                try session.requireActive()
            }
            if inactive.contains(pivot.datasetId) {
                visible.append(.init(id: report.id, name: report.name, datasetId: pivot.datasetId, updatedAt: report.updatedAt,
                                     sourceUnavailable: true))
                continue
            }
            guard let dataset = available[pivot.datasetId] else { continue }
            do {
                try pivots.validateReportPivot(pivot, dataset: dataset)
            } catch let problem as APIProblem where [.forbidden, .notFound, .unprocessableEntity].contains(problem.status) {
                // Keep an owned report selectable when its source is readable and a referenced field has changed.
                guard dataset.isDiscovered, problem.status == .unprocessableEntity else { continue }
            }
            visible.append(.init(id: report.id, name: report.name, datasetId: pivot.datasetId, updatedAt: report.updatedAt))
        }
        try session.requireActive()
        guard try pivots.datasets.connectionActivation(for: access.workspace) == activation else {
            throw APIProblem(.conflict, code: "profile_changed", message: "The workspace connection changed. Reload reports and try again.")
        }
        return ReportList(reports: visible)
    }

    private func assess(_ request: Request) async throws -> (SavedReport, APIProblem?) {
        let access = try request.auth.require(WorkspaceAccess.self)
        guard pivots.datasets.hasDatasetGrant(access) else { throw Self.forbidden }
        let session = try request.auth.require(BrowserSession.self)
        let id = try request.parameters.require("reportId")
        let report = try await withStore { store in
            try await store.find(id: id, owner: ReportOwner(access), on: request.eventLoop)
        }
        try session.requireActive()
        let pivot = report.definition.pivot
        let postgresKind = PostgresDatasetID(pivot.datasetId)?.kind
        let dynamic = DiscoveredDatasetID(pivot.datasetId) != nil || postgresKind == .discovered || postgresKind == .curated
        let dataset: AuthorizedDataset
        do {
            dataset = try await pivots.datasets.resolve(pivot.datasetId, for: access, on: request.eventLoop)
        } catch let problem as APIProblem where !dynamic && problem.code != WorkspaceDatasets.inactiveSource.code &&
            [.forbidden, .notFound, .unprocessableEntity].contains(problem.status) {
            throw Self.forbidden
        }
        try session.requireActive()
        do {
            try pivots.validateReportPivot(pivot, dataset: dataset)
            return (report, nil)
        } catch let problem as APIProblem {
            if dynamic && problem.status == .unprocessableEntity {
                return (report, problem)
            }
            if !dynamic && [.forbidden, .notFound, .unprocessableEntity].contains(problem.status) {
                throw Self.forbidden
            }
            throw problem
        }
    }

    private func read(_ request: Request) async throws -> Response {
        var (report, problem) = try await assess(request)
        if let problem {
            report.repairIssues = problem.details ?? [.init(path: "", message: problem.message)]
        }
        return try report.response()
    }

    private func currentForWrite(_ request: Request, allowRepair: Bool = false) async throws -> (SavedReport, APIProblem?) {
        let (current, problem) = try await assess(request)
        if let problem, !allowRepair { throw problem }
        let versions = request.headers["If-Match"]
        guard !versions.isEmpty else {
            throw APIProblem(.init(statusCode: 428), code: "report_revision_required",
                             message: "Reopen the saved report before changing it.")
        }
        guard versions == [current.entityTag] else { throw Self.changed }
        return (current, problem)
    }

    private func create(_ request: Request) async throws -> Response {
        let owner = ReportOwner(try request.auth.require(WorkspaceAccess.self))
        let input = try await validatedInput(request)
        try request.auth.require(BrowserSession.self).requireActive()
        let report = try await withStore { store in
            try await store.create(input, owner: owner, on: request.eventLoop)
        }
        return try report.response(status: .created)
    }

    private func update(_ request: Request) async throws -> Response {
        let (current, problem) = try await currentForWrite(request, allowRepair: true)
        let owner = ReportOwner(try request.auth.require(WorkspaceAccess.self))
        let input = try await validatedInput(request, repairingDataset: problem == nil ? nil : current.definition.pivot.datasetId)
        try request.auth.require(BrowserSession.self).requireActive()
        let report = try await withStore { store in
            try await store.update(input, replacing: current, owner: owner, on: request.eventLoop)
        }
        return try report.response()
    }

    private func rename(_ request: Request) async throws -> Response {
        let (current, _) = try await currentForWrite(request)
        let owner = ReportOwner(try request.auth.require(WorkspaceAccess.self))
        let name = try decodeName(request)
        try request.auth.require(BrowserSession.self).requireActive()
        let report = try await withStore { store in
            try await store.rename(current, name: name, owner: owner, on: request.eventLoop)
        }
        return try report.response()
    }

    private func duplicate(_ request: Request) async throws -> Response {
        let (current, _) = try await currentForWrite(request)
        let owner = ReportOwner(try request.auth.require(WorkspaceAccess.self))
        let name = try decodeName(request)
        try request.auth.require(BrowserSession.self).requireActive()
        let report = try await withStore { store in
            try await store.duplicate(current, name: name, owner: owner, on: request.eventLoop)
        }
        return try report.response(status: .created)
    }

    private func delete(_ request: Request) async throws -> HTTPStatus {
        let (current, _) = try await currentForWrite(request)
        let owner = ReportOwner(try request.auth.require(WorkspaceAccess.self))
        try request.auth.require(BrowserSession.self).requireActive()
        try await withStore { store in
            try await store.delete(current, owner: owner, on: request.eventLoop)
        }
        return .noContent
    }

    private struct RefreshReceipt: Content {
        let queryId: String
        let status: PivotJobStatus.State
        let report: SavedReport
    }

    private func refresh(_ request: Request) async throws -> Response {
        let planningStarted = ContinuousClock.now
        let (report, problem) = try await assess(request)
        if let problem { throw problem }
        let job = try await pivots.start(report.definition.pivot, for: request, operation: .refresh, planningStarted: planningStarted)
        let response = Response(status: .accepted)
        try response.content.encode(RefreshReceipt(queryId: job.queryId, status: job.status, report: report))
        return response
    }

    private func validatedInput(_ request: Request, repairingDataset: String? = nil) async throws -> SaveReportRequest {
        guard let input = try? request.content.decode(SaveReportRequest.self),
              input.definition.isSupported else {
            throw APIProblem(.unprocessableEntity, code: "invalid_report", message: "Check the report definition and format version.")
        }
        if let repairingDataset, input.definition.pivot.datasetId != repairingDataset {
            throw APIProblem(.unprocessableEntity, code: "invalid_report",
                             message: "Repair the report using fields from its saved dataset.")
        }
        let name = try validatedName(input.name)
        try await pivots.validateReportPivot(input.definition.pivot, access: request.auth.require(WorkspaceAccess.self), on: request.eventLoop)
        return SaveReportRequest(name: name, definition: input.definition)
    }

    private func decodeName(_ request: Request) throws -> String {
        try validatedName((try? request.content.decode(ReportNameRequest.self))?.name ?? "")
    }

    private func validatedName(_ input: String) throws -> String {
        let name = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.unicodeScalars.count <= 120 else {
            throw APIProblem(.unprocessableEntity, code: "invalid_report", message: "Enter a report name of 1 to 120 characters.")
        }
        return name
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
            throw Self.changed
        } catch {
            throw APIProblem(.serviceUnavailable, code: "report_store_unavailable", message: "The report store could not complete the request.")
        }
    }
}
