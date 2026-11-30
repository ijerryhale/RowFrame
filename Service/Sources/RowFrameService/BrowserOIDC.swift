//
//  BrowserOIDC.swift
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
import Vapor

struct BrowserOIDC: Sendable {
    struct Provider: Decodable, Sendable {
        let issuer: String
        let clientID: String
        let authorizationEndpoint: String
        let tokenEndpoint: String
        let jwksURI: String
        let requireCallbackIssuer: Bool?
    }

    let provider: Provider
    let redirectURI: String
    let clientSecret: String

    func acceptsCallbackIssuer(_ issuer: String?) -> Bool {
        if let issuer { return issuer.utf8.elementsEqual(provider.issuer.utf8) }
        return provider.requireCallbackIssuer == false
    }

    func authorizationURL(using client: any Client, attempt: LoginAttempt) async throws -> String {
        try await validateDiscovery(using: client)
        guard var url = URLComponents(string: provider.authorizationEndpoint) else { throw OIDCFailure.invalidProvider }
        url.queryItems = [
            .init(name: "client_id", value: provider.clientID),
            .init(name: "redirect_uri", value: redirectURI),
            .init(name: "response_type", value: "code"),
            .init(name: "scope", value: "openid"),
            .init(name: "state", value: attempt.state),
            .init(name: "nonce", value: attempt.nonce),
            .init(name: "code_challenge", value: AuthToken.challenge(for: attempt.verifier)),
            .init(name: "code_challenge_method", value: "S256"),
            .init(name: "prompt", value: "login"),
        ]
        // OAuth query values use form decoding, which treats a bare plus as a space.
        url.percentEncodedQuery = url.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let value = url.string else { throw OIDCFailure.invalidProvider }
        return value
    }

    func authenticate(using client: any Client, code: String, attempt: LoginAttempt) async throws -> OIDCIdentity {
        try await validateDiscovery(using: client)
        var headers = HTTPHeaders()
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        guard let username = provider.clientID.addingPercentEncoding(withAllowedCharacters: allowed),
              let password = clientSecret.addingPercentEncoding(withAllowedCharacters: allowed) else {
            throw OIDCFailure.invalidProvider
        }
        headers.basicAuthorization = BasicAuthorization(username: username, password: password)
        let tokens = try await client.post(URI(string: provider.tokenEndpoint), headers: headers, content: CodeExchange(
            redirectURI: redirectURI,
            code: code,
            verifier: attempt.verifier
        ))
        guard tokens.status == .ok else { throw OIDCFailure.invalidIdentity }
        let token = try tokens.content.decode(TokenResponse.self).idToken

        let keys = try await client.get(URI(string: provider.jwksURI))
        guard keys.status == .ok else { throw OIDCFailure.invalidProvider }
        let jwks = try keys.content.decode(JWKS.self, using: JSONDecoder())
        let header = try DefaultJWTParser().parse(Data(token.utf8), as: IdentityClaims.self).header
        guard header.alg == "RS256", let kid = header.kid,
              var key = jwks.find(identifier: kid, type: .rsa), key.algorithm == nil || key.algorithm == .rs256 else {
            throw OIDCFailure.invalidIdentity
        }
        key.algorithm = .rs256
        let keyCollection = try await JWTKeyCollection().add(jwk: key)
        let identity = try await keyCollection.verify(token, as: IdentityClaims.self, expectedAudience: provider.clientID)
        guard identity.issuer.utf8.elementsEqual(provider.issuer.utf8),
              identity.authorizedParty == nil || identity.authorizedParty == provider.clientID,
              AuthToken.matches(identity.nonce, attempt.nonce), !identity.subject.isEmpty else {
            throw OIDCFailure.invalidIdentity
        }
        return OIDCIdentity(issuer: identity.issuer, subject: identity.subject)
    }

    private func validateDiscovery(using client: any Client) async throws {
        let issuerPath = provider.issuer.hasSuffix("/") ? String(provider.issuer.dropLast()) : provider.issuer
        let response = try await client.get(URI(string: issuerPath + "/.well-known/openid-configuration"))
        guard response.status == .ok else { throw OIDCFailure.invalidProvider }
        let metadata = try response.content.decode(ProviderMetadata.self)
        guard metadata.issuer.utf8.elementsEqual(provider.issuer.utf8),
              metadata.authorizationEndpoint.utf8.elementsEqual(provider.authorizationEndpoint.utf8),
              metadata.tokenEndpoint.utf8.elementsEqual(provider.tokenEndpoint.utf8),
              metadata.jwksURI.utf8.elementsEqual(provider.jwksURI.utf8) else {
            throw OIDCFailure.invalidProvider
        }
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
