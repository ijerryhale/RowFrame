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
        case invalidEndpoint, emptyTrustRoots, wrongServerIdentity, missingPostgresALPN, missingBackendIdentity, operationTimedOut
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

    private func open(on loop: any EventLoop, timeout connectTimeout: TimeAmount) async throws
        -> (connection: PostgresConnection, channel: any Channel) {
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
            return (connection, channel)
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

    func withConnection<Result: Sendable>(on loop: any EventLoop, operationTimeout: TimeAmount? = nil,
                                          _ run: (PostgresConnection) async throws -> Result) async throws -> Result {
        try await withConnection(on: loop, connectionTimeout: connectTimeout, operationTimeout: operationTimeout, run)
    }

    private func withConnection<Result: Sendable>(
        on loop: any EventLoop, connectionTimeout: TimeAmount, operationTimeout: TimeAmount?,
        _ run: (PostgresConnection) async throws -> Result
    ) async throws -> Result {
        let (connection, channel) = try await open(on: loop, timeout: connectionTimeout)
        let deadline = operationTimeout.map { NIODeadline.now() + $0 }
        let timer = deadline.map { deadline in
            loop.scheduleTask(deadline: deadline) { Self.abort(channel) }
        }
        defer { timer?.cancel() }
        do {
            let result = try await run(connection)
            try await connection.close()
            if let deadline, NIODeadline.now() >= deadline { throw ConnectionError.operationTimedOut }
            return result
        } catch {
            let timedOut = deadline.map { NIODeadline.now() >= $0 } ?? false
            Self.abort(channel)
            try? await connection.closeFuture.get()
            if timedOut { throw ConnectionError.operationTimedOut }
            throw error
        }
    }

    static let statementMilliseconds = 2_000

    func withReadOnlyTransaction<Result: Sendable>(
        on loop: any EventLoop, milliseconds: Int = Self.statementMilliseconds, _ run: (PostgresConnection) async throws -> Result
    ) async throws -> Result {
        try await withTransaction(on: loop, begin: "BEGIN READ ONLY", milliseconds: milliseconds, run)
    }

    func withWriteTransaction<Result: Sendable>(
        on loop: any EventLoop, _ run: (PostgresConnection) async throws -> Result
    ) async throws -> Result {
        try await withTransaction(on: loop, begin: "BEGIN ISOLATION LEVEL READ COMMITTED READ WRITE",
                                  milliseconds: Self.statementMilliseconds, run)
    }

    private func withTransaction<Result: Sendable>(
        on loop: any EventLoop, begin: PostgresQuery, milliseconds: Int, _ run: (PostgresConnection) async throws -> Result
    ) async throws -> Result {
        let transportBudget = TimeAmount.milliseconds(Int64(milliseconds) + 1_000)
        return try await withConnection(on: loop, operationTimeout: transportBudget) { connection in
            _ = try await connection.reportingRows(begin)
            let lockMilliseconds = max(1, milliseconds / 2)
            let statementTimeout = PostgresQuery(unsafeSQL: "SET LOCAL statement_timeout = '\(milliseconds)ms'")
            let lockTimeout = PostgresQuery(unsafeSQL: "SET LOCAL lock_timeout = '\(lockMilliseconds)ms'")
            _ = try await connection.reportingRows(statementTimeout)
            _ = try await connection.reportingRows(lockTimeout)
            let result = try await run(connection)
            _ = try await connection.reportingRows("COMMIT")
            return result
        }
    }

    static func backendIdentity(on connection: PostgresConnection) async throws -> BackendIdentity {
        let rows = try await connection.reportingRows("""
            SELECT pid, EXTRACT(epoch FROM backend_start)::text
            FROM pg_catalog.pg_stat_activity WHERE pid = pg_catalog.pg_backend_pid()
            """)
        guard let row = rows.first else { throw ConnectionError.missingBackendIdentity }
        let (pid, startedAt) = try row.decode((Int32, String).self)
        return BackendIdentity(pid: pid, startedAt: startedAt)
    }

    // The dedicated work backend is discarded on cancellation, even if it is between statements.
    // The separate TLS connection authenticates as the same reporting role and checks the backend's identity.
    func terminateRead(_ backend: BackendIdentity, on loop: any EventLoop) async throws -> Bool {
        try await withConnection(on: loop, connectionTimeout: .seconds(1), operationTimeout: .seconds(1)) { control in
            let rows = try await control.reportingRows("""
                SELECT pg_catalog.pg_terminate_backend(pid)
                FROM pg_catalog.pg_stat_activity
                WHERE pid = \(backend.pid) AND EXTRACT(epoch FROM backend_start)::text = \(backend.startedAt)
                    AND datname = pg_catalog.current_database() AND usename = current_user
                    AND pid <> pg_catalog.pg_backend_pid()
                """)
            return try rows.first?.decode(Bool.self) ?? false
        }
    }
}

extension PostgresConnection {
    func reportingRows(_ query: PostgresQuery) async throws -> [PostgresRow] {
        // Dispatch the closed check and the driver write on the same event loop.
        // PostgresNIO can strand the query future if its channel has already closed before the write.
        let result: EventLoopFuture<PostgresQueryResult> = eventLoop.flatSubmit {
            guard !self.isClosed else { return self.eventLoop.makeFailedFuture(ChannelError.ioOnClosedChannel) }
            return self.query(query, logger: LocalPostgres.driverLogger)
        }
        return try await result.get().rows
    }
}

enum PostgresReadError: Error, Equatable {
    case timeout, sourceChanged, unavailable

    init(_ error: any Error) {
        if let channelError = error as? ChannelError, case .connectTimeout = channelError {
            self = .timeout
            return
        }
        if error as? LocalPostgres.ConnectionError == .operationTimedOut {
            self = .timeout
            return
        }
        let postgresError = error as? PSQLError
        switch postgresError?.serverInfo?[.sqlState] {
        case "57014", "55P03": self = .timeout
        case "42P01", "42703", "42501", "3F000": self = .sourceChanged
        default: self = postgresError?.code == .queryCancelled ? .timeout : .unavailable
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
