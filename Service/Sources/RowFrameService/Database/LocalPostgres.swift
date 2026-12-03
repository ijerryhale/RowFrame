//
//  LocalPostgres.swift
//  RowFrame
//
//  Copyright (c) 2026 Jerry Hale.
//
//  This file is part of RowFrame and is licensed under the GNU Affero
//  General Public License, version 3 only. See LICENSE for the full text.
//
//  SPDX-License-Identifier: AGPL-3.0-only
//

import NIOCore
import NIOPosix
import NIOSSL
import NIOTLS
import PostgresNIO
import Vapor
import X509

struct LocalPostgres: Sendable {
    enum ConnectionError: Error, Equatable {
        case invalidEndpoint, emptyTrustRoots, wrongServerIdentity, missingPostgresALPN, missingBackendIdentity
    }

    struct BackendIdentity: Sendable {
        let pid: Int32
        fileprivate let startedAt: String
    }

    private let address: SocketAddress
    private let tlsContext: NIOSSLContext
    private let serverName: String?
    private let username: String
    private let database: String
    private let password: String
    private let connectTimeout: TimeAmount
    // Packet and query diagnostics can contain bound values or credentials.
    static let driverLogger = Logger(label: "RowFrame.PostgreSQL", factory: { _ in SwiftLogNoOpLogHandler() })

    init(hostname: String, address: SocketAddress, username: String, database: String, password: String,
         caPath: String, connectTimeout: TimeAmount = .seconds(2)) throws {
        try self.init(hostname: hostname, address: address, username: username, database: database, password: password,
                      trustRoots: NIOSSLCertificate.fromPEMFile(caPath), connectTimeout: connectTimeout)
    }

    init(hostname: String, address: SocketAddress, username: String, database: String, password: String,
         trustRoots: [NIOSSLCertificate], connectTimeout: TimeAmount = .seconds(2)) throws {
        guard !hostname.isEmpty, address.ipAddress != nil, let port = address.port, port > 0, connectTimeout > .nanoseconds(0) else {
            throw ConnectionError.invalidEndpoint
        }
        guard !trustRoots.isEmpty else { throw ConnectionError.emptyTrustRoots }
        var tls = TLSConfiguration.makeClientConfiguration()
        tls.minimumTLSVersion = .tlsv12
        tls.certificateVerification = .fullVerification
        tls.trustRoots = .certificates(trustRoots)
        tls.applicationProtocols = ["postgresql"]

        if let configuredIP = try? SocketAddress(ipAddress: hostname, port: port) {
            // With no SNI name, NIOSSL verifies the peer IP against the certificate's IP SAN.
            guard configuredIP == address else { throw ConnectionError.invalidEndpoint }
            serverName = nil
        } else {
            serverName = hostname
        }
        self.address = address
        self.tlsContext = try NIOSSLContext(configuration: tls)
        self.username = username
        self.database = database
        self.password = password
        self.connectTimeout = connectTimeout
    }

    private func open(on loop: any EventLoop) async throws -> PostgresConnection {
        // PostgreSQL 17 and later support direct TLS. Authenticate only after the TLS peer and ALPN are verified.
        let deadline = NIODeadline.now() + connectTimeout
        let handshake = loop.makePromise(of: Void.self)
        let channel: any Channel
        do {
            channel = try await ClientBootstrap(group: loop).connectTimeout(connectTimeout).channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    let handler = try self.makeTLSHandler()
                    try channel.pipeline.syncOperations.addHandler(handler)
                    try channel.pipeline.syncOperations.addHandler(PostgresTLSHandshake(completion: handshake))
                }
            }.connect(to: address).get()
        } catch {
            handshake.fail(error)
            throw error
        }

        let timeout = loop.scheduleTask(deadline: deadline) { Self.abort(channel) }
        defer { timeout.cancel() }
        do {
            let connection = try await withTaskCancellationHandler {
                try await handshake.futureResult.get()
                try Task.checkCancellation()
                let remaining = deadline - .now()
                guard remaining > .nanoseconds(0) else { throw ChannelError.connectTimeout(connectTimeout) }
                // This channel already has mandatory TLS. No PostgreSQL SSLRequest may be sent inside it.
                var configuration = PostgresConnection.Configuration(establishedChannel: channel, tls: .disable,
                                                                       username: username, password: password, database: database)
                configuration.options.connectTimeout = remaining
                return try await PostgresConnection.connect(on: loop, configuration: configuration, id: 0,
                                                            logger: Self.driverLogger)
            } onCancel: {
                Self.abort(channel)
            }
            if Task.isCancelled || NIODeadline.now() >= deadline {
                Self.abort(channel)
                try? await connection.closeFuture.get()
                try Task.checkCancellation()
                throw ChannelError.connectTimeout(connectTimeout)
            }
            return connection
        } catch {
            Self.abort(channel)
            try? await channel.closeFuture.get()
            try Task.checkCancellation()
            if NIODeadline.now() >= deadline { throw ChannelError.connectTimeout(connectTimeout) }
            throw error
        }
    }

    private static func abort(_ channel: any Channel) {
        // Close the transport immediately. A stalled peer cannot complete a graceful TLS shutdown.
        channel.eventLoop.execute {
            if let tls = try? channel.pipeline.syncOperations.context(handlerType: NIOSSLClientHandler.self) {
                tls.close(promise: nil)
            } else {
                channel.close(promise: nil)
            }
        }
    }

    private func makeTLSHandler() throws -> NIOSSLClientHandler {
        guard let serverName else {
            return try NIOSSLClientHandler(context: tlsContext, serverHostname: nil)
        }
        // NIOSSL also considers the connected IP SAN when a DNS name was supplied. Check only the configured identity here.
        return try NIOSSLClientHandler._makeSSLClientHandler(context: tlsContext, serverHostname: serverName) { peer, channel in
            guard let leaf = try? Certificate(derEncoded: peer.toDERBytes()),
                  let names = try? leaf.extensions.subjectAlternativeNames,
                  names.contains(where: { name in
                      guard case .dnsName(let dnsName) = name else { return false }
                      return Self.matchesDNSName(dnsName, serverName: serverName)
                  }) else {
                return channel.eventLoop.makeFailedFuture(ConnectionError.wrongServerIdentity)
            }
            return channel.eventLoop.makeSucceededVoidFuture()
        }
    }

    private static func matchesDNSName(_ dnsName: String, serverName: String) -> Bool {
        guard dnsName.utf8.allSatisfy({ $0 < 128 }), serverName.utf8.allSatisfy({ $0 < 128 }) else { return false }
        let presented = (dnsName.last == "." ? String(dnsName.dropLast()) : dnsName).lowercased()
        let requested = (serverName.last == "." ? String(serverName.dropLast()) : serverName).lowercased()
        if presented == requested { return true }
        // As in the MySQL connector, a wildcard may match only the complete leftmost label.
        guard presented.hasPrefix("*."), let separator = requested.firstIndex(of: "."),
              separator != requested.startIndex else { return false }
        return presented.dropFirst() == requested[separator...]
    }

    func withConnection<Result: Sendable>(on loop: any EventLoop,
                                          _ run: (PostgresConnection) async throws -> Result) async throws -> Result {
        let connection = try await open(on: loop)
        do {
            let result = try await run(connection)
            try await connection.close()
            return result
        } catch {
            try? await connection.close()
            throw error
        }
    }

    func withReadOnlyTransaction<Result: Sendable>(
        on loop: any EventLoop, milliseconds: Int = 2_000, _ run: (PostgresConnection) async throws -> Result
    ) async throws -> Result {
        try await withConnection(on: loop) { connection in
            _ = try await connection.query("BEGIN READ ONLY", logger: Self.driverLogger).collect()
            let timeout = PostgresQuery(unsafeSQL: "SET LOCAL statement_timeout = '\(milliseconds)ms'")
            _ = try await connection.query(timeout, logger: Self.driverLogger).collect()
            let result = try await run(connection)
            _ = try await connection.query("COMMIT", logger: Self.driverLogger).collect()
            return result
        }
    }

    static func backendIdentity(on connection: PostgresConnection) async throws -> BackendIdentity {
        let rows = try await connection.query("""
            SELECT pid, EXTRACT(epoch FROM backend_start)::text
            FROM pg_catalog.pg_stat_activity WHERE pid = pg_catalog.pg_backend_pid()
            """, logger: driverLogger).collect()
        guard let row = rows.first else { throw ConnectionError.missingBackendIdentity }
        let (pid, startedAt) = try row.decode((Int32, String).self)
        return BackendIdentity(pid: pid, startedAt: startedAt)
    }

    // Callers keep the target connection reserved for the query until cancellation has settled.
    // The separate connection authenticates as the same reporting role.
    func cancelQuery(_ backend: BackendIdentity, on loop: any EventLoop) async throws -> Bool {
        try await withConnection(on: loop) { control in
            let rows = try await control.query("""
                SELECT pg_catalog.pg_cancel_backend(pid)
                FROM pg_catalog.pg_stat_activity
                WHERE pid = \(backend.pid) AND EXTRACT(epoch FROM backend_start)::text = \(backend.startedAt)
                    AND datname = pg_catalog.current_database() AND usename = current_user AND state = 'active'
                """, logger: Self.driverLogger).collect()
            return try rows.first?.decode(Bool.self) ?? false
        }
    }
}

private final class PostgresTLSHandshake: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = ByteBuffer
    let completion: EventLoopPromise<Void>

    init(completion: EventLoopPromise<Void>) { self.completion = completion }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if let tlsEvent = event as? TLSUserEvent, case .handshakeCompleted(let protocolName) = tlsEvent {
            guard protocolName == "postgresql" else {
                completion.fail(LocalPostgres.ConnectionError.missingPostgresALPN)
                context.close(promise: nil)
                return
            }
            completion.succeed(())
            context.pipeline.syncOperations.removeHandler(context: context, promise: nil)
        } else {
            context.fireUserInboundEventTriggered(event)
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        completion.fail(error)
        context.close(promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        completion.fail(ChannelError.eof)
        context.fireChannelInactive()
    }
}
