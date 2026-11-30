//
//  PivotResultProofTests.swift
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
import XCTest
@testable import RowFrameService

final class PivotResultProofTests: XCTestCase {
    private struct Job: PivotJobCacheEntry {
        let finishedAt: ContinuousClock.Instant?
    }

    func testCacheExpiryAndCapacityEvictionLeaveProofValid() throws {
        let completedAt = ContinuousClock.now
        let proofs = PivotResultProofs(origin: completedAt)
        let session = try makeSession(expiresAt: completedAt.advanced(by: .seconds(3_600)))
        let definition = PivotRequest(datasetId: "orders", rows: ["customer"], columns: [],
                                      measures: ["row-count"], filters: [], inputs: [])
        let oldID = "query-old"
        let binding = try PivotResultProofs.binding(queryID: oldID, definition: definition, session: session)
        let permissions = makePermissions()
        let proof = try XCTUnwrap(proofs.issue(for: binding, permissions: permissions, fixtureColumns: ["customer_number"],
                                               completedAt: completedAt, sessionExpiresAt: session.expiresAt))

        var full = PivotJobCache<Job>()
        full.insert(.init(finishedAt: completedAt), id: oldID)
        let later = completedAt.advanced(by: .seconds(1))
        full.insert(.init(finishedAt: nil), id: "active")
        for index in 0..<63 {
            full.insert(.init(finishedAt: later), id: "new-\(index)")
        }
        XCTAssertNil(full[oldID])
        XCTAssertNotNil(full["active"])
        XCTAssertEqual(full.entries.count, 64)
        XCTAssertNotNil(proofs.open(proof, for: binding, now: later))

        var aging = PivotJobCache<Job>()
        aging.insert(.init(finishedAt: completedAt), id: oldID)
        let fiveMinutes = completedAt.advanced(by: .seconds(300))
        aging.prune(at: fiveMinutes)
        XCTAssertNotNil(aging[oldID])
        let justPast = fiveMinutes.advanced(by: .nanoseconds(1))
        aging.prune(at: justPast)
        XCTAssertNil(aging[oldID])
        let current = try XCTUnwrap(proofs.open(proof, for: binding, now: justPast))
        XCTAssertTrue(try proofs.matches(current, permissions: permissions))
        XCTAssertEqual(current.fixtureColumns, ["customer_number"])
        let deadline = completedAt.advanced(by: .seconds(1_800))
        XCTAssertTrue(proofs.isCurrent(current, now: deadline.advanced(by: .nanoseconds(-1))))
        XCTAssertFalse(proofs.isCurrent(current, now: deadline))
        XCTAssertNil(proofs.open(proof, for: binding, now: deadline))
    }

    func testProofBindsQueryDefinitionSessionIdentityAndCurrentPermissions() throws {
        let completedAt = ContinuousClock.now
        let sessionDeadline = completedAt.advanced(by: .seconds(45))
        let proofs = PivotResultProofs(origin: completedAt)
        let session = try makeSession(expiresAt: sessionDeadline)
        let definition = PivotRequest(datasetId: "orders", rows: ["customer"], columns: [],
                                      measures: ["row-count"], filters: [], inputs: [])
        let differentDefinition = PivotRequest(datasetId: "orders", rows: [], columns: ["customer"],
                                               measures: ["row-count"], filters: [], inputs: [])
        let id = "query-id"
        let binding = try PivotResultProofs.binding(queryID: id, definition: definition, session: session)
        let proof = try XCTUnwrap(proofs.issue(for: binding, permissions: makePermissions(), fixtureColumns: nil,
                                               completedAt: completedAt, sessionExpiresAt: sessionDeadline))
        let otherSessions = [
            try makeSession(id: "new-session", expiresAt: sessionDeadline),
            try makeSession(workspace: "fixture-test", expiresAt: sessionDeadline),
            try makeSession(issuer: "https://other.example", expiresAt: sessionDeadline),
            try makeSession(subject: "another-analyst", expiresAt: sessionDeadline),
        ]
        for other in otherSessions {
            let wrong = try PivotResultProofs.binding(queryID: id, definition: definition, session: other)
            XCTAssertNil(proofs.open(proof, for: wrong, now: completedAt))
        }
        let otherQuery = try PivotResultProofs.binding(queryID: "another-query", definition: definition, session: session)
        let otherDefinition = try PivotResultProofs.binding(queryID: id, definition: differentDefinition, session: session)
        XCTAssertNil(proofs.open(proof, for: otherQuery, now: completedAt))
        XCTAssertNil(proofs.open(proof, for: otherDefinition, now: completedAt))
        var bytes = try XCTUnwrap(Data(base64Encoded: proof))
        bytes[0] ^= 1
        XCTAssertNil(proofs.open(bytes.base64EncodedString(), for: binding, now: completedAt))
        XCTAssertNil(PivotResultProofs(origin: completedAt).open(proof, for: binding, now: completedAt))

        let authorization = try XCTUnwrap(proofs.open(proof, for: binding, now: sessionDeadline.advanced(by: .nanoseconds(-1))))
        XCTAssertFalse(try proofs.matches(authorization, permissions: makePermissions(source: "new-source")))
        XCTAssertFalse(try proofs.matches(authorization, permissions: makePermissions(rows: .customers([124]))))
        XCTAssertFalse(try proofs.matches(authorization, permissions: makePermissions(policy: "updated")))
        XCTAssertNil(proofs.open(proof, for: binding, now: sessionDeadline))
        XCTAssertNil(try proofs.issue(for: binding, permissions: makePermissions(), fixtureColumns: nil,
                                      completedAt: sessionDeadline, sessionExpiresAt: sessionDeadline))
    }

    private func makeSession(
        id: String = "session", workspace: String = "fixture", issuer: String = "https://issuer.example",
        subject: String = "analyst", expiresAt: ContinuousClock.Instant
    ) throws -> BrowserSession {
        try BrowserSession(id: id, identity: .init(issuer: issuer, subject: subject),
                           workspace: XCTUnwrap(WorkspaceID(rawValue: workspace)), expiresAt: expiresAt, expiry: Task {})
    }

    private func makePermissions(
        source: String = "connection", rows: WorkspaceRowScope = .customers([124, 141]), policy: String = "policy"
    ) -> PivotPermissions {
        .init(workspace: "fixture", dataset: "orders", definitionRevision: "v1", sourceRevision: source,
              role: .restrictedAnalyst, rows: rows, policyRevision: policy)
    }
}
