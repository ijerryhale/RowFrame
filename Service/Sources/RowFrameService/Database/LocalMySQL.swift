//
//  LocalMySQL.swift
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
            throw DatasetReadFailure.timedOut
        }
    }

    func withMetadataConnection<T>(on eventLoop: any EventLoop, _ run: (MySQLConnection) async throws -> T) async throws -> T {
        let connection: MySQLConnection
        do {
            connection = try await open(on: eventLoop)
        } catch DatasetReadFailure.timedOut {
            throw MySQLProfileError.connectionTimedOut
        } catch MySQLError.secureConnectionRequired {
            throw MySQLProfileError.tlsVerificationFailed
        } catch let error where error is NIOSSLError || error is NIOSSLExtraError {
            throw MySQLProfileError.tlsVerificationFailed
        } catch {
            throw MySQLProfileError.connectionFailed
        }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(2))
        let timeout = eventLoop.scheduleTask(in: .seconds(2)) { connection.close().whenComplete { _ in } }
        defer { timeout.cancel() }
        do {
            _ = try await connection.simpleQuery("SET SESSION max_execution_time = 2000, SESSION lock_wait_timeout = 2").get()
            let reading = try await run(connection)
            guard clock.now < deadline else { throw MySQLProfileError.connectionTimedOut }
            _ = try? await connection.close().get()
            return reading
        } catch {
            _ = try? await connection.close().get()
            if clock.now >= deadline { throw MySQLProfileError.connectionTimedOut }
            if case MySQLError.server(let packet) = error,
               packet.errorCode == .QUERY_TIMEOUT || packet.errorCode == .LOCK_WAIT_TIMEOUT {
                throw MySQLProfileError.connectionTimedOut
            }
            if let error = error as? MySQLProfileError { throw error }
            if let problem = error as? APIProblem { throw problem }
            throw MySQLProfileError.sourceUnavailable
        }
    }

    func tlsStatus(using connection: MySQLConnection) async throws -> MySQLConnectionReading {
        let status = try await connection.simpleQuery("""
            SHOW SESSION STATUS WHERE Variable_name IN ('Ssl_version', 'Ssl_cipher')
            """).get()
        guard let version = statusValue("Ssl_version", in: status),
              let cipher = statusValue("Ssl_cipher", in: status) else {
            throw MySQLProfileError.tlsVerificationFailed
        }
        return MySQLConnectionReading(tlsVersion: version, tlsCipher: cipher)
    }

    private func statusValue(_ name: String, in rows: [MySQLRow]) -> String? {
        let value = rows.first { $0.column("Variable_name")?.string == name }?.column("Value")?.string
        return value == "" ? nil : value
    }
}
