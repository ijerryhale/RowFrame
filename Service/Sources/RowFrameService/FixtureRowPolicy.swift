import Crypto
import Foundation
import Vapor

enum FixtureRowScope: Codable, Equatable, Sendable {
    case all
    case customers([UInt64])
}

struct PivotPermissions: Codable, Equatable, Sendable {
    let workspace: String
    let dataset: String
    let definitionRevision: String
    let sourceRevision: String
    let role: FixtureRole
    let rows: FixtureRowScope
    let policyRevision: String?
}

struct FixtureRowPolicy: Sendable {
    // Sample Customer 124 and Sample Customer 141 each have orders in the sample.
    private static let restrictedCustomers: [UInt64] = [124, 141]
    // Customer numbers in the historical sales sample seed, including customers with no orders.
    static let fixtureCustomers: Set<UInt64> = [
        103, 112, 114, 119, 121, 124, 125, 128, 129, 131, 141, 144, 145, 146, 148, 151, 157, 161,
        166, 167, 168, 169, 171, 172, 173, 175, 177, 181, 186, 187, 189, 198, 201, 202, 204, 205,
        206, 209, 211, 216, 219, 223, 227, 233, 237, 239, 240, 242, 247, 249, 250, 256, 259, 260,
        273, 276, 278, 282, 286, 293, 298, 299, 303, 307, 311, 314, 319, 320, 321, 323, 324, 328,
        333, 334, 335, 339, 344, 347, 348, 350, 353, 356, 357, 361, 362, 363, 369, 376, 379, 381,
        382, 385, 386, 398, 406, 409, 412, 415, 424, 443, 447, 448, 450, 452, 455, 456, 458, 459,
        462, 465, 471, 473, 475, 477, 480, 481, 484, 486, 487, 489, 495, 496,
    ]

    let file: String?

    struct Scope: Sendable {
        let rows: FixtureRowScope
        let revision: String?
    }

    func scope(for access: WorkspaceAccess) throws -> Scope {
        let assignedCustomers = access.role == .restrictedAnalyst ? Self.restrictedCustomers : nil
        var customers = assignedCustomers
        var revision: String?
        if let file {
            do {
                let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: file))
                defer { try? handle.close() }
                let limit = 16_384
                let attributes = try FileManager.default.attributesOfItem(atPath: file)
                guard let modified = attributes[.modificationDate] as? Date,
                      let data = try handle.read(upToCount: limit + 1), data.count <= limit else { throw Self.unavailable }
                let grants = try JSONDecoder().decode([String: [String: [String]]].self, from: data)
                if let override = grants[access.workspace.rawValue]?[access.identity.subject] {
                    let allowed = try Set(override.map { text in
                        guard let id = UInt64(text), String(id) == text else { throw Self.unavailable }
                        return id
                    })
                    customers = assignedCustomers.map { $0.filter(allowed.contains) } ?? allowed.sorted()
                }
                let digest = Data(SHA256.hash(data: data)).base64EncodedString()
                revision = "\(modified.timeIntervalSince1970):\(digest)"
            } catch {
                throw Self.unavailable
            }
        }
        return Scope(rows: customers.map(FixtureRowScope.customers) ?? .all, revision: revision)
    }

    func permissions(for access: WorkspaceAccess, dataset: DatasetBinding, sourceRevision: String) throws -> PivotPermissions {
        let scope = try scope(for: access)
        switch dataset.rowPolicy {
        case .customers(let field):
            guard case .unsignedMember = dataset.fields[field] else { throw Self.unavailable }
        case .unrestricted:
            guard scope.rows == .all else { throw WorkspaceDatasets.sourceUnavailable }
        }
        return PivotPermissions(workspace: access.workspace.rawValue, dataset: dataset.id, definitionRevision: dataset.revision,
                                sourceRevision: sourceRevision, role: access.role, rows: scope.rows, policyRevision: scope.revision)
    }

    private static let unavailable = APIProblem(.serviceUnavailable, code: "row_policy_unavailable",
                                                message: "Row permissions are unavailable. Try again.")
}
