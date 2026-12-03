//
//  BrowserAuthRoutes.swift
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

struct BrowserAuthRoutes: Sendable {
    private enum SignInFailure: String {
        case workspaceRequired, unavailable, cancelled, denied, failed

        func returnLocation(workspace: WorkspaceID?) -> String {
            let location = "/?signIn=\(rawValue)"
            return workspace.map { location + "&workspace=\($0.rawValue)" } ?? location
        }
    }

    private let authentication: BrowserAuthentication
    private let sessions: BrowserSessions
    private let pivots: PivotRoutes
    private let connectionSetup: WorkspaceConnectionSetup
    private let reportStore: (any ReportStore)?
    private let sessionLifetime: Int

    init(authentication: BrowserAuthentication, sessionLifetime: Int, rowPolicy: WorkspaceRowPolicy,
         reportStore: (any ReportStore)?) {
        let profiles = WorkspaceConnectionProfiles()
        let pivots = PivotRoutes(datasets: .init(rowPolicy: rowPolicy, profiles: profiles))
        self.authentication = authentication
        self.pivots = pivots
        connectionSetup = WorkspaceConnectionSetup(profiles: profiles)
        self.reportStore = reportStore
        self.sessionLifetime = sessionLifetime
        sessions = BrowserSessions(jobs: pivots.jobs, lifetime: sessionLifetime, authentication: authentication)
    }

    func register(on app: Application, v1: any RoutesBuilder) {
        let auth = app.grouped("auth")
        auth.get("sign-in", use: signIn)
        auth.get("callback", use: callback)

        let api = v1.grouped(PrivateAPIResponses())
        api.get("workspaces") { _ in WorkspaceList(workspaces: authentication.workspaces) }
        api.get("session") { request in
            let current = await sessions.session(id: request.cookies[AuthCookie.session]?.string)
            return SessionStatus(session: current?.session, access: current?.access)
        }
        let signedIn = api.grouped(RequireBrowserSession(sessions: sessions), RequireCSRF(origin: authentication.origin))
        DatasetRoutes(datasets: pivots.datasets).register(on: signedIn)
        pivots.register(on: signedIn)
        ReportRoutes(pivots: pivots, store: reportStore).register(on: signedIn)
        connectionSetup.register(on: signedIn)
        signedIn.post("session", "sign-out") { request -> Response in
            let session = try request.auth.require(BrowserSession.self)
            await sessions.endSession(id: session.id)
            let response = Response(status: .noContent)
            response.cookies[AuthCookie.session] = AuthCookie.value("", maxAge: 0)
            return response
        }
    }

    private func signIn(_ request: Request) async -> Response {
        guard let id = request.query[String.self, at: "workspace"], let workspace = WorkspaceID(rawValue: id),
              authentication.workspaces.contains(where: { $0.id == id }) else {
            return redirect(request, to: SignInFailure.workspaceRequired.returnLocation(workspace: nil))
        }
        guard let oidc = authentication.providers[workspace] else {
            return redirect(request, to: SignInFailure.unavailable.returnLocation(workspace: workspace))
        }
        let (loginID, attempt) = await sessions.beginLogin(
            workspace: workspace, issuer: oidc.provider.issuer, replacing: request.cookies[AuthCookie.login]?.string
        )
        do {
            let url = try await oidc.authorizationURL(using: request.client, attempt: attempt)
            let response = redirect(request, to: url)
            response.cookies[AuthCookie.login] = AuthCookie.value(loginID, maxAge: BrowserSessions.loginLifetime)
            return response
        } catch {
            _ = await sessions.consumeLogin(id: loginID, state: attempt.state)
            request.logger.warning("OIDC discovery failed.", metadata: ["workspace": .string(workspace.rawValue)])
            return complete(request, to: SignInFailure.unavailable.returnLocation(workspace: workspace))
        }
    }

    private func callback(_ request: Request) async -> Response {
        guard let loginID = request.cookies[AuthCookie.login]?.string,
              let state = request.query[String.self, at: "state"], state.utf8.count == 43,
              let attempt = await sessions.consumeLogin(id: loginID, state: state) else {
            return redirect(request, to: SignInFailure.failed.returnLocation(workspace: nil))
        }
        let workspace = attempt.workspace
        let failure = SignInFailure.failed.returnLocation(workspace: workspace)
        guard let oidc = authentication.providers[workspace], oidc.provider.issuer == attempt.issuer,
              oidc.acceptsCallbackIssuer(request.query[String.self, at: "iss"]) else {
            return complete(request, to: failure)
        }
        if let error = request.query[String.self, at: "error"] {
            let result: SignInFailure = error == "access_denied" ? .cancelled : .failed
            return complete(request, to: result.returnLocation(workspace: workspace))
        }
        guard let code = request.query[String.self, at: "code"], !code.isEmpty else {
            return complete(request, to: failure)
        }
        let identity: OIDCIdentity
        do {
            identity = try await oidc.authenticate(using: request.client, code: code, attempt: attempt)
        } catch {
            request.logger.warning("OIDC callback failed.", metadata: ["errorType": .string(String(reflecting: type(of: error)))])
            return complete(request, to: failure)
        }
        guard authentication.access(for: identity, in: workspace) != nil else {
            return complete(request, to: SignInFailure.denied.returnLocation(workspace: workspace))
        }
        let previous = request.cookies[AuthCookie.session]?.string
        let session = await sessions.startSession(identity: identity, workspace: workspace, replacing: previous)
        let response = complete(request, to: "/")
        response.cookies[AuthCookie.session] = AuthCookie.value(session.id, maxAge: sessionLifetime)
        return response
    }

    private func complete(_ request: Request, to location: String) -> Response {
        let response = redirect(request, to: location)
        response.cookies[AuthCookie.login] = AuthCookie.value("", maxAge: 0)
        return response
    }

    private func redirect(_ request: Request, to location: String) -> Response {
        let response = request.redirect(to: location)
        response.headers.replaceOrAdd(name: .cacheControl, value: "no-store")
        response.headers.replaceOrAdd(name: "Referrer-Policy", value: "no-referrer")
        return response
    }
}

private struct WorkspaceList: Content {
    let workspaces: [WorkspaceSummary]
}

private struct SessionStatus: Content {
    struct User: Content {
        let id: String
        let displayName: String
        let issuer: String
    }

    let status: String
    let user: User?
    let workspace: WorkspaceSummary?
    let csrfToken: String?
    let canManageConnection: Bool?

    init(session: BrowserSession?, access: WorkspaceAccess?) {
        status = session == nil ? "signedOut" : "signedIn"
        user = access.map { User(id: $0.identity.subject, displayName: $0.displayName, issuer: $0.identity.issuer) }
        workspace = access?.summary
        csrfToken = session?.csrfToken
        canManageConnection = access?.canManageConnection
    }
}
