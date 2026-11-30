//
//  BrowserAuthentication.swift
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
import NIOSSL
import Vapor

struct BrowserAuthentication: Sendable {
    private struct Settings: Decodable {
        let appOrigin: String
        let provider: BrowserOIDC.Provider
        let clientSecretFile: String
        let trustFile: String?
        let workspaces: [WorkspaceMemberships.Workspace]
        let membershipsFile: String
    }

    let origin: String
    let providers: [WorkspaceID: BrowserOIDC]
    let workspaces: [WorkspaceSummary]
    let memberships: WorkspaceMemberships?

    static func configure(_ app: Application, certificatePath: String) throws -> Self {
        if let path = Environment.get("ROWFRAME_OIDC_CONFIG_FILE") {
            return try configured(app, path: path)
        }
        guard app.environment == .development else {
            throw StartupError("Set ROWFRAME_OIDC_CONFIG_FILE for non-development sign-in.")
        }
        return try development(app, certificatePath: certificatePath)
    }

    func access(for identity: OIDCIdentity, in workspace: WorkspaceID) -> WorkspaceAccess? {
        guard let oidc = providers[workspace], identity.issuer.utf8.elementsEqual(oidc.provider.issuer.utf8) else {
            return nil
        }
        if let memberships {
            guard let member = try? memberships.membership(for: identity, in: workspace),
                  let summary = memberships.workspaces[workspace]?.summary else { return nil }
            return WorkspaceAccess(workspace: workspace, identity: identity, displayName: member.displayName,
                                   role: member.role, summary: summary)
        }
        return workspace.fixture?.access(for: identity)
    }

    private static func configured(_ app: Application, path: String) throws -> Self {
        let invalid = StartupError("Invalid configured OIDC settings. See the local development guide.")
        guard let settings = try? JSONDecoder().decode(Settings.self, from: readFile(path, limit: 16_384)),
              let origin = httpsURL(settings.appOrigin), origin.percentEncodedPath.isEmpty, origin.port != 443,
              origin.host == origin.host?.lowercased(), origin.host == origin.percentEncodedHost,
              [settings.provider.issuer, settings.provider.authorizationEndpoint, settings.provider.tokenEndpoint,
               settings.provider.jwksURI].allSatisfy({ httpsURL($0) != nil }),
              !FixtureWorkspace.allCases.contains(where: { $0.provider.issuer == settings.provider.issuer }),
              settings.provider.issuer.utf8.count <= 255, validText(settings.provider.clientID, limit: 255) else {
            throw invalid
        }
        let secret = try readSecret(settings.clientSecretFile)
        let memberships = try WorkspaceMemberships(workspaces: settings.workspaces, file: settings.membershipsFile,
                                                  issuer: settings.provider.issuer)
        try configureHTTPClient(app, trustPath: settings.trustFile)
        let oidc = BrowserOIDC(provider: settings.provider, redirectURI: settings.appOrigin + "/auth/callback", clientSecret: secret)
        let providers = memberships.workspaces.mapValues { _ in oidc }
        return Self(origin: settings.appOrigin, providers: providers, workspaces: settings.workspaces.map(\.summary),
                    memberships: memberships)
    }

    private static func development(_ app: Application, certificatePath: String) throws -> Self {
        let origin = "https://127.0.0.1:8443"
        let workspaces = FixtureWorkspace.allCases
        let configuredPath = Environment.get("ROWFRAME_OIDC_SECRET_FILE")
        let secretPath = configuredPath ?? ".tls/oidc-client-secret"
        if configuredPath == nil && !FileManager.default.fileExists(atPath: secretPath) {
            return Self(origin: origin, providers: [:], workspaces: workspaces.map(\.summary), memberships: nil)
        }
        let secret = try readSecret(secretPath)
        guard secret.utf8.count == 64, secret.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw StartupError("Invalid development OIDC client secret. See README.md for local sign-in setup.")
        }
        try configureHTTPClient(app, trustPath: Environment.get("ROWFRAME_OIDC_TRUST_FILE") ?? certificatePath)
        let providers = Dictionary(uniqueKeysWithValues: workspaces.map { workspace in
            (workspace.id, BrowserOIDC(provider: workspace.provider, redirectURI: origin + "/auth/callback", clientSecret: secret))
        })
        return Self(origin: origin, providers: providers, workspaces: workspaces.map(\.summary), memberships: nil)
    }

    private static func httpsURL(_ value: String) -> URLComponents? {
        guard validText(value, limit: 2048), let url = URLComponents(string: value), url.string == value,
              url.scheme == "https", let host = url.host, !host.isEmpty, url.url != nil,
              url.port.map({ (1...65535).contains($0) }) ?? true,
              url.user == nil, url.password == nil, url.fragment == nil, url.query == nil else { return nil }
        return url
    }

    private static func validText(_ value: String, limit: Int) -> Bool {
        (1...limit).contains(value.utf8.count) && value.utf8.allSatisfy { (33...126).contains($0) }
    }

    private static func readSecret(_ path: String) throws -> String {
        guard let data = try? readFile(path, limit: 4096), let text = String(data: data, encoding: .utf8) else {
            throw StartupError("Could not read the OIDC client secret file.")
        }
        let secret = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard validText(secret, limit: 4096) else { throw StartupError("Invalid OIDC client secret file.") }
        return secret
    }

    private static func readFile(_ path: String, limit: Int) throws -> Data {
        let file = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        defer { try? file.close() }
        guard let data = try file.read(upToCount: limit + 1), data.count <= limit else {
            throw StartupError("OIDC configuration file is empty or too large.")
        }
        return data
    }

    private static func configureHTTPClient(_ app: Application, trustPath: String?) throws {
        var tls = TLSConfiguration.makeClientConfiguration()
        if let trustPath {
            guard let certificates = try? NIOSSLCertificate.fromPEMFile(trustPath), !certificates.isEmpty else {
                throw StartupError("Could not load OIDC trust certificates.")
            }
            #if canImport(Darwin)
            // Use SecTrust for the local development trust anchor.
            tls.additionalTrustRoots = [.certificates(certificates)]
            #else
            tls.trustRoots = .certificates(certificates)
            #endif
        }
        var client = app.http.client.configuration
        client.tlsConfiguration = tls
        client.redirectConfiguration = .disallow
        client.timeout.connect = .seconds(3)
        client.timeout.read = .seconds(5)
        app.http.client.configuration = client
    }
}
