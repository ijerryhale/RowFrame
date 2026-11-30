//
//  PivotResultProofs.swift
//  RowFrame
//
//  Copyright (c) 2026 Jerry Hale.
//
//  This file is part of RowFrame and is licensed under the GNU Affero
//  General Public License, version 3 only. See LICENSE for the full text.
//
//  SPDX-License-Identifier: AGPL-3.0-only
//

import Crypto
import Foundation

struct PivotResultProofs: Sendable {
    static let maxLength = 4_096

    struct Authorization: Codable, Sendable {
        let expiresAfter: Duration
        let permissionsDigest: Data
        let fixtureColumns: [String]?
    }

    private struct Binding: Encodable {
        let queryID: String
        let sessionID: String
        let workspace: String
        let issuer: String
        let subject: String
        let definition: PivotRequest
    }

    private let origin: ContinuousClock.Instant
    private let key = SymmetricKey(size: .bits256)

    init(origin: ContinuousClock.Instant = .now) {
        self.origin = origin
    }

    static func binding(queryID: String, definition: PivotRequest, session: BrowserSession) throws -> Data {
        try digest(Binding(queryID: queryID, sessionID: session.id, workspace: session.workspace.rawValue,
                           issuer: session.identity.issuer, subject: session.identity.subject, definition: definition))
    }

    func issue(
        for binding: Data, permissions: PivotPermissions, fixtureColumns: [String]?,
        completedAt: ContinuousClock.Instant, sessionExpiresAt: ContinuousClock.Instant
    ) throws -> String? {
        let expiresAt = min(completedAt.advanced(by: .seconds(1_800)), sessionExpiresAt)
        guard expiresAt > completedAt else { return nil }
        let authorization = Authorization(expiresAfter: origin.duration(to: expiresAt),
                                          permissionsDigest: try Self.digest(permissions), fixtureColumns: fixtureColumns)
        let data = try JSONEncoder().encode(authorization)
        let encoded = try AES.GCM.seal(data, using: key, authenticating: binding).combined?.base64EncodedString()
        guard let encoded, encoded.utf8.count <= Self.maxLength else { return nil }
        return encoded
    }

    func open(_ proof: String, for binding: Data, now: ContinuousClock.Instant) -> Authorization? {
        guard proof.utf8.count <= Self.maxLength, let bytes = Data(base64Encoded: proof),
              let box = try? AES.GCM.SealedBox(combined: bytes),
              let data = try? AES.GCM.open(box, using: key, authenticating: binding),
              let authorization = try? JSONDecoder().decode(Authorization.self, from: data),
              isCurrent(authorization, now: now) else { return nil }
        return authorization
    }

    func isCurrent(_ authorization: Authorization, now: ContinuousClock.Instant) -> Bool {
        origin.duration(to: now) < authorization.expiresAfter
    }

    func remaining(_ authorization: Authorization, now: ContinuousClock.Instant) -> Duration {
        authorization.expiresAfter - origin.duration(to: now)
    }

    func matches(_ authorization: Authorization, permissions: PivotPermissions) throws -> Bool {
        try Self.digest(permissions) == authorization.permissionsDigest
    }

    private static func digest(_ value: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return Data(SHA256.hash(data: try encoder.encode(value)))
    }
}
