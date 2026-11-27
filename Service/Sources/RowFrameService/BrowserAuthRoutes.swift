import Vapor

struct BrowserAuthRoutes: Sendable {
    let oidc: DevelopmentOIDC?
    private let sessions = BrowserSessions()
    private let pivots = PivotRoutes()

    init(oidc: DevelopmentOIDC?) {
        self.oidc = oidc
    }

    func register(on app: Application, v1: any RoutesBuilder) {
        let auth = app.grouped("auth")
        auth.get("sign-in", use: signIn)
        auth.get("callback", use: callback)

        let api = v1.grouped(PrivateAPIResponses())
        api.get("session") { request in
            let session = await sessions.session(id: request.cookies[AuthCookie.session]?.string)
            return SessionStatus(session: session)
        }
        let signedIn = api.grouped(RequireBrowserSession(sessions: sessions))
        FixtureWorkspace.register(on: signedIn)
        pivots.register(on: signedIn)
        ReportRoutes(pivots: pivots).register(on: signedIn)
        signedIn.grouped(RequireCSRF()).post("session", "sign-out") { request -> Response in
            let session = try request.auth.require(BrowserSession.self)
            await sessions.signOut(id: session.id)
            await pivots.jobs.cancelAll(owner: session.id)
            let response = Response(status: .noContent)
            response.cookies[AuthCookie.session] = AuthCookie.value("", maxAge: 0)
            return response
        }
    }

    private func signIn(_ request: Request) async -> Response {
        guard let oidc else { return redirect(request, to: "/?signIn=unavailable") }
        let (id, attempt) = await sessions.beginLogin(replacing: request.cookies[AuthCookie.login]?.string)
        do {
            let url = try await oidc.authorizationURL(using: request.client, attempt: attempt)
            let response = redirect(request, to: url)
            response.cookies[AuthCookie.login] = AuthCookie.value(id, maxAge: BrowserSessions.loginLifetime)
            return response
        } catch {
            _ = await sessions.consumeLogin(id: id, state: attempt.state)
            request.logger.warning("Development OIDC discovery failed.", metadata: ["reason": .string(String(describing: error))])
            return redirect(request, to: "/?signIn=unavailable")
        }
    }

    private func callback(_ request: Request) async -> Response {
        guard let oidc, let loginID = request.cookies[AuthCookie.login]?.string,
              let state = request.query[String.self, at: "state"], state.utf8.count == 43,
              let attempt = await sessions.consumeLogin(id: loginID, state: state) else {
            return redirect(request, to: "/?signIn=failed")
        }
        if let issuer = request.query[String.self, at: "iss"], issuer != DevelopmentOIDC.issuer {
            return complete(request, to: "/?signIn=failed")
        }
        if let error = request.query[String.self, at: "error"] {
            return complete(request, to: error == "access_denied" ? "/?signIn=cancelled" : "/?signIn=failed")
        }
        guard let code = request.query[String.self, at: "code"], !code.isEmpty else {
            return complete(request, to: "/?signIn=failed")
        }
        do {
            let account = try await oidc.authenticate(using: request.client, code: code, attempt: attempt)
            let previous = request.cookies[AuthCookie.session]?.string
            let session = await sessions.startSession(account: account, replacing: previous)
            if let previous { await pivots.jobs.cancelAll(owner: previous) }
            let response = complete(request, to: "/")
            response.cookies[AuthCookie.session] = AuthCookie.value(session.id, maxAge: BrowserSessions.sessionLifetime)
            return response
        } catch {
            request.logger.warning("Development OIDC callback failed.", metadata: ["errorType": .string(String(reflecting: type(of: error)))])
            return complete(request, to: "/?signIn=failed")
        }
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

private struct SessionStatus: Content {
    struct User: Content {
        let id: String
        let displayName: String
    }

    let status: String
    let user: User?
    let workspace: WorkspaceSummary?
    let csrfToken: String?

    init(session: BrowserSession?) {
        status = session == nil ? "signedOut" : "signedIn"
        user = session.map { User(id: $0.account.rawValue, displayName: $0.account.displayName) }
        workspace = session?.account.workspace
        csrfToken = session?.csrfToken
    }
}
