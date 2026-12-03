//
//  WorkspaceConnectionProfile.swift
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

enum ConnectionEngine: String, Codable, Sendable { case mysql, postgresql }

struct ConnectionReading: Content {
    let tlsVersion: String
    let tlsCipher: String
}

enum WorkspaceConnectionProfile: Content, Equatable {
    case mysql(MySQLConnectionProfile)
    case postgresql(PostgresConnectionProfile)

    private enum EngineKey: String, CodingKey { case engine, schema }

    init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: EngineKey.self)
        let engine = fields.contains(.engine) ? try fields.decode(ConnectionEngine.self, forKey: .engine) : .mysql
        switch engine {
        case .mysql:
            guard !fields.contains(.schema) else { throw MySQLProfileError.invalidProfile }
            self = .mysql(try MySQLConnectionProfile(from: decoder))
        case .postgresql:
            self = .postgresql(try PostgresConnectionProfile(from: decoder))
        }
    }

    func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: EngineKey.self)
        try fields.encode(selection.engine, forKey: .engine)
        switch self {
        case .mysql(let profile): try profile.encode(to: encoder)
        case .postgresql(let profile): try profile.encode(to: encoder)
        }
    }

    var selection: WorkspaceConnectionSelection {
        switch self {
        case .mysql(let profile): profile.selection
        case .postgresql(let profile): profile.selection
        }
    }
}

struct WorkspaceConnectionSelection: Content, Hashable {
    let engine: ConnectionEngine
    let host: String
    let port: Int
    let tlsTrust: String
    let secretRef: String
}

struct PostgresConnectionProfile: Codable, Equatable, Sendable {
    static let defaultPort = 5432

    static func isIdentifier(_ value: String) -> Bool {
        (1...63).contains(value.utf8.count) && !value.utf8.contains(0)
    }

    let name: String
    let host: String
    let port: Int
    let database: String
    let schema: String
    let tlsTrust: String
    let secretRef: String
    let allowedSchemas: [String]
    let allowedViews: [MySQLCatalogView]

    init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        name = try fields.decode(String.self, forKey: .name)
        host = try fields.decode(String.self, forKey: .host)
        port = fields.contains(.port) ? try fields.decode(Int.self, forKey: .port) : Self.defaultPort
        database = try fields.decode(String.self, forKey: .database)
        schema = try fields.decode(String.self, forKey: .schema)
        tlsTrust = try fields.decode(String.self, forKey: .tlsTrust)
        secretRef = try fields.decode(String.self, forKey: .secretRef)
        allowedSchemas = try fields.decode([String].self, forKey: .allowedSchemas)
        allowedViews = try fields.decode([MySQLCatalogView].self, forKey: .allowedViews)
    }

    var selection: WorkspaceConnectionSelection {
        .init(engine: .postgresql, host: host.lowercased(), port: port, tlsTrust: tlsTrust, secretRef: secretRef)
    }

    func allows(_ view: DatasetSourceName) -> Bool {
        allowedSchemas.contains(view.schema) || allowedViews.contains { $0.schema == view.schema && $0.view == view.name }
    }
}
