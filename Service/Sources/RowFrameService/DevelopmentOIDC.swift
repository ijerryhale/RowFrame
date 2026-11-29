//
//  DevelopmentOIDC.swift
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
import JWTKit
import NIOSSL
import Vapor

struct DevelopmentOIDC: Sendable {
    struct Provider: Sendable {
        let port: Int
        let clientID: String
        var issuer: String { "https://127.0.0.1:\(port)" }

        func allowsEndpoint(_ value: String) -> Bool {
            guard let url = URLComponents(string: value) else { return false }
            return url.scheme == "https" && url.host == "127.0.0.1" && url.port == port
                && url.user == nil && url.password == nil && url.fragment == nil && url.query == nil
        }
    }

    static let appOrigin = "https://127.0.0.1:8443"
    private static let redirectURI = appOrigin + "/auth/callback"

    let provider: Provider
    private let clientSecret: String

    static func configure(_ app: Application, certificatePath: String) throws -> [FixtureWorkspace: Self] {
        guard app.environment == .development else { return [:] }
        let configuredPath = Environment.get("ROWFRAME_OIDC_SECRET_FILE")
        let secretPath = configuredPath ?? ".tls/oidc-client-secret"
        if configuredPath == nil && !FileManager.default.fileExists(atPath: secretPath) {
            return [:]
        }
        let secret = try String(contentsOfFile: secretPath, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        guard secret.utf8.count == 64, secret.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw StartupError("Invalid development OIDC client secret. See README.md for local sign-in setup.")
        }

        let trustPath = Environment.get("ROWFRAME_OIDC_TRUST_FILE") ?? certificatePath
        let certificates = try NIOSSLCertificate.fromPEMFile(trustPath)
        var tls = TLSConfiguration.makeClientConfiguration()
        #if canImport(Darwin)
        // Use SecTrust so the local macOS development leaf works as a trust anchor.
        tls.additionalTrustRoots = [.certificates(certificates)]
        #else
        tls.trustRoots = .certificates(certificates)
        #endif
        var client = app.http.client.configuration
        client.tlsConfiguration = tls
        client.redirectConfiguration = .disallow
        client.timeout.connect = .seconds(3)
        client.timeout.read = .seconds(5)
        app.http.client.configuration = client
        return Dictionary(uniqueKeysWithValues: FixtureWorkspace.allCases.map { workspace in
            (workspace, Self(provider: workspace.provider, clientSecret: secret))
        })
    }

    func authorizationURL(using client: any Client, attempt: LoginAttempt) async throws -> String {
        let metadata = try await discover(using: client)
        guard var url = URLComponents(string: metadata.authorizationEndpoint) else { throw OIDCFailure.invalidProvider }
        url.queryItems = [
            .init(name: "client_id", value: provider.clientID),
            .init(name: "redirect_uri", value: Self.redirectURI),
            .init(name: "response_type", value: "code"),
            .init(name: "scope", value: "openid"),
            .init(name: "state", value: attempt.state),
            .init(name: "nonce", value: attempt.nonce),
            .init(name: "code_challenge", value: AuthToken.challenge(for: attempt.verifier)),
            .init(name: "code_challenge_method", value: "S256"),
            .init(name: "prompt", value: "login"),
        ]
        guard let value = url.string else { throw OIDCFailure.invalidProvider }
        return value
    }

    func authenticate(using client: any Client, code: String, attempt: LoginAttempt) async throws -> OIDCIdentity {
        let metadata = try await discover(using: client)
        var headers = HTTPHeaders()
        headers.basicAuthorization = BasicAuthorization(username: provider.clientID, password: clientSecret)
        let tokens = try await client.post(URI(string: metadata.tokenEndpoint), headers: headers, content: CodeExchange(
            redirectURI: Self.redirectURI,
            code: code,
            verifier: attempt.verifier
        ))
        guard tokens.status == .ok else { throw OIDCFailure.invalidIdentity }
        let token = try tokens.content.decode(TokenResponse.self).idToken

        let keys = try await client.get(URI(string: metadata.jwksURI))
        guard keys.status == .ok else { throw OIDCFailure.invalidProvider }
        let jwks = try keys.content.decode(JWKS.self, using: JSONDecoder())
        let header = try DefaultJWTParser().parse(Data(token.utf8), as: IdentityClaims.self).header
        guard header.alg == "RS256", let kid = header.kid,
              let key = jwks.find(identifier: kid, type: .rsa), key.algorithm == .rs256 else {
            throw OIDCFailure.invalidIdentity
        }
        let keyCollection = try await JWTKeyCollection().add(jwk: key)
        let identity = try await keyCollection.verify(token, as: IdentityClaims.self, expectedAudience: provider.clientID)
        guard identity.issuer == provider.issuer,
              identity.authorizedParty == nil || identity.authorizedParty == provider.clientID,
              AuthToken.matches(identity.nonce, attempt.nonce), !identity.subject.isEmpty else {
            throw OIDCFailure.invalidIdentity
        }
        return OIDCIdentity(issuer: identity.issuer, subject: identity.subject)
    }

    private func discover(using client: any Client) async throws -> ProviderMetadata {
        let response = try await client.get(URI(string: provider.issuer + "/.well-known/openid-configuration"))
        guard response.status == .ok else { throw OIDCFailure.invalidProvider }
        let metadata = try response.content.decode(ProviderMetadata.self)
        guard metadata.issuer == provider.issuer,
              [metadata.authorizationEndpoint, metadata.tokenEndpoint, metadata.jwksURI].allSatisfy(provider.allowsEndpoint) else {
            throw OIDCFailure.invalidProvider
        }
        return metadata
    }
}

struct OIDCIdentity: Sendable {
    let issuer: String
    let subject: String
}

private enum OIDCFailure: Error {
    case invalidProvider
    case invalidIdentity
}

private struct ProviderMetadata: Content {
    let issuer: String
    let authorizationEndpoint: String
    let tokenEndpoint: String
    let jwksURI: String

    enum CodingKeys: String, CodingKey {
        case issuer
        case authorizationEndpoint = "authorization_endpoint"
        case tokenEndpoint = "token_endpoint"
        case jwksURI = "jwks_uri"
    }
}

private struct CodeExchange: Content {
    static let defaultContentType: HTTPMediaType = .urlEncodedForm
    let grantType = "authorization_code"
    let redirectURI: String
    let code: String
    let verifier: String

    enum CodingKeys: String, CodingKey {
        case grantType = "grant_type"
        case redirectURI = "redirect_uri"
        case code
        case verifier = "code_verifier"
    }
}

private struct TokenResponse: Content {
    let idToken: String

    enum CodingKeys: String, CodingKey {
        case idToken = "id_token"
    }
}

private struct IdentityClaims: JWTIdentityToken {
    let issuer: String
    let subject: String
    let audience: AudienceClaim
    let expires: ExpirationClaim
    let issued: IssuedAtClaim
    let notBefore: NotBeforeClaim?
    let nonce: String
    let authorizedParty: String?

    enum CodingKeys: String, CodingKey {
        case issuer = "iss"
        case subject = "sub"
        case audience = "aud"
        case expires = "exp"
        case issued = "iat"
        case notBefore = "nbf"
        case nonce
        case authorizedParty = "azp"
    }

    func verify(using algorithm: some JWTAlgorithm) throws {
        try expires.verifyNotExpired()
        try notBefore?.verifyNotBefore()
        guard algorithm.name == "RS256", issued.value <= Date().addingTimeInterval(60) else {
            throw OIDCFailure.invalidIdentity
        }
    }
}
