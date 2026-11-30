//
//  BrowserSessions.swift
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
    let id: String
    let csrfToken = AuthToken.random()
    let identity: OIDCIdentity
    let workspace: FixtureWorkspace
    let expiresAt: ContinuousClock.Instant
    let expiry: Task<Void, Never>

    var isActive: Bool { !expiry.isCancelled && ContinuousClock.now < expiresAt }

    func requireActive() throws {
        guard isActive else { throw APIProblem.authenticationRequired }
    }
}

actor BrowserSessions {
    static let loginLifetime = 5 * 60
    private static let defaultLifetime = 60 * 60

    private let jobs: PivotJobs
    private let lifetime: Int
    private let authentication: BrowserAuthentication
    private var logins: [String: LoginAttempt] = [:]
    private var sessions: [String: BrowserSession] = [:]

    init(jobs: PivotJobs, lifetime: Int, authentication: BrowserAuthentication) {
        self.jobs = jobs
        self.lifetime = lifetime
        self.authentication = authentication
    }

    static func configuredLifetime(for environment: Environment) throws -> Int {
        guard environment == .development, let value = Environment.get("ROWFRAME_SESSION_LIFETIME_SECONDS") else {
            return defaultLifetime
        }
        guard let seconds = Int(value), (1 ... defaultLifetime).contains(seconds) else {
            throw StartupError("ROWFRAME_SESSION_LIFETIME_SECONDS must be between 1 and \(defaultLifetime).")
        }
        return seconds
    }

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

    func startSession(
        identity: OIDCIdentity, workspace: FixtureWorkspace, replacing previous: String?
    ) async -> BrowserSession {
        let id = AuthToken.random()
        let expiresAt = ContinuousClock.now.advanced(by: .seconds(lifetime))
        let expiry = Task { [weak self] in
            do {
                try await Task.sleep(until: expiresAt, clock: .continuous)
            } catch {
                return
            }
            await self?.endSession(id: id)
        }
        let session = BrowserSession(
            id: id, identity: identity, workspace: workspace, expiresAt: expiresAt, expiry: expiry
        )
        sessions[id] = session
        if let previous { await endSession(id: previous) }
        return session
    }

    func session(id: String?) async -> (session: BrowserSession, access: WorkspaceAccess)? {
        guard let id, let session = sessions[id] else { return nil }
        guard session.isActive, let access = authentication.access(for: session.identity, in: session.workspace) else {
            await endSession(id: id)
            return nil
        }
        return (session, access)
    }

    func endSession(id: String) async {
        guard let session = sessions.removeValue(forKey: id) else { return }
        session.expiry.cancel()
        await jobs.endSession(owner: id)
    }
}

struct RequireBrowserSession: AsyncMiddleware {
    let sessions: BrowserSessions

    func respond(to request: Request, chainingTo next: any AsyncResponder) async throws -> Response {
        guard let (session, access) = await sessions.session(id: request.cookies[AuthCookie.session]?.string) else {
            throw APIProblem.authenticationRequired
        }
        // Browser reads can assert the editor's current session even when another tab replaces the cookie.
        let tokens = request.headers["X-CSRF-Token"]
        if request.method == .GET, !tokens.isEmpty, !session.matchesCSRF(tokens) {
            throw APIProblem.authenticationRequired
        }
        request.auth.login(session)
        request.auth.login(access)
        return try await next.respond(to: request)
    }
}

struct RequireCSRF: AsyncMiddleware {
    let origin: String

    func respond(to request: Request, chainingTo next: any AsyncResponder) async throws -> Response {
        if request.method == .GET || request.method == .HEAD || request.method == .OPTIONS {
            return try await next.respond(to: request)
        }
        let session = try request.auth.require(BrowserSession.self)
        let tokens = request.headers["X-CSRF-Token"]
        guard request.headers[.origin] == [origin], session.matchesCSRF(tokens) else {
            throw APIProblem(.forbidden, code: "csrf_invalid", message: "The request could not be verified.")
        }
        return try await next.respond(to: request)
    }
}

private extension BrowserSession {
    func matchesCSRF(_ tokens: [String]) -> Bool {
        tokens.count == 1 && tokens[0].utf8.count == 43 && AuthToken.matches(tokens[0], csrfToken)
    }
}

struct APIProblem: Error {
    static let authenticationRequired = APIProblem(.unauthorized, code: "authentication_required", message: "Sign in to continue.")

    let status: HTTPResponseStatus
    let code: String
    let message: String
    let details: [APIErrorBody.Detail]?
    let budget: PivotBudgetFailure?

    init(_ status: HTTPResponseStatus, code: String, message: String, details: [APIErrorBody.Detail]? = nil,
         budget: PivotBudgetFailure? = nil) {
        self.status = status
        self.code = code
        self.message = message
        self.details = details
        self.budget = budget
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
    var budget: PivotBudgetFailure? = nil
}

struct PrivateAPIResponses: AsyncMiddleware {
    func respond(to request: Request, chainingTo next: any AsyncResponder) async throws -> Response {
        let response: Response
        do {
            response = try await next.respond(to: request)
        } catch let problem as APIProblem {
            response = Response(status: problem.status)
            try response.content.encode(APIErrorBody(code: problem.code, message: problem.message, details: problem.details,
                                                     budget: problem.budget))
        }
        response.headers.replaceOrAdd(name: .cacheControl, value: "no-store")
        return response
    }
}
