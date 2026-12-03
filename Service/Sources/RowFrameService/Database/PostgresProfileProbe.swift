//
//  PostgresProfileProbe.swift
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
import NIOSSL
import PostgresNIO

extension LocalPostgres {
    func probeSchema(_ schema: String, on loop: any EventLoop) async throws -> ConnectionReading {
        do {
            return try await withConnection(on: loop) { connection in
                let deadline = ContinuousClock.now + .seconds(2)
                let timeout = loop.scheduleTask(in: .seconds(2)) { connection.close().whenComplete { _ in } }
                defer { timeout.cancel() }
                do {
                    let rows = try await connection.query("""
                        SELECT s.version, s.cipher, pg_catalog.has_schema_privilege(n.oid, 'USAGE')
                        FROM pg_catalog.pg_stat_ssl AS s CROSS JOIN pg_catalog.pg_namespace AS n
                        WHERE s.pid = pg_catalog.pg_backend_pid() AND s.ssl AND n.nspname = \(schema)
                        """, logger: Self.driverLogger).collect()
                    guard ContinuousClock.now < deadline else { throw MySQLProfileError.connectionTimedOut }
                    guard let row = rows.first else { throw MySQLProfileError.sourceUnavailable }
                    let (version, cipher, hasUsage) = try row.decode((String, String, Bool).self)
                    guard hasUsage else { throw MySQLProfileError.sourceUnavailable }
                    return ConnectionReading(tlsVersion: version, tlsCipher: cipher)
                } catch {
                    if ContinuousClock.now >= deadline { throw MySQLProfileError.connectionTimedOut }
                    throw error
                }
            }
        } catch let error as MySQLProfileError {
            throw error
        } catch let error as ConnectionError where error == .wrongServerIdentity || error == .missingPostgresALPN {
            throw MySQLProfileError.tlsVerificationFailed
        } catch is NIOSSLError {
            throw MySQLProfileError.tlsVerificationFailed
        } catch is NIOSSLExtraError {
            throw MySQLProfileError.tlsVerificationFailed
        } catch let error as ChannelError {
            if case .connectTimeout = error { throw MySQLProfileError.connectionTimedOut }
            throw MySQLProfileError.connectionFailed
        } catch {
            throw MySQLProfileError.connectionFailed
        }
    }
}
