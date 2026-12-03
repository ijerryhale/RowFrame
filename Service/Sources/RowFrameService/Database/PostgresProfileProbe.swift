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
    func probeCatalog(_ profile: PostgresConnectionProfile, on loop: any EventLoop) async throws -> ConnectionReading {
        do {
            return try await withConnection(on: loop) { connection in
                let deadline = ContinuousClock.now + .seconds(2)
                let timeout = loop.scheduleTask(in: .seconds(2)) { connection.close().whenComplete { _ in } }
                defer { timeout.cancel() }
                do {
                    let rows = try await connection.query("""
                        WITH requested_views AS (
                            SELECT * FROM ROWS FROM (pg_catalog.unnest(\(profile.allowedViews.map(\.schema))::text[]),
                                                     pg_catalog.unnest(\(profile.allowedViews.map(\.view))::text[])) AS v(schema_name, view_name)
                        ), readable_sources AS (
                            SELECT n.nspname::text AS schema_name, c.relname::text AS source_name, c.relkind
                            FROM pg_catalog.pg_class AS c
                            JOIN pg_catalog.pg_namespace AS n ON n.oid = c.relnamespace
                            WHERE c.relkind IN ('r', 'p', 'v') AND n.nspname <> 'information_schema'
                              AND pg_catalog.left(n.nspname::text, 3) <> 'pg_'
                              AND pg_catalog.has_schema_privilege(n.oid, 'USAGE')
                              AND pg_catalog.has_any_column_privilege(c.oid, 'SELECT')
                              AND (n.nspname::text = ANY(\(profile.allowedSchemas)::text[]) OR (
                                  c.relkind = 'v' AND EXISTS (SELECT 1 FROM requested_views AS v
                                      WHERE v.schema_name = n.nspname::text AND v.view_name = c.relname::text)))
                        )
                        SELECT s.version, s.cipher, EXISTS (SELECT 1 FROM pg_catalog.pg_namespace AS n
                                   WHERE n.nspname::text = \(profile.schema) AND pg_catalog.has_schema_privilege(n.oid, 'USAGE'))
                               AND EXISTS (SELECT 1 FROM readable_sources)
                               AND NOT EXISTS (SELECT 1 FROM requested_views AS v WHERE NOT EXISTS (
                                   SELECT 1 FROM readable_sources AS r WHERE r.relkind = 'v'
                                       AND r.schema_name = v.schema_name AND r.source_name = v.view_name))
                        FROM pg_catalog.pg_stat_ssl AS s WHERE s.pid = pg_catalog.pg_backend_pid() AND s.ssl
                        """, logger: Self.driverLogger).collect()
                    guard ContinuousClock.now < deadline else { throw MySQLProfileError.connectionTimedOut }
                    guard let row = rows.first else { throw MySQLProfileError.sourceUnavailable }
                    let (version, cipher, catalogAvailable) = try row.decode((String, String, Bool).self)
                    guard catalogAvailable else { throw MySQLProfileError.sourceUnavailable }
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
