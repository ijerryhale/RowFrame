//
//  WorkspaceQueries.swift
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

struct DatasetSourceName: Content, Hashable {
    let schema: String
    let name: String

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.schema.utf8.elementsEqual(rhs.schema.utf8) && lhs.name.utf8.elementsEqual(rhs.name.utf8)
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(Data(schema.utf8))
        hasher.combine(Data(name.utf8))
    }
}

enum DatasetSourceKind: String, Codable, Sendable { case table, view }

struct DatasetCatalogCandidate: Codable, Sendable {
    let name: DatasetSourceName
    let kind: DatasetSourceKind
    let description: String?
}

struct DatasetSourceColumn: Content {
    let name: String
    let dataType: String
    let nullable: Bool
    let position: Int
    let description: String?
}

struct DatasetSourceMetadata: Sendable {
    let candidate: DatasetCatalogCandidate
    let fields: [FieldID: DatasetSourceColumn]
    let unsupportedColumns: [DatasetSourceColumn]
}

struct DateBucketMetadata: Content {
    let sourceColumn: String
    let sourceFieldId: String?
    let sourceType: DateBucketSourceType
    let period: DateBucketPeriod
    let calendar: DateBucketSettings.Calendar
    let timeZone: String?
    let fiscalYearStartMonth: Int?
}

struct DatasetSource: Sendable {
    let name: DatasetSourceName
    let queries: any WorkspaceQueries
    var metadata: DatasetSourceMetadata? = nil
    var dateBuckets: [FieldID: DateBucketMetadata] = [:]
}

typealias WorkspaceRead<Result: Sendable> = @Sendable (DatasetReadControl, any EventLoop, Logger) async throws -> Result

struct PivotReading: Sendable {
    let result: PivotResult
    let counts: PivotDiagnostics.Counts
}

struct WorkspacePivotPlan: Sendable {
    let permissions: PivotPermissions
    let budgetFailure: PivotBudgetFailure?
    let proofColumns: [String]?
    let prepareRead: @Sendable () throws -> WorkspaceRead<PivotReading>
}

struct WorkspaceMemberSearch: Sendable {
    static let invalidParameters = APIProblem(.badRequest, code: "invalid_member_search",
                                             message: "Check the search text, limit, and cursor.")
    let permissions: PivotPermissions
    let read: WorkspaceRead<MemberPage>
}

struct WorkspaceFieldProfile: Sendable {
    let permissions: PivotPermissions
    let statementMilliseconds: Int
    let read: WorkspaceRead<FieldProfileResponse>?
}

protocol WorkspaceQueries: Sendable {
    func pivot(_ definition: PivotDefinition, dataset: AuthorizedDataset) throws -> WorkspacePivotPlan
    func search(field: FieldID, query: String, cursor: String?, limit: Int, owner: String, dataset: AuthorizedDataset,
                inputs: [PivotInput], transport: [PivotRequest.Input]?) throws -> WorkspaceMemberSearch
    func profile(_ fields: [String], inputs: [PivotInput], dataset: AuthorizedDataset) throws -> WorkspaceFieldProfile
    func canStillRead(_ columns: [String], on loop: any EventLoop) async throws -> Bool
}

enum DatasetReadFailure: Error {
    case invalidPlan
    case invalidFilter(FieldID)
    case deniedFilter(FieldID)
    case invalidInput(InputID)
    case deniedInput(InputID)
    case currencyPolicyRequired
    case currencyScopeRequired
    case joinFanOut
    case sourceChanged
    case timedOut
    case queryFailed
}

struct FieldProfileResponse: Content {
    enum Status: String, Codable, Sendable { case available, unavailable }
    enum Reason: String, Codable, Sendable { case timeout, busy, sourceUnavailable }

    struct Field: Content {
        let fieldId: String
        let sampledDistinctCount: Int
        let estimatedColumns: Int?
    }

    static let rowBudget = 1_000
    static let invalidFields = APIProblem(.unprocessableEntity, code: "invalid_profile_fields",
        message: "Choose up to eight distinct fields that can be placed on an axis.")

    let status: Status
    let rowBudget: Int
    let sampleSize: Int?
    let detailColumnLimit: Int?
    let fields: [Field]?
    let reason: Reason?

    static func available(sampleSize: Int, fields: [Field], detailColumnLimit: Int) -> Self {
        .init(status: .available, rowBudget: rowBudget, sampleSize: sampleSize,
              detailColumnLimit: detailColumnLimit, fields: fields, reason: nil)
    }

    static func unavailable(_ reason: Reason) -> Self {
        .init(status: .unavailable, rowBudget: rowBudget, sampleSize: nil,
              detailColumnLimit: nil, fields: nil, reason: reason)
    }
}

actor DatasetReadControl {
    private var cancelled = false
    private var interrupt: (@Sendable () async -> Void)?
    private var interruption: Task<Void, Never>?

    func check() throws {
        if cancelled { throw CancellationError() }
    }

    func install(_ interrupt: @escaping @Sendable () async -> Void) throws {
        try check()
        self.interrupt = interrupt
    }

    func cancel() {
        cancelled = true
        if let interrupt, interruption == nil {
            interruption = Task { await interrupt() }
        }
    }

    func finish() async {
        interrupt = nil
        await interruption?.value
    }
}
