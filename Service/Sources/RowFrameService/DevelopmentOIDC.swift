import Foundation
import JWTKit
import NIOSSL
import Vapor

struct DevelopmentOIDC: Sendable {
    static let appOrigin = "https://127.0.0.1:8443"
    static let issuer = "https://127.0.0.1:8444"
    private static let clientID = "rowframe-local"
    private static let redirectURI = appOrigin + "/auth/callback"

    let clientSecret: String

    static func configure(_ app: Application, certificatePath: String) throws -> Self? {
        guard app.environment == .development else { return nil }
        let configuredPath = Environment.get("ROWFRAME_OIDC_SECRET_FILE")
        let secretPath = configuredPath ?? ".tls/oidc-client-secret"
        if configuredPath == nil && !FileManager.default.fileExists(atPath: secretPath) {
            return nil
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
        return Self(clientSecret: secret)
    }

    func authorizationURL(using client: any Client, attempt: LoginAttempt) async throws -> String {
        let metadata = try await discover(using: client)
        guard var url = URLComponents(string: metadata.authorizationEndpoint) else { throw OIDCFailure.invalidProvider }
        url.queryItems = [
            .init(name: "client_id", value: Self.clientID),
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

    func authenticate(using client: any Client, code: String, attempt: LoginAttempt) async throws -> FixtureAccount {
        let metadata = try await discover(using: client)
        var headers = HTTPHeaders()
        headers.basicAuthorization = BasicAuthorization(username: Self.clientID, password: clientSecret)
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
        let identity = try await keyCollection.verify(token, as: IdentityClaims.self, expectedAudience: Self.clientID)
        guard identity.issuer == Self.issuer,
              identity.authorizedParty == nil || identity.authorizedParty == Self.clientID,
              AuthToken.matches(identity.nonce, attempt.nonce),
              let account = FixtureAccount(rawValue: identity.subject) else {
            throw OIDCFailure.invalidIdentity
        }
        return account
    }

    private func discover(using client: any Client) async throws -> ProviderMetadata {
        let response = try await client.get(URI(string: Self.issuer + "/.well-known/openid-configuration"))
        guard response.status == .ok else { throw OIDCFailure.invalidProvider }
        let metadata = try response.content.decode(ProviderMetadata.self)
        guard metadata.issuer == Self.issuer,
              [metadata.authorizationEndpoint, metadata.tokenEndpoint, metadata.jwksURI].allSatisfy(Self.isProviderEndpoint) else {
            throw OIDCFailure.invalidProvider
        }
        return metadata
    }

    private static func isProviderEndpoint(_ value: String) -> Bool {
        guard let url = URLComponents(string: value) else { return false }
        return url.scheme == "https" && url.host == "127.0.0.1" && url.port == 8444
            && url.user == nil && url.password == nil && url.fragment == nil && url.query == nil
    }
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
