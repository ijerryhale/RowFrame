import Foundation
import NIOSSL
import RowFrameCore
import Vapor

@main
enum RowFrameService {
    static func main() async throws {
        var environment = try Environment.detect()
        try LoggingSystem.bootstrap(from: &environment)
        let app = try await Application.make(environment)
        let verificationCommand = "verify-mysql"
        let verifiesMySQL = environment.commandInput.arguments.first == verificationCommand
        app.asyncCommands.use(VerifyMySQLCommand(), as: verificationCommand)

        do {
            if !verifiesMySQL {
                try configure(app)
            }
            try await app.execute()
        } catch {
            app.logger.report(error: error)
            try? await app.asyncShutdown()
            if verifiesMySQL { exit(EXIT_FAILURE) }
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
        app.middleware.use(FileMiddleware(publicDirectory: webRoot.path, defaultFile: "index.html"))

        let v1 = app.grouped("api", "v1")
        let providers = try DevelopmentOIDC.configure(app, certificatePath: certificatePath)
        let sessionLifetime = try BrowserSessions.configuredLifetime(for: app.environment)
        let rowPolicy = FixtureRowPolicy(file: app.environment == .development ? Environment.get("ROWFRAME_FIXTURE_ROW_POLICY_FILE") : nil)
        BrowserAuthRoutes(providers: providers, sessionLifetime: sessionLifetime, rowPolicy: rowPolicy).register(on: app, v1: v1)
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
