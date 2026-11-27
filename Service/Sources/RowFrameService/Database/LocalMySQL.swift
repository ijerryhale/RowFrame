import Foundation
import MySQLKit
import NIOCore
import NIOSSL
import Vapor

struct LocalMySQL: Sendable {
    private let configuration: MySQLConfiguration
    // The driver's packet traces can include credentials or query data. Log only sanitized outcomes at the caller.
    private static let driverLogger = Logger(label: "RowFrame.MySQL", factory: { _ in SwiftLogNoOpLogHandler() })

    init(username: String, database: String, passwordKey: String, defaultPasswordPath: String) throws {
        let host = Environment.get("ROWFRAME_MYSQL_HOST") ?? "127.0.0.1"
        let portText = Environment.get("ROWFRAME_MYSQL_PORT") ?? "3306"
        guard let port = UInt16(portText), port > 0 else {
            throw StartupError("ROWFRAME_MYSQL_PORT must be a valid TCP port.")
        }
        let passwordPath = Environment.get(passwordKey) ?? defaultPasswordPath
        let caPath = Environment.get("ROWFRAME_MYSQL_CA") ?? ".mysql/tls/ca.pem"
        try self.init(host: host, port: Int(port), username: username, database: database,
                      password: Self.password(from: passwordPath), tls: Self.verifiedTLS(caPath: caPath))
    }

    init(host: String, port: Int, username: String, database: String, password: String, tls: TLSConfiguration,
         address: SocketAddress? = nil) {
        var configuration = MySQLConfiguration(
            hostname: host,
            port: port,
            username: username,
            password: password,
            database: database,
            tlsConfiguration: tls
        )
        if let address { configuration.address = { address } }
        self.configuration = configuration
    }

    static func password(from path: String) throws -> String {
        let password = try String(contentsOfFile: path, encoding: .utf8).trimmingCharacters(in: .newlines)
        guard !password.isEmpty else { throw MySQLProfileError.credentialsUnavailable }
        return password
    }

    static func verifiedTLS(caPath: String) throws -> TLSConfiguration {
        let anchors = try NIOSSLCertificate.fromPEMFile(caPath)
        guard !anchors.isEmpty else { throw MySQLProfileError.trustUnavailable }
        var tls = TLSConfiguration.makeClientConfiguration()
        tls.minimumTLSVersion = .tlsv12
        tls.certificateVerification = .fullVerification
        tls.trustRoots = .certificates(anchors)
        return tls
    }

    func open(on loop: any EventLoop) async throws -> MySQLConnection {
        do {
            return try await MySQLConnectionSource(configuration: configuration)
                .makeConnection(logger: Self.driverLogger, on: loop).get()
        } catch ChannelError.connectTimeout {
            throw MySQLReadFailure.timedOut
        }
    }
}
