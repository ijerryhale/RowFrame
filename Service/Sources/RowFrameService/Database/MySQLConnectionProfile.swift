import Foundation
import NIOCore
import Vapor

struct MySQLConnectionProfile: Codable, Sendable {
    let name: String
    let host: String
    let port: Int
    let database: String
    let tlsTrust: String
    let secretRef: String
    let allowedSchemas: [String]
    let allowedViews: [MySQLCatalogView]
}

struct MySQLCatalogView: Codable, Sendable {
    let schema: String
    let view: String

    var sql: String { "`\(schema)`.`\(view)`" }

    static func isIdentifier(_ value: String) -> Bool {
        (1 ... 64).contains(value.utf8.count) && value.utf8.allSatisfy {
            (48 ... 57).contains($0) || (65 ... 90).contains($0) || (97 ... 122).contains($0) || $0 == 95
        }
    }
}

enum MySQLProfileError: String, Error, CustomStringConvertible {
    case invalidProfile = "invalid_profile"
    case profileStorageUnavailable = "profile_storage_unavailable"
    case networkPolicyUnavailable = "network_policy_unavailable"
    case targetNotAllowed = "target_not_allowed"
    case sourceNotAllowed = "source_not_allowed"
    case credentialsUnavailable = "credentials_unavailable"
    case trustUnavailable = "trust_unavailable"
    case tlsVerificationFailed = "tls_verification_failed"
    case connectionTimedOut = "connection_timed_out"
    case connectionFailed = "connection_failed"
    case sourceUnavailable = "source_unavailable"

    static let queryUnavailable = APIProblem(.serviceUnavailable, code: "database_unavailable",
                                             message: "The workspace MySQL connection is unavailable.")

    var description: String {
        let message: String
        switch self {
        case .invalidProfile: message = "Check the connection profile settings."
        case .profileStorageUnavailable: message = "The workspace profile could not be read or saved."
        case .networkPolicyUnavailable: message = "The operator's database network policy could not be read."
        case .targetNotAllowed: message = "The MySQL host and port are outside the approved network policy."
        case .sourceNotAllowed: message = "Approve the fixture catalog view in the connection profile."
        case .credentialsUnavailable: message = "Check the server-side reporting credential reference."
        case .trustUnavailable: message = "Check the server-side MySQL CA reference."
        case .tlsVerificationFailed: message = "Verify the MySQL certificate chain and hostname."
        case .connectionTimedOut: message = "MySQL did not respond within the connection test limit."
        case .connectionFailed: message = "Check that MySQL is reachable and accepts the reporting credentials."
        case .sourceUnavailable: message = "Check the catalog view and its read grants."
        }
        return "\(rawValue): \(message)"
    }
}

struct MySQLNetworkPolicy: Sendable {
    struct Target: Decodable {
        let host: String
        let port: Int
        let address: String
    }

    let file: String?
    let fixtureHost: String
    let fixturePort: Int

    func address(for profile: MySQLConnectionProfile) throws -> SocketAddress {
        let targets: [Target]
        if let file {
            let url = URL(fileURLWithPath: file)
            guard let configured = try? readMySQLSettings([Target].self, from: url) else {
                throw MySQLProfileError.networkPolicyUnavailable
            }
            targets = configured
        } else {
            let address = fixtureHost.lowercased() == "localhost" ? "127.0.0.1" : fixtureHost
            targets = [Target(host: fixtureHost, port: fixturePort, address: address)]
        }
        let matching = targets.filter { $0.port == profile.port && $0.host.lowercased() == profile.host.lowercased() }
        guard matching.count == 1, let target = matching.first,
              let address = try? SocketAddress(ipAddress: target.address, port: target.port) else {
            throw MySQLProfileError.targetNotAllowed
        }
        // MySQLKit verifies IP certificates against the socket address and DNS certificates against the hostname.
        if let literal = try? SocketAddress(ipAddress: profile.host, port: profile.port), address != literal {
            throw MySQLProfileError.targetNotAllowed
        }
        return address
    }
}

func readMySQLSettings<T: Decodable>(_ type: T.Type, from url: URL) throws -> T {
    let file = try FileHandle(forReadingFrom: url)
    defer { try? file.close() }
    let limit = 16_384
    guard let data = try file.read(upToCount: limit + 1), data.count <= limit else { throw MySQLProfileError.invalidProfile }
    return try JSONDecoder().decode(type, from: data)
}
