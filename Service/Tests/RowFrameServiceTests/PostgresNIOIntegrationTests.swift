//
//  PostgresNIOIntegrationTests.swift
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
import NIOCore
import NIOPosix
import NIOSSL
import NIOTLS
import PostgresNIO
import XCTest
@testable import RowFrameService

final class PostgresNIOIntegrationTests: XCTestCase {
    private let loop = MultiThreadedEventLoopGroup.singleton.next()
    private let logger = LocalPostgres.driverLogger

    func testTypedBindsAndExactResultsOverTLS() async throws {
        let fixture = try Fixture()
        try await fixture.connection().withConnection(on: loop) { connection in
            let secure = try await scalar("""
                SELECT ssl FROM pg_catalog.pg_stat_ssl WHERE pid = pg_catalog.pg_backend_pid()
                """, as: Bool.self, on: connection)
            XCTAssertTrue(secure)

            let rows = try await connection.query("""
                SELECT order_number, line_amount, line_amount::text
                FROM rowframe_fixture.approved_order_details
                WHERE customer_number = \(Int64(124)) AND product_code = \("CAMP_TENT_2")
                """, logger: logger).collect()
            XCTAssertEqual(rows.count, 1)
            let (order, amount, exactAmount) = try XCTUnwrap(rows.first).decode((Int64, Decimal, String).self)
            XCTAssertEqual(order, 10001)
            XCTAssertEqual(amount, Decimal(string: "299.90"))
            XCTAssertEqual(exactAmount, "299.90")

            let decimal = try XCTUnwrap(Decimal(string: "123456789012345678901234.56"))
            let roundTrip = try await connection.query("""
                SELECT \(Int64.min), \(Int64.max), \(decimal)::text,
                    '1234567890123456789012345678901234567890.1200'::numeric::text
                """, logger: logger).collect()
            let (smallest, largest, boundDecimal, wideDecimal) = try XCTUnwrap(roundTrip.first)
                .decode((Int64, Int64, String, String).self)
            XCTAssertEqual(smallest, .min)
            XCTAssertEqual(largest, .max)
            XCTAssertEqual(boundDecimal, "123456789012345678901234.56")
            XCTAssertEqual(wideDecimal, "1234567890123456789012345678901234567890.1200")
        }
    }

    func testRejectsBadTrustAndWrongConfiguredNameAtTheSameAddress() async throws {
        let fixture = try Fixture()
        let untrusted = try await connectionFailure(fixture.connection(caSubdirectory: "other-tls"))
        XCTAssertTrue(untrusted is NIOSSLError, "Expected the TLS handshake to reject the trust root.")
        let wrongName = try await connectionFailure(fixture.connection(hostname: "wrong-name.invalid"))
        XCTAssertEqual(wrongName as? LocalPostgres.ConnectionError, .wrongServerIdentity)
        // The same certificate also has a matching IP SAN. The DNS mismatch above must still fail.
        try await fixture.connection(hostname: "127.0.0.1").withConnection(on: loop) { connection in
            let value = try await scalar("SELECT 1", as: Int32.self, on: connection)
            XCTAssertEqual(value, 1)
        }
    }

    func testRequiresTLSAndClosesStalledStartupSockets() async throws {
        let fixture = try Fixture()
        let certificates = try NIOSSLCertificate.fromPEMFile(fixture.path("tls/server-cert.pem"))
        let key = try NIOSSLPrivateKey(file: fixture.path("tls/server-key.pem"), format: .pem)
        var serverTLS = TLSConfiguration.makeServerConfiguration(
            certificateChain: certificates.map { .certificate($0) }, privateKey: .privateKey(key)
        )
        let noALPN = try NIOSSLContext(configuration: serverTLS)
        serverTLS.applicationProtocols = ["postgresql"]
        let postgresTLS = try NIOSSLContext(configuration: serverTLS)
        for phase in StartupPeer.Phase.allCases {
            let closed = loop.makePromise(of: Bool.self)
            let timeout = loop.scheduleTask(in: .seconds(4)) { closed.succeed(false) }
            defer { timeout.cancel() }
            let server = try await ServerBootstrap(group: loop).childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    switch phase {
                    case .missingALPN:
                        try channel.pipeline.syncOperations.addHandler(NIOSSLServerHandler(context: noALPN))
                    case .authentication:
                        try channel.pipeline.syncOperations.addHandler(NIOSSLServerHandler(context: postgresTLS))
                    case .plaintext, .tlsHandshake: break
                    }
                    try channel.pipeline.syncOperations.addHandler(StartupPeer(phase: phase, closed: closed))
                }
            }.bind(host: "127.0.0.1", port: 0).get()

            do {
                let address = try XCTUnwrap(server.localAddress)
                let duration = TimeAmount.milliseconds(650)
                let clock = ContinuousClock()
                let start = clock.now
                let error = try await connectionFailure(fixture.connection(address: address, timeout: duration))
                let elapsed = start.duration(to: clock.now)
                switch phase {
                case .plaintext:
                    XCTAssertTrue(error is NIOSSLError)
                case .missingALPN:
                    XCTAssertEqual(error as? LocalPostgres.ConnectionError, .missingPostgresALPN)
                case .tlsHandshake, .authentication:
                    XCTAssertEqual(error as? ChannelError, .connectTimeout(duration), "\(phase)")
                    XCTAssertGreaterThanOrEqual(elapsed, .milliseconds(400), "\(phase)")
                    XCTAssertLessThan(elapsed, .seconds(3), "\(phase)")
                }
                let sawPhaseAndClosed = try await closed.futureResult.get()
                XCTAssertTrue(sawPhaseAndClosed, "Expected the client to reach \(phase) and close its socket.")
                try await server.close()
            } catch {
                try? await server.close()
                throw error
            }
        }
    }

    func testExpiredConnectionBudgetFailsBeforeStartupCompletes() async throws {
        let budget = TimeAmount.nanoseconds(1)
        let error = try await connectionFailure(Fixture().connection(timeout: budget))
        XCTAssertEqual(error as? ChannelError, .connectTimeout(budget))
    }

    func testCancelsAnActiveServerQueryAndConnectionRecovers() async throws {
        let database = try Fixture().connection()
        let logger = LocalPostgres.driverLogger
        try await database.withConnection(on: loop) { query in
            let backend = try await LocalPostgres.backendIdentity(on: query)
            _ = try await query.query("SET statement_timeout = '8s'", logger: logger).collect()
            async let sleeping: [PostgresRow] = query.query("SELECT pg_catalog.pg_sleep(20)", logger: logger).collect()

            try await database.withConnection(on: loop) { observer in
                let deadline = ContinuousClock.now + .seconds(3)
                while true {
                    let active = try await scalar("""
                        SELECT EXISTS (SELECT 1 FROM pg_catalog.pg_stat_activity
                            WHERE pid = \(backend.pid) AND state = 'active' AND wait_event = 'PgSleep')
                        """, as: Bool.self, on: observer)
                    if active { break }
                    guard ContinuousClock.now < deadline else { throw FixtureFailure.sleepDidNotStart }
                    try await Task.sleep(for: .milliseconds(20))
                }
            }

            let start = ContinuousClock.now
            let signalled = try await database.cancelQuery(backend, on: loop)
            XCTAssertTrue(signalled)
            do {
                _ = try await sleeping
                XCTFail("The sleeping query returned instead of being canceled.")
            } catch let error as PSQLError {
                XCTAssertEqual(error.serverInfo?[.sqlState], "57014")
            }
            XCTAssertLessThan(start.duration(to: .now), .seconds(3))
            let idle = try await database.withConnection(on: loop) { observer in
                try await scalar("SELECT state = 'idle' FROM pg_catalog.pg_stat_activity WHERE pid = \(backend.pid)",
                                 as: Bool.self, on: observer)
            }
            XCTAssertTrue(idle)
            let signalledIdleSession = try await database.cancelQuery(backend, on: loop)
            XCTAssertFalse(signalledIdleSession)
            let recovered = try await scalar("SELECT 1", as: Int32.self, on: query)
            XCTAssertEqual(recovered, 1)
        }
    }

    private func connectionFailure(_ database: LocalPostgres) async throws -> any Error {
        do {
            try await database.withConnection(on: loop) { _ in }
        } catch {
            return error
        }
        throw FixtureFailure.unexpectedConnection
    }

    private func scalar<T: PostgresDecodable>(_ query: PostgresQuery, as type: T.Type,
                                              on connection: PostgresConnection) async throws -> T {
        let rows = try await connection.query(query, logger: logger).collect()
        return try XCTUnwrap(rows.first).decode(type)
    }

    private enum FixtureFailure: Error { case unexpectedConnection, sleepDidNotStart }

    private struct Fixture {
        let directory: String
        let port: Int
        let password: String

        init() throws {
            let environment = ProcessInfo.processInfo.environment
            guard let directory = environment["ROWFRAME_TEST_POSTGRES_FIXTURE"] else {
                throw XCTSkip("Run Database/check-postgres-fixture.sh --driver.")
            }
            self.directory = directory
            port = try XCTUnwrap(environment["ROWFRAME_TEST_POSTGRES_PORT"].flatMap(Int.init))
            password = try String(contentsOfFile: "\(directory)/reporting-password", encoding: .utf8)
                .trimmingCharacters(in: .newlines)
        }

        func path(_ relative: String) -> String { "\(directory)/\(relative)" }

        func connection(hostname: String = "localhost", address: SocketAddress? = nil, caSubdirectory: String = "tls",
                        timeout: TimeAmount = .seconds(2)) throws -> LocalPostgres {
            try LocalPostgres(hostname: hostname, address: address ?? SocketAddress(ipAddress: "127.0.0.1", port: port),
                              username: "rowframe_query", database: "rowframe_fixture", password: password,
                              caPath: path("\(caSubdirectory)/ca.pem"), connectTimeout: timeout)
        }
    }
}

// A local peer confirms the driver reaches each startup stage and closes its connection on failure.
private final class StartupPeer: ChannelInboundHandler {
    enum Phase: CaseIterable { case plaintext, missingALPN, tlsHandshake, authentication }
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    let phase: Phase
    let closed: EventLoopPromise<Bool>
    private var reachedPhase = false
    private var input = ByteBuffer()

    init(phase: Phase, closed: EventLoopPromise<Bool>) {
        self.phase = phase
        self.closed = closed
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var bytes = unwrapInboundIn(data)
        input.writeBuffer(&bytes)
        switch phase {
        case .plaintext:
            guard !reachedPhase, input.getInteger(at: 0, as: UInt8.self) == 22 else { return }
            reachedPhase = true
            let response = context.channel.allocator.buffer(string: "HTTP/1.1 400 Bad Request\r\n\r\n")
            context.writeAndFlush(wrapOutboundOut(response), promise: nil)
        case .missingALPN:
            reachedPhase = false // A server without PostgreSQL ALPN must receive no startup bytes.
        case .tlsHandshake:
            reachedPhase = input.getInteger(at: 0, as: UInt8.self) == 22
        case .authentication:
            reachedPhase = input.getInteger(at: 4, as: UInt32.self) == 196608
        }
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if phase == .missingALPN, let tlsEvent = event as? TLSUserEvent, case .handshakeCompleted = tlsEvent {
            reachedPhase = true
        }
        context.fireUserInboundEventTriggered(event)
    }

    func channelInactive(context: ChannelHandlerContext) {
        closed.succeed(reachedPhase)
        context.fireChannelInactive()
    }
}
