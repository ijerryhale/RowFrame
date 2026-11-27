import Foundation
import MySQLKit
import NIOCore
import NIOSSL
import Vapor

struct LocalMySQL: Sendable {
    private let configuration: MySQLConfiguration

    init(username: String, database: String, passwordKey: String, defaultPasswordPath: String) throws {
        let host = Environment.get("ROWFRAME_MYSQL_HOST") ?? "127.0.0.1"
        let portText = Environment.get("ROWFRAME_MYSQL_PORT") ?? "3306"
        guard let port = UInt16(portText), port > 0 else {
            throw StartupError("ROWFRAME_MYSQL_PORT must be a valid TCP port.")
        }
        let passwordPath = Environment.get(passwordKey) ?? defaultPasswordPath
        let password = try String(contentsOfFile: passwordPath, encoding: .utf8).trimmingCharacters(in: .newlines)
        guard !password.isEmpty else { throw StartupError("The MySQL password file for \(username) is empty.") }

        let caPath = Environment.get("ROWFRAME_MYSQL_CA") ?? ".mysql/tls/ca.pem"
        let anchors = try NIOSSLCertificate.fromPEMFile(caPath)
        guard !anchors.isEmpty else { throw StartupError("The MySQL CA file contains no certificates.") }
        var tls = TLSConfiguration.makeClientConfiguration()
        tls.minimumTLSVersion = .tlsv12
        tls.certificateVerification = .fullVerification
        tls.trustRoots = .certificates(anchors)
        configuration = MySQLConfiguration(
            hostname: host,
            port: Int(port),
            username: username,
            password: password,
            database: database,
            tlsConfiguration: tls
        )
    }

    func open(on loop: any EventLoop, logger: Logger) async throws -> MySQLConnection {
        try await loop.flatSubmit {
            let completed = NIOLoopBoundBox(false, eventLoop: loop)
            let result = loop.makePromise(of: MySQLConnection.self)
            let timeout = loop.scheduleTask(in: .seconds(2)) {
                completed.value = true
                result.fail(MySQLReadFailure.timedOut)
            }
            MySQLConnectionSource(configuration: configuration).makeConnection(logger: logger, on: loop).whenComplete { outcome in
                if completed.value {
                    if case .success(let lateConnection) = outcome {
                        lateConnection.close().whenComplete { _ in }
                    }
                    return
                }
                completed.value = true
                timeout.cancel()
                result.completeWith(outcome)
            }
            return result.futureResult
        }.get()
    }
}
