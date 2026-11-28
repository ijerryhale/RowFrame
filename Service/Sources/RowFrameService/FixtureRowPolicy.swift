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
    let definitionRevision: String
    let sourceRevision: String
    let role: FixtureRole
    let rows: FixtureRowScope
    let policyRevision: String?
}

struct FixtureRowPolicy: Sendable {
    private static let restrictedRegions: [UInt64] = [9007199254740993, 9007199254740994]
    static let fixtureRegions = Set(restrictedRegions + [9007199254740995])

    let file: String?

    struct Scope: Sendable {
        let rows: FixtureRowScope
        let revision: String?
    }

    func scope(for access: WorkspaceAccess) throws -> Scope {
        let assignedRegions = access.role == .restrictedAnalyst ? Self.restrictedRegions : nil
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
        return Scope(rows: regions.map(FixtureRowScope.regions) ?? .all, revision: revision)
    }

    func permissions(for access: WorkspaceAccess, dataset: DatasetBinding, sourceRevision: String) throws -> PivotPermissions {
        let scope = try scope(for: access)
        switch dataset.rowPolicy {
        case .regions(let field):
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
