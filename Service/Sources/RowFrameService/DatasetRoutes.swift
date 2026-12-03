//
//  DatasetRoutes.swift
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

struct DatasetRoutes: Sendable {
    let datasets: WorkspaceDatasets

    private struct Publication: Content {
        let expectedRevision: String?
        let definition: CuratedDatasetDraft
    }

    private struct PublicationState: Content {
        let published: CuratedDatasetRecord?
    }

    func register(on routes: any RoutesBuilder) {
        routes.get("datasets") { request in
            let access = try request.auth.require(WorkspaceAccess.self)
            let session = try request.auth.require(BrowserSession.self)
            let catalog = try await datasets.list(for: access, cursor: request.query[String.self, at: "cursor"], on: request.eventLoop)
            try session.requireActive()
            return catalog
        }
        routes.get("datasets", ":datasetId") { request in
            let access = try request.auth.require(WorkspaceAccess.self)
            let session = try request.auth.require(BrowserSession.self)
            let dataset = try await datasets.resolve(request.parameters.get("datasetId"), for: access, on: request.eventLoop)
            try session.requireActive()
            return DatasetMetadata(dataset)
        }
        let definitions = routes.grouped("workspaces", ":workspaceId", "dataset-definitions", ":sourceId")
        definitions.get(use: publication)
        definitions.on(.PUT, body: .collect(maxSize: "16kb"), use: publish)
        JoinReviewRoutes(datasets: datasets).register(on: definitions)
    }

    private func publication(_ request: Request) async throws -> PublicationState {
        let (access, session, sourceID) = try Self.publicationRequest(request)
        if let id = Self.postgresPublicationID(sourceID) {
            let postgres = try datasets.postgresCuration(for: access.workspace)
            _ = try await postgres.visibleSource(id, for: access, on: request.eventLoop)
            let published = try await postgres.curated.read(for: access.workspace, id: id.value)
            try session.requireActive()
            try postgres.requireCurrent(for: access)
            return PublicationState(published: published?.record)
        }
        let id = try Self.mysqlPublicationID(sourceID)
        let datasets = try self.datasets.mysqlCuration(for: access.workspace)
        _ = try await datasets.discoveredSource(id, for: access, on: request.eventLoop)
        let published = try await datasets.curated.read(for: access.workspace, id: id.value)
        try session.requireActive()
        return PublicationState(published: published?.record)
    }

    private func publish(_ request: Request) async throws -> CuratedDatasetRecord {
        let (access, session, sourceID) = try Self.publicationRequest(request)
        guard let input = try? request.content.decode(Publication.self) else { throw DiscoveredDatasetFactory.invalidDefinition }
        if let id = Self.postgresPublicationID(sourceID) {
            let postgres = try datasets.postgresCuration(for: access.workspace)
            let source = try await postgres.visibleSource(id, for: access, on: request.eventLoop)
            let binding = try PostgresDatasetDefinition(source, id: id, draft: input.definition)
            return try await postgres.curated.publish(input.definition, replacing: input.expectedRevision,
                for: access.workspace, id: id.value, sourceBinding: binding.sourceBinding) {
                try session.requireActive()
                try postgres.requireCurrent(for: access)
            }
        }
        let id = try Self.mysqlPublicationID(sourceID)
        let datasets = try self.datasets.mysqlCuration(for: access.workspace)
        let (metadata, connection) = try await datasets.discoveredSource(id, for: access,
            includeKeys: input.definition.joinPaths?.isEmpty == false, on: request.eventLoop)
        let base = try DiscoveredDatasetFactory.binding(for: metadata, id: id, draft: input.definition)
        let binding = try await datasets.attachJoins(input.definition.joinPaths ?? [], to: base, base: metadata, id: id,
            connection: connection, access: access, publishing: true, on: request.eventLoop)
        try await datasets.requireBucketTimeZone(for: binding, connection: connection, on: request.eventLoop)
        return try await datasets.curated.publish(input.definition, replacing: input.expectedRevision, for: access.workspace, id: id.value) {
            try session.requireActive()
            try datasets.requireCurrent(connection, access: access)
        }
    }

    static func publicationAccess(_ request: Request) throws -> (WorkspaceAccess, BrowserSession, DiscoveredDatasetID) {
        let (access, session, sourceID) = try publicationRequest(request)
        return (access, session, try mysqlPublicationID(sourceID))
    }

    private static func publicationRequest(_ request: Request) throws -> (WorkspaceAccess, BrowserSession, String) {
        let access = try request.auth.require(WorkspaceAccess.self)
        let session = try request.auth.require(BrowserSession.self)
        try session.requireActive()
        guard access.canManageConnection, request.parameters.get("workspaceId") == access.workspace.rawValue else {
            throw APIProblem(.forbidden, code: "dataset_publication_forbidden",
                             message: "Publishing definitions requires administrator access in this workspace.")
        }
        guard let value = request.parameters.get("sourceId") else { throw WorkspaceDatasets.sourceUnavailable }
        return (access, session, value)
    }

    private static func mysqlPublicationID(_ value: String) throws -> DiscoveredDatasetID {
        guard let id = DiscoveredDatasetID(value), id.kind == .discovered else {
            throw WorkspaceDatasets.sourceUnavailable
        }
        return .init(kind: .curated, name: id.name)
    }

    private static func postgresPublicationID(_ value: String) -> PostgresDatasetID? {
        guard let id = PostgresDatasetID(value), id.kind == .discovered else { return nil }
        return .init(kind: .curated, sourceID: id.sourceID, name: id.name)
    }
}

struct DatasetList: Content {
    let datasets: [DatasetSummary]
    let nextCursor: String?
}

struct DatasetSummary: Content {
    let id: String
    let label: String
    let grain: String
    let kind: String?
    let source: DatasetSourceName
    let sourceType: DatasetSourceKind
    let description: String?
    let metadataOnly: Bool?

    init(_ dataset: AuthorizedDataset) {
        let definition = dataset.catalog
        id = definition.id.rawValue
        label = definition.label
        grain = definition.grain
        kind = nil
        source = dataset.source.name
        sourceType = .view
        description = nil
        metadataOnly = nil
    }

    init(id: DiscoveredDatasetID, label: String, grain: String, candidate: MySQLCatalogDiscovery.Candidate) {
        self.init(id: id.value, label: label, grain: grain, kind: id.kind == .curated ? "curated" : "discovered",
                  candidate: candidate, metadataOnly: nil)
    }

    init(id: String, label: String, grain: String, kind: String, candidate: DatasetCatalogCandidate, metadataOnly: Bool?) {
        self.id = id
        self.label = label
        self.grain = grain
        self.kind = kind
        source = candidate.name
        sourceType = candidate.kind
        description = candidate.description
        self.metadataOnly = metadataOnly
    }
}

private struct DatasetMetadata: Content {
    struct DateBucket: Content {
        let sourceColumn: String
        let sourceFieldId: String?
        let sourceType: MySQLDateBucket.SourceType
        let period: MySQLDateBucket.Period
        let calendar: DateBucketSettings.Calendar
        let timeZone: String?
        let fiscalYearStartMonth: Int?

        init(_ bucket: MySQLDateBucket, sourceFieldId: String?) {
            sourceColumn = bucket.sourceColumn
            self.sourceFieldId = sourceFieldId
            sourceType = bucket.sourceType
            period = bucket.period
            calendar = bucket.calendar
            timeZone = bucket.timeZone
            fiscalYearStartMonth = bucket.fiscalYearStartMonth
        }
    }

    struct Field: Content {
        let id: String
        let label: String
        let valueType: String
        let format: String
        let allowedPlacements: [String]
        let filterOperators: [PivotFilter.Operator]
        let dateBucket: DateBucket?
        let joined: JoinedField?
        let sourceColumn: DatasetSourceColumn?
    }

    struct JoinedField: Content {
        let pathId: String
        let source: DatasetSourceName
        let column: String
    }

    struct Measure: Content {
        let id: String
        let label: String
        let aggregation: String
        let fieldId: String?
        let format: String
        let unit: String
        let validRollups: [String]
        let suggested: Bool?
        let decimalScale: Int?
        let currencyFieldId: String?
        let currencyCode: String?
        let requiresCurrencyPolicy: Bool?
        let weightedRatio: WeightedRatioSettings?
        let percentOfTotal: PercentOfTotalSettings?
        let sourceGrain: String?
        let allowedJoinPathIds: [String]?

        init(_ measure: MeasureDefinition, suggested: Bool?, scope: DatasetBinding.MeasureScope?) {
            id = measure.id.rawValue
            label = measure.label
            format = measure.format.rawValue
            unit = measure.unit
            self.suggested = suggested
            validRollups = MeasureRollup.allCases.filter { measure.validRollups.contains($0) }.map(\.rawValue)
            aggregation = measure.aggregation.kind.rawValue
            fieldId = measure.aggregation.fieldID?.rawValue
            decimalScale = measure.decimalScale
            if case .weightedRatio(let ratio) = measure.aggregation {
                weightedRatio = WeightedRatioSettings(ratio)
            } else {
                weightedRatio = nil
            }
            if case .percentOfTotal(let percent) = measure.aggregation {
                percentOfTotal = PercentOfTotalSettings(percent)
            } else {
                percentOfTotal = nil
            }
            if case .scoped(let field) = measure.currency { currencyFieldId = field.rawValue } else { currencyFieldId = nil }
            if case .fixed(let code) = measure.currency { currencyCode = code } else { currencyCode = nil }
            requiresCurrencyPolicy = measure.currency == .unresolved ? true : nil
            sourceGrain = scope?.sourceGrain
            allowedJoinPathIds = scope?.allowedJoinPathIds
        }
    }

    struct Input: Content {
        let id: String
        let label: String
        let valueType: String
        let required: Bool
        let memberFieldId: String?
        let kind: InputDefinition.Kind?
    }

    let id: String
    let label: String
    let grain: String
    let revision: String
    let kind: String?
    let source: DatasetSourceName
    let sourceType: DatasetSourceKind?
    let description: String?
    let metadataOnly: Bool?
    let unsupportedColumns: [DatasetSourceColumn]?
    let fields: [Field]
    let measures: [Measure]
    let inputs: [Input]

    init(_ dataset: AuthorizedDataset) {
        let definition = dataset.catalog
        id = definition.id.rawValue
        label = definition.label
        grain = definition.grain
        revision = dataset.published.revision
        let metadata = dataset.source.metadata
        if let postgres = PostgresDatasetID(id), postgres.kind != .published {
            kind = postgres.kind == .curated ? "curated" : "discovered"
        } else {
            kind = DiscoveredDatasetID(id).map { $0.kind == .curated ? "curated" : "discovered" }
        }
        source = dataset.source.name
        sourceType = metadata?.candidate.kind
        description = metadata?.candidate.description
        metadataOnly = metadata == nil ? nil : true
        unsupportedColumns = metadata?.unsupportedColumns
        let paths = dataset.published.joinPaths
        let joined = Dictionary(uniqueKeysWithValues: paths.flatMap { path in
            path.fields.map { ($0.id, JoinedField(pathId: path.id, source: path.target, column: $0.column)) }
        })
        let fieldIDs = Set(definition.fields.map(\.id))
        fields = definition.fields.map { field in
            let bucket: DateBucket?
            if case .dateBucket(let value) = dataset.published.fields[field.id] {
                let sourceID = "field." + DiscoveredDatasetID.encode(value.sourceColumn)
                bucket = DateBucket(value, sourceFieldId: fieldIDs.contains(FieldID(sourceID)) ? sourceID : nil)
            } else {
                bucket = nil
            }
            return Field(
                id: field.id.rawValue,
                label: field.label,
                valueType: field.valueType.rawValue,
                format: field.format.rawValue,
                allowedPlacements: [FieldPlacement.rows, .columns, .filters]
                    .filter { field.allowedPlacements.contains($0) }.map(\.rawValue),
                filterOperators: field.filterOperators, dateBucket: bucket, joined: joined[field.id],
                sourceColumn: metadata?.fields[field.id]
            )
        }
        measures = definition.measures.map {
            Measure($0, suggested: dataset.isDiscovered ? dataset.published.suggestedMeasures.contains($0.id) : nil,
                    scope: paths.isEmpty ? nil : dataset.published.measureScope(for: $0))
        }
        inputs = definition.inputs.map { input in
            let memberFieldId: String?
            if case .member(let field, _) = dataset.published.inputs[input.id] {
                memberFieldId = field.rawValue
            } else {
                memberFieldId = nil
            }
            return Input(id: input.id.rawValue, label: input.label, valueType: input.valueType.rawValue, required: input.isRequired,
                         memberFieldId: memberFieldId, kind: input.kind == .scalar ? nil : input.kind)
        }
    }
}
