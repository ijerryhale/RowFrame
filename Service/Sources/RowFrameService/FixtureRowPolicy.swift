import Crypto
import Foundation
import Vapor

enum FixtureRowScope: Codable, Equatable, Sendable {
    case all
    case regions([UInt64])
}

struct PivotPermissions: Codable, Equatable, Sendable {
    let workspace: String
    let dataset: String
    let sourceRevision: String?
    let role: FixtureRole
    let rows: FixtureRowScope
    let policyRevision: String?
}

struct FixtureRowPolicy: Sendable {
    let file: String?

    func permissions(for access: WorkspaceAccess, dataset: String, sourceRevision: String? = nil) throws -> PivotPermissions {
        _ = try access.dataset(dataset)
        let assignedRegions: [UInt64]? = access.role == .restrictedAnalyst ? [9007199254740993, 9007199254740994] : nil
        var regions = assignedRegions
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
                    regions = assignedRegions.map { $0.filter(allowed.contains) } ?? allowed.sorted()
                }
                let digest = Data(SHA256.hash(data: data)).base64EncodedString()
                revision = "\(modified.timeIntervalSince1970):\(digest)"
            } catch {
                throw Self.unavailable
            }
        }
        return PivotPermissions(workspace: access.workspace.rawValue, dataset: dataset, sourceRevision: sourceRevision, role: access.role,
                                rows: regions.map(FixtureRowScope.regions) ?? .all, policyRevision: revision)
    }

    private static let unavailable = APIProblem(.serviceUnavailable, code: "row_policy_unavailable",
                                                message: "Row permissions are unavailable. Try again.")
}
