//
//  PivotDiagnostics.swift
//  RowFrame
//
//  Copyright (c) 2026 Jerry Hale.
//
//  This file is part of RowFrame and is licensed under the GNU Affero
//  General Public License, version 3 only. See LICENSE for the full text.
//
//  SPDX-License-Identifier: AGPL-3.0-only
//

import Vapor

struct RequestCorrelation: AsyncMiddleware {
    private struct Identifier: StorageKey { typealias Value = UUID }

    static func id(for request: Request) -> UUID {
        if let id = request.storage[Identifier.self] { return id }
        let id = UUID()
        request.storage[Identifier.self] = id
        return id
    }

    func respond(to request: Request, chainingTo next: any AsyncResponder) async throws -> Response {
        let id = Self.id(for: request).uuidString.lowercased()
        // Vapor's built-in ID may come from an arbitrary client header.
        request.logger[metadataKey: "request-id"] = .string(id)
        let response = try await next.respond(to: request)
        response.headers.replaceOrAdd(name: .xRequestId, value: id)
        return response
    }
}

struct PivotDiagnostics: Sendable {
    enum Operation: String, Encodable, Sendable { case run, refresh, cancel }
    enum Reason: String, Encodable, Sendable {
        case requested, superseded, sessionEnded, accessChanged
        case databaseTimeout, serviceDeadline, sourceChanged, resultBudget, currencyScope, joinFanOut, queryFailed
    }

    struct Counts: Encodable, Sendable {
        let groups: Int
        let rowPaths: Int
        let columnPaths: Int
        let logicalCells: Int
    }

    private enum Event: String, Encodable { case accepted, cancel, terminal }

    private struct Record: Encodable {
        let event: Event
        let requestId: String
        let queryId: String
        let operation: Operation
        var planningMs: Int? = nil
        var executionMs: Int? = nil
        var status: PivotJobStatus.State? = nil
        var reason: Reason? = nil
        var counts: Counts? = nil
    }

    static let logger = Logger(label: "RowFrame.Pivot")

    let requestID: UUID
    let operation: Operation
    let planningStarted: ContinuousClock.Instant

    func accepted(queryID: String) {
        Self.log(.init(event: .accepted, requestId: requestID.uuidString.lowercased(), queryId: queryID,
                       operation: operation, planningMs: Self.elapsed(since: planningStarted), status: .queued))
    }

    static func cancel(requestID: UUID, queryID: String) {
        log(.init(event: .cancel, requestId: requestID.uuidString.lowercased(), queryId: queryID, operation: .cancel))
    }

    func terminal(queryID: String, status: PivotJobStatus.State, executionStarted: ContinuousClock.Instant?, reason: Reason?, counts: Counts?) {
        Self.log(.init(event: .terminal, requestId: requestID.uuidString.lowercased(), queryId: queryID,
                       operation: operation, executionMs: executionStarted.map(Self.elapsed(since:)) ?? 0,
                       status: status, reason: reason, counts: counts))
    }

    private static func elapsed(since start: ContinuousClock.Instant) -> Int {
        let elapsed = start.duration(to: .now).components
        return Int(elapsed.seconds) * 1_000 + Int(elapsed.attoseconds / 1_000_000_000_000_000)
    }

    private static func log(_ record: Record) {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.outputFormatting = .sortedKeys
        if let data = try? encoder.encode(record) {
            logger.info("Pivot diagnostics \(String(decoding: data, as: UTF8.self))")
        }
    }
}
