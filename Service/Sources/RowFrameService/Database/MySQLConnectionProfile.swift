//
//  MySQLConnectionProfile.swift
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

struct MySQLConnectionProfile: Content, Equatable {
    let name: String
    let host: String
    let port: Int
    let database: String
    let tlsTrust: String
    let secretRef: String
    let allowedSchemas: [String]
    let allowedViews: [MySQLCatalogView]

    var selection: WorkspaceConnectionSelection {
        .init(engine: .mysql, host: host.lowercased(), port: port, tlsTrust: tlsTrust, secretRef: secretRef)
    }

    func allows(_ source: MySQLCatalogView) -> Bool {
        allowedSchemas.contains(source.schema) || allowedViews.contains(source)
    }
}

struct MySQLCatalogView: Codable, Equatable, Sendable {
    let schema: String
    let view: String

    var sql: String { "\(Self.quote(schema)).\(Self.quote(view))" }

    static func quote(_ identifier: String) -> String {
        "`" + identifier.replacingOccurrences(of: "`", with: "``") + "`"
    }

    static func isIdentifier(_ value: String) -> Bool {
        (1 ... 64).contains(value.utf8.count) && value.utf8.allSatisfy {
            (48 ... 57).contains($0) || (65 ... 90).contains($0) || (97 ... 122).contains($0) || $0 == 95
        }
    }
}

enum MySQLProfileError: String, Error, CustomStringConvertible {
    case invalidProfile = "invalid_profile"
    case profileStorageUnavailable = "profile_storage_unavailable"
    case networkPolicyUnavailable = "network_policy_unavailable"
    case targetNotAllowed = "target_not_allowed"
    case selectionNotAllowed = "profile_selection_not_allowed"
    case sourceNotAllowed = "source_not_allowed"
    case credentialsUnavailable = "credentials_unavailable"
    case trustUnavailable = "trust_unavailable"
    case tlsVerificationFailed = "tls_verification_failed"
    case connectionTimedOut = "connection_timed_out"
    case connectionFailed = "connection_failed"
    case sourceUnavailable = "source_unavailable"
    case engineUnavailable = "connection_engine_unavailable"

    static let queryUnavailable = APIProblem(.serviceUnavailable, code: "database_unavailable",
                                             message: "The workspace MySQL connection is unavailable.")

    var description: String { "\(rawValue): \(message)" }

    var message: String {
        switch self {
        case .invalidProfile: "Check the connection profile settings."
        case .profileStorageUnavailable: "The workspace profile could not be read or saved."
        case .networkPolicyUnavailable: "The operator's database network policy could not be read."
        case .targetNotAllowed: "The MySQL host and port are outside the approved network policy."
        case .selectionNotAllowed: "Choose a credential and TLS trust combination approved for this workspace and endpoint."
        case .sourceNotAllowed: "Approve a published dataset source in the connection profile."
        case .credentialsUnavailable: "Check the server-side reporting credential reference."
        case .trustUnavailable: "Check the server-side MySQL CA reference."
        case .tlsVerificationFailed: "Verify the MySQL certificate chain and hostname."
        case .connectionTimedOut: "MySQL did not respond within the connection test limit."
        case .connectionFailed: "Check that MySQL is reachable and accepts the reporting credentials."
        case .sourceUnavailable: "Check the approved sources, columns, and read grants."
        case .engineUnavailable: "This operation is unavailable for the selected connection engine."
        }
    }
}

struct WorkspaceNetworkPolicy: Sendable {
    struct Target: Decodable {
        struct References: Decodable {
            let tlsTrust: String
            let secretRef: String
        }
        let engine: ConnectionEngine
        let host: String
        let port: Int
        let address: String
        let workspaceProfiles: [String: [References]]?

        private enum CodingKeys: String, CodingKey { case engine, host, port, address, workspaceProfiles }

        init(from decoder: any Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            engine = fields.contains(.engine) ? try fields.decode(ConnectionEngine.self, forKey: .engine) : .mysql
            host = try fields.decode(String.self, forKey: .host)
            port = try fields.decode(Int.self, forKey: .port)
            address = try fields.decode(String.self, forKey: .address)
            workspaceProfiles = try fields.decodeIfPresent([String: [References]].self, forKey: .workspaceProfiles)
        }

        init(fixtureHost: String, port: Int) {
            engine = .mysql
            host = fixtureHost
            self.port = port
            address = fixtureHost.lowercased() == "localhost" ? "127.0.0.1" : fixtureHost
            workspaceProfiles = nil
        }
    }

    let file: String?
    let fixtureHost: String
    let fixturePort: Int

    func address(for selection: WorkspaceConnectionSelection) throws -> SocketAddress {
        let matching = try targets().filter {
            $0.engine == selection.engine && $0.port == selection.port && $0.host.lowercased() == selection.host
        }
        guard matching.count == 1, let target = matching.first,
              let address = try? SocketAddress(ipAddress: target.address, port: target.port) else {
            throw MySQLProfileError.targetNotAllowed
        }
        // A profile using an IP literal must verify that address, even when the policy pins its destination.
        if let literal = try? SocketAddress(ipAddress: selection.host, port: selection.port), address != literal {
            throw MySQLProfileError.targetNotAllowed
        }
        return address
    }

    func setupSelections(for workspace: WorkspaceID) throws -> [WorkspaceConnectionSelection] {
        try targets().flatMap { target in
            (target.workspaceProfiles?[workspace.rawValue] ?? []).map {
                WorkspaceConnectionSelection(engine: target.engine, host: target.host.lowercased(), port: target.port,
                                             tlsTrust: $0.tlsTrust, secretRef: $0.secretRef)
            }
        }
    }

    private func targets() throws -> [Target] {
        if let file {
            let url = URL(fileURLWithPath: file)
            guard let configured = try? readMySQLSettings([Target].self, from: url) else {
                throw MySQLProfileError.networkPolicyUnavailable
            }
            return configured
        }
        return [Target(fixtureHost: fixtureHost, port: fixturePort)]
    }
}

func readMySQLSettings<T: Decodable>(_ type: T.Type, from url: URL) throws -> T {
    let file = try FileHandle(forReadingFrom: url)
    defer { try? file.close() }
    let limit = 16_384
    guard let data = try file.read(upToCount: limit + 1), data.count <= limit else { throw MySQLProfileError.invalidProfile }
    return try JSONDecoder().decode(type, from: data)
}
