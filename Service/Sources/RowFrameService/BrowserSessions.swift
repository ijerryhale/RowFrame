import Crypto
import Foundation
import Vapor

enum AuthCookie {
    static let session = "__Host-rowframe-session"
    static let login = "__Host-rowframe-login"

    static func value(_ token: String, maxAge: Int) -> HTTPCookies.Value {
        .init(string: token, maxAge: maxAge, path: "/", isSecure: true, isHTTPOnly: true, sameSite: .lax)
    }
}

enum AuthToken {
    static func random() -> String {
        var generator = SystemRandomNumberGenerator()
        let bytes = (0..<32).map { _ in UInt8.random(in: .min ... .max, using: &generator) }
        return encode(bytes)
    }

    static func challenge(for verifier: String) -> String {
        encode(SHA256.hash(data: Data(verifier.utf8)))
    }

    static func matches(_ supplied: String, _ expected: String) -> Bool {
        SHA256.hash(data: Data(supplied.utf8)) == SHA256.hash(data: Data(expected.utf8))
    }

    private static func encode(_ bytes: some Sequence<UInt8>) -> String {
        Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

struct LoginAttempt: Sendable {
    let state = AuthToken.random()
    let nonce = AuthToken.random()
    let verifier = AuthToken.random()
    let workspace: FixtureWorkspace
    let issuer: String
    let expiresAt: Date
}

struct BrowserSession: Authenticatable, Sendable {
    let id = AuthToken.random()
    let csrfToken = AuthToken.random()
    let account: FixtureAccount
    let workspace: FixtureWorkspace
    let expiresAt: Date
}

actor BrowserSessions {
    static let loginLifetime = 5 * 60
    static let sessionLifetime = 60 * 60

    private var logins: [String: LoginAttempt] = [:]
    private var sessions: [String: BrowserSession] = [:]

    func beginLogin(workspace: FixtureWorkspace, issuer: String, replacing previous: String?) -> (String, LoginAttempt) {
        let now = Date()
        logins = logins.filter { $0.value.expiresAt > now }
        if let previous { logins.removeValue(forKey: previous) }
        let id = AuthToken.random()
        let attempt = LoginAttempt(
            workspace: workspace, issuer: issuer,
            expiresAt: now.addingTimeInterval(TimeInterval(Self.loginLifetime))
        )
        logins[id] = attempt
        return (id, attempt)
    }

    func consumeLogin(id: String, state: String) -> LoginAttempt? {
        guard let attempt = logins[id], AuthToken.matches(state, attempt.state) else { return nil }
        logins.removeValue(forKey: id)
        return attempt.expiresAt > Date() ? attempt : nil
    }

    func startSession(account: FixtureAccount, workspace: FixtureWorkspace, replacing previous: String?) -> BrowserSession {
        let now = Date()
        sessions = sessions.filter { $0.value.expiresAt > now }
        if let previous { sessions.removeValue(forKey: previous) }
        let session = BrowserSession(
            account: account, workspace: workspace,
            expiresAt: now.addingTimeInterval(TimeInterval(Self.sessionLifetime))
        )
        sessions[session.id] = session
        return session
    }

    func session(id: String?) -> BrowserSession? {
        guard let id, let session = sessions[id] else { return nil }
        guard session.expiresAt > Date() else {
            sessions.removeValue(forKey: id)
            return nil
        }
        return session
    }

    func signOut(id: String) {
        sessions.removeValue(forKey: id)
    }
}

struct RequireBrowserSession: AsyncMiddleware {
    let sessions: BrowserSessions

    func respond(to request: Request, chainingTo next: any AsyncResponder) async throws -> Response {
        guard let session = await sessions.session(id: request.cookies[AuthCookie.session]?.string) else {
            throw APIProblem(.unauthorized, code: "authentication_required", message: "Sign in to continue.")
        }
        request.auth.login(session)
        return try await next.respond(to: request)
    }
}

struct RequireCSRF: AsyncMiddleware {
    func respond(to request: Request, chainingTo next: any AsyncResponder) async throws -> Response {
        let session = try request.auth.require(BrowserSession.self)
        let tokens = request.headers["X-CSRF-Token"]
        guard request.headers.first(name: .origin) == DevelopmentOIDC.appOrigin,
              tokens.count == 1, tokens[0].utf8.count == 43,
              AuthToken.matches(tokens[0], session.csrfToken) else {
            throw APIProblem(.forbidden, code: "csrf_invalid", message: "The request could not be verified.")
        }
        return try await next.respond(to: request)
    }
}

struct APIProblem: Error {
    let status: HTTPResponseStatus
    let code: String
    let message: String
    let details: [APIErrorBody.Detail]?

    init(_ status: HTTPResponseStatus, code: String, message: String, details: [APIErrorBody.Detail]? = nil) {
        self.status = status
        self.code = code
        self.message = message
        self.details = details
    }
}

struct APIErrorBody: Content {
    struct Detail: Content {
        let path: String
        let message: String
    }

    let code: String
    let message: String
    var details: [Detail]? = nil
}

struct PrivateAPIResponses: AsyncMiddleware {
    func respond(to request: Request, chainingTo next: any AsyncResponder) async throws -> Response {
        let response: Response
        do {
            response = try await next.respond(to: request)
        } catch let problem as APIProblem {
            response = Response(status: problem.status)
            try response.content.encode(APIErrorBody(code: problem.code, message: problem.message, details: problem.details))
        }
        response.headers.replaceOrAdd(name: .cacheControl, value: "no-store")
        return response
    }
}
