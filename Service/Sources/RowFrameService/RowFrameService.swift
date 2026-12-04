//
//  RowFrameService.swift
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
import RowFrameCore
import Vapor

@main
enum RowFrameService {
    static func main() async throws {
        var environment = try Environment.detect()
        let logLevel = try Logger.Level.detect(from: &environment)
        let verificationCommand = "verify-mysql"
        let profileCommand = "configure-mysql-profile"
        let isMySQLCommand = [verificationCommand, profileCommand].contains(environment.commandInput.arguments.first ?? "")
        if isMySQLCommand {
            LoggingSystem.bootstrap { label in
                var logger = StreamLogHandler.standardError(label: label)
                logger.logLevel = logLevel
                return logger
            }
        } else {
            LoggingSystem.bootstrap(console: Terminal(), level: logLevel)
        }
        let app = try await Application.make(environment)
        app.asyncCommands.use(VerifyMySQLCommand(), as: verificationCommand)
        app.asyncCommands.use(ConfigureMySQLProfileCommand(), as: profileCommand)

        do {
            if !isMySQLCommand {
                try configure(app)
            }
            try await app.execute()
        } catch {
            if !isMySQLCommand { app.logger.report(error: error) }
            try? await app.asyncShutdown()
            if isMySQLCommand || error is StartupError { exit(EXIT_FAILURE) }
            throw error
        }
        try await app.asyncShutdown()
    }

    private static func configure(_ app: Application) throws {
        let webRoot = URL(
            fileURLWithPath: Environment.get("ROWFRAME_WEB_ROOT") ?? "Web/dist",
            isDirectory: true
        ).standardizedFileURL
        guard FileManager.default.isReadableFile(atPath: webRoot.appendingPathComponent("index.html").path) else {
            throw StartupError("Missing client build at \(webRoot.path). Run `npm --prefix Web run build` first.")
        }

        let certificatePath = Environment.get("ROWFRAME_TLS_CERT") ?? ".tls/localhost.pem"
        let keyPath = Environment.get("ROWFRAME_TLS_KEY") ?? ".tls/localhost-key.pem"
        do {
            let certificates = try NIOSSLCertificate.fromPEMFile(certificatePath)
            let privateKey = try NIOSSLPrivateKey(file: keyPath, format: .pem)
            app.http.server.configuration.tlsConfiguration = .makeServerConfiguration(
                certificateChain: certificates.map { .certificate($0) },
                privateKey: .privateKey(privateKey)
            )
        } catch {
            throw StartupError("Could not load TLS certificate at \(certificatePath) and key at \(keyPath). See README.md for local HTTPS setup. \(error)")
        }

        app.http.server.configuration.hostname = "127.0.0.1"
        app.http.server.configuration.port = 8443
        // Vapor's HTTP trace logs raw headers and body buffers. Keep it off even
        // when the dedicated application loggers are running at trace level.
        app.logger.logLevel = max(app.logger.logLevel, .info)
        var middleware = Middlewares()
        middleware.use(RequestCorrelation())
        middleware.use(ErrorMiddleware { _, error in
            let abort = error as? any AbortError
            let response = Response(status: abort?.status ?? .internalServerError, headers: abort?.headers ?? [:])
            response.headers.replaceOrAdd(name: .cacheControl, value: "no-store")
            try? response.content.encode(APIErrorBody(code: "request_failed", message: "RowFrame could not complete the request."))
            return response
        })
        middleware.use(FileMiddleware(publicDirectory: webRoot.path, defaultFile: "index.html"))
        app.middleware = middleware

        let v1 = app.grouped("api", "v1")
        let authentication = try BrowserAuthentication.configure(app, certificatePath: certificatePath)
        let sessionLifetime = try BrowserSessions.configuredLifetime()
        let rowPolicy = WorkspaceRowPolicy(file: Environment.get("ROWFRAME_FIXTURE_ROW_POLICY_FILE"),
                                           memberships: authentication.memberships)
        let reportStore = try ReportStoreConfiguration.open()
        BrowserAuthRoutes(authentication: authentication, sessionLifetime: sessionLifetime, rowPolicy: rowPolicy,
                          reportStore: reportStore).register(on: app, v1: v1)
        v1.get("health") { _ in
            HealthResponse(status: "ok", service: RowFrameCore.productName)
        }
        guard let spec = Bundle.module.url(forResource: "openapi", withExtension: "yaml") else {
            throw StartupError("Missing the bundled v1 OpenAPI schema.")
        }
        v1.get("openapi.yaml") { request async throws -> Response in
            let response = try await request.fileio.asyncStreamFile(at: spec.path)
            response.headers.replaceOrAdd(name: .contentType, value: "application/yaml")
            return response
        }
    }
}

private struct HealthResponse: Content {
    let status: String
    let service: String
}

struct StartupError: Error, CustomStringConvertible {
    let description: String

    init(_ description: String) {
        self.description = description
    }
}
