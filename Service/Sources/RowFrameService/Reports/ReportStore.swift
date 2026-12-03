//
//  ReportStore.swift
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
import NIOCore
import Vapor

enum ReportStoreError: Error {
    case notFound
    case invalidRecord
    case changed
}

struct ReportOwner: Sendable {
    let workspaceID: String
    let issuer: String
    let subject: String

    init(_ access: WorkspaceAccess) {
        workspaceID = access.workspace.rawValue
        issuer = access.identity.issuer
        subject = access.identity.subject
    }
}

protocol ReportStore: Sendable {
    func list(owner: ReportOwner, on loop: any EventLoop) async throws -> [SavedReport]
    func find(id: String, owner: ReportOwner, on loop: any EventLoop) async throws -> SavedReport
    func create(_ input: SaveReportRequest, owner: ReportOwner, on loop: any EventLoop) async throws -> SavedReport
    func update(_ input: SaveReportRequest, replacing current: SavedReport, owner: ReportOwner,
                on loop: any EventLoop) async throws -> SavedReport
    func rename(_ current: SavedReport, name: String, owner: ReportOwner, on loop: any EventLoop) async throws -> SavedReport
    func duplicate(_ current: SavedReport, name: String, owner: ReportOwner, on loop: any EventLoop) async throws -> SavedReport
    func delete(_ current: SavedReport, owner: ReportOwner, on loop: any EventLoop) async throws
}

enum ReportStoreConfiguration {
    static let username = "rowframe_report_store"

    static func open(engine: String? = Environment.get("ROWFRAME_REPORT_STORE_ENGINE")) throws -> (any ReportStore)? {
        switch engine {
        case nil, ConnectionEngine.mysql.rawValue:
            // Preserve startup without a configured writer for read-only workspace and pivot use.
            return try? MySQLReportStore()
        case ConnectionEngine.postgresql.rawValue:
            return try PostgresReportStore()
        default:
            throw StartupError("ROWFRAME_REPORT_STORE_ENGINE must be mysql or postgresql.")
        }
    }
}

extension SavedReport {
    init(storedID id: String, name: String, datasetID: String, updatedAt: String, json: String) throws {
        let definition = try JSONDecoder().decode(ReportDefinition.self, from: Data(json.utf8))
        guard definition.isSupported, definition.pivot.datasetId == datasetID else {
            throw ReportStoreError.invalidRecord
        }
        self.init(id: id, name: name, updatedAt: updatedAt, definition: definition)
    }
}
