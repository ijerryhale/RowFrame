//
//  VerifyMySQLCommand.swift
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

struct VerifyMySQLCommand: AsyncCommand {
    struct Signature: CommandSignature {
        @Option(name: "workspace", help: "Fixture workspace ID. Defaults to fixture.")
        var workspace: String?
    }

    let help = "Read the approved MySQL fixture using verified TLS and print exact values as JSON."

    func run(using context: CommandContext, signature: Signature) async throws {
        let application = context.application
        guard let workspace = WorkspaceID(rawValue: signature.workspace ?? FixtureWorkspace.development.rawValue),
              workspace.fixture != nil else {
            throw StartupError("Choose a known fixture workspace.")
        }
        let profiles = WorkspaceConnectionProfiles()
        let source = try profiles.source(for: workspace, dataset: .orderDetails)
        let reading = try await profiles.database(for: source).verify(on: application.eventLoopGroup.next())
        try printMySQLReading(reading)
    }
}

struct ConfigureMySQLProfileCommand: AsyncCommand {
    struct Signature: CommandSignature {
        @Argument(name: "workspace", help: "Workspace ID.")
        var workspace: String

        @Argument(name: "profile", help: "Path to the proposed profile JSON file.")
        var file: String

        @Flag(name: "save", help: "Activate the profile after a successful connection test.")
        var save: Bool
    }

    private struct Receipt: Encodable {
        let workspace: String
        let saved: Bool
        let connection: ConnectionReading
    }

    let help = "Test a workspace MySQL profile and optionally save it."

    func run(using context: CommandContext, signature: Signature) async throws {
        guard let workspace = WorkspaceID(rawValue: signature.workspace) else {
            throw StartupError("Choose a valid workspace ID.")
        }
        let url = URL(fileURLWithPath: signature.file)
        guard case .mysql(let profile) = try? readMySQLSettings(WorkspaceConnectionProfile.self, from: url) else {
            throw MySQLProfileError.invalidProfile
        }
        let profiles = WorkspaceConnectionProfiles()
        let loop = context.application.eventLoopGroup.next()
        let reading = try await (signature.save ? profiles.save(profile, for: workspace, on: loop) : profiles.test(profile, for: workspace, on: loop))
        try printMySQLReading(Receipt(workspace: workspace.rawValue, saved: signature.save, connection: reading))
    }
}

private func printMySQLReading(_ reading: some Encodable) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    print(String(decoding: try encoder.encode(reading), as: UTF8.self))
}
