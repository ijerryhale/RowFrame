import Crypto
import Foundation
import RowFrameCore
import Vapor

struct DiscoveredDatasetID: Sendable {
    enum Kind: String, Codable, Sendable { case discovered = "source", curated }

    let kind: Kind
    let name: MySQLCatalogDiscovery.SourceName

    var value: String { [kind.rawValue, Self.encode(name.schema), Self.encode(name.name)].joined(separator: ".") }

    init(kind: Kind, name: MySQLCatalogDiscovery.SourceName) {
        self.kind = kind
        self.name = name
    }

    init?(_ value: String) {
        guard value.utf8.count <= 720 else { return nil }
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, let kind = Kind(rawValue: String(parts[0])),
              let schema = Self.decode(String(parts[1])), let name = Self.decode(String(parts[2])),
              [schema, name].allSatisfy({ (1...64).contains($0.unicodeScalars.count) && !$0.utf8.contains(0) }) else { return nil }
        self.init(kind: kind, name: .init(schema: schema, name: name))
    }

    static func encode(_ value: String) -> String {
        Data(value.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func decode(_ value: String) -> String? {
        var encoded = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        encoded.append(String(repeating: "=", count: (4 - encoded.count % 4) % 4))
        guard let bytes = Data(base64Encoded: encoded), let string = String(data: bytes, encoding: .utf8),
              encode(string) == value else { return nil }
        return string
    }
}

struct CuratedDatasetDraft: Content {
    struct Field: Content {
        let fieldId: String
        let label: String
    }

    struct Measure: Content {
        let measureId: String
        let label: String
        let unit: String
    }

    struct Input: Content {
        let fieldId: String
        let label: String
        let required: Bool
    }

    let label: String
    let grain: String
    let fields: [Field]
    let measures: [Measure]
    let inputs: [Input]
}

struct CuratedDatasetRecord: Content {
    let revision: String
    let definition: CuratedDatasetDraft
}

actor CuratedDatasetStore {
    private let directory: URL

    init(directory: URL) {
        self.directory = directory
    }

    func read(for workspace: FixtureWorkspace, id: DiscoveredDatasetID) throws -> CuratedDatasetRecord? {
        do {
            return try readMySQLSettings(CuratedDatasetRecord.self, from: file(for: workspace, id: id))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return nil
        } catch {
            throw Self.unavailable
        }
    }

    func publish(
        _ definition: CuratedDatasetDraft, replacing revision: String?, for workspace: FixtureWorkspace,
        id: DiscoveredDatasetID, authorize: @Sendable () throws -> Void
    ) throws -> CuratedDatasetRecord {
        try authorize()
        guard try read(for: workspace, id: id)?.revision == revision else {
            throw APIProblem(.conflict, code: "dataset_revision_changed", message: "The shared definition changed. Reopen it and try again.")
        }
        let record = CuratedDatasetRecord(revision: UUID().uuidString.lowercased(), definition: definition)
        let data = try JSONEncoder().encode(record)
        guard data.count <= 16_384 else { throw DiscoveredDatasetFactory.invalidDefinition }
        let path = file(for: workspace, id: id)
        do {
            try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try data.write(to: path, options: .atomic)
        } catch {
            throw Self.unavailable
        }
        return record
    }

    private func file(for workspace: FixtureWorkspace, id: DiscoveredDatasetID) -> URL {
        let key = SHA256.hash(data: Data(id.value.utf8)).map { String(format: "%02x", Int($0)) }.joined()
        return directory.appendingPathComponent(workspace.rawValue, isDirectory: true).appendingPathComponent(key + ".json")
    }

    private static let unavailable = APIProblem(.serviceUnavailable, code: "dataset_storage_unavailable",
                                                message: "The workspace's shared definitions could not be read or saved.")
}

struct DiscoveredDatasetFactory {
    static let grain = "One row per source row"
    static let invalidDefinition = APIProblem(.unprocessableEntity, code: "invalid_dataset_definition",
                                              message: "Use readable fields and compatible measures from the current source. Enter a label and grain.")
    static let changed = APIProblem(.unprocessableEntity, code: "dataset_definition_changed",
                                     message: "The source columns or grants have changed. Update the shared definition or choose another dataset.")

    static func binding(
        for source: MySQLCatalogDiscovery.Source, id: DiscoveredDatasetID,
        draft: CuratedDatasetDraft? = nil, revision: String? = nil
    ) throws -> DatasetBinding {
        let metadata = JSONEncoder()
        metadata.outputFormatting = .sortedKeys
        let fingerprint = Data(SHA256.hash(data: try metadata.encode(source))).base64EncodedString()
        let supported = source.columns.compactMap { column in
            field(column).map { (FieldID("field." + DiscoveredDatasetID.encode(column.name)), $0) }
        }
        let fields = Dictionary(uniqueKeysWithValues: supported)
        let candidates = [DatasetBinding.rowCount] + supported.compactMap { id, binding -> MeasureDefinition? in
            guard binding.valueType == .integer || binding.valueType == .decimal else { return nil }
            let measureID = MeasureID("sum." + DiscoveredDatasetID.encode(binding.valueColumn))
            return MeasureDefinition(id: measureID, label: binding.valueColumn, aggregation: .sum(id),
                                     format: .decimal, unit: "source units", validRollups: DatasetBinding.rollups)
        }
        let suggestions = Set(candidates.filter { measure in
            guard case .sum(let field) = measure.aggregation, let name = fields[field]?.valueColumn.lowercased() else { return true }
            return name != "id" && !name.hasSuffix("_id")
        }.map(\.id))

        var labels: [FieldID: String] = [:]
        var measures = candidates
        var inputs: [InputDefinition] = []
        var inputBindings: [InputID: DatasetBinding.Input] = [:]
        if let draft {
            guard label(draft.label), label(draft.grain, limit: 240), !draft.measures.isEmpty else { throw invalidDefinition }
            for field in draft.fields {
                let id = FieldID(field.fieldId)
                guard fields[id] != nil, labels[id] == nil, label(field.label) else { throw invalidDefinition }
                labels[id] = field.label
            }
            let byID = Dictionary(uniqueKeysWithValues: candidates.map { ($0.id.rawValue, $0) })
            var seen: Set<String> = []
            measures = try draft.measures.map { measure in
                guard let available = byID[measure.measureId], seen.insert(measure.measureId).inserted,
                      label(measure.label), label(measure.unit) else { throw invalidDefinition }
                return MeasureDefinition(id: available.id, label: measure.label, aggregation: available.aggregation,
                                         format: available.format, unit: measure.unit, validRollups: available.validRollups)
            }
            for input in draft.inputs {
                let fieldID = FieldID(input.fieldId)
                guard let field = fields[fieldID], label(input.label) else { throw invalidDefinition }
                let id = InputID("input." + DiscoveredDatasetID.encode(field.valueColumn))
                guard inputBindings[id] == nil else { throw invalidDefinition }
                inputBindings[id] = .scalar(fieldID)
                inputs.append(.init(id: id, label: input.label, valueType: field.valueType, isRequired: input.required))
            }
        }

        let definitions = supported.map { id, binding in
            FieldDefinition(id: id, label: labels[id] ?? binding.valueColumn, valueType: binding.valueType,
                            allowedPlacements: [.rows, .columns, .filters])
        }
        let grain = draft?.grain ?? Self.grain
        let title = draft?.label ?? "\(source.schema).\(source.name)"
        let grants = Set(fields.keys)
        let definition = DatasetDefinition(id: DatasetID(id.value), label: title, grain: grain,
                                           fields: definitions, measures: measures, inputs: inputs)
        return DatasetBinding(definition: definition, revision: "\(revision ?? "discovered"):\(fingerprint)", viewName: source.name,
                              fields: fields, inputs: inputBindings, rowPolicy: .unrestricted,
                              fieldGrants: [.administrator: grants, .broadAnalyst: grants], schema: source.schema,
                              suggestedMeasures: draft == nil ? suggestions : Set(measures.map(\.id)))
    }

    private static func label(_ value: String, limit: Int = 120) -> Bool {
        (1...limit).contains(value.unicodeScalars.count) && !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private static func field(_ column: MySQLCatalogDiscovery.Column) -> MySQLFieldBinding? {
        switch column.dataType {
        case "tinyint", "smallint", "mediumint", "int", "bigint":
            guard let type = column.columnType else { return nil }
            return .integer(column: column.name, unsigned: type.contains("unsigned"))
        case "decimal":
            guard let parts = sizes(column.columnType), parts.count == 2,
                  (1...65).contains(parts[0]), (0...min(30, parts[0])).contains(parts[1]) else { return nil }
            return .decimal(column: column.name, precision: parts[0], scale: parts[1])
        case "char", "varchar":
            guard let parts = sizes(column.columnType), parts.count == 1, (0...128).contains(parts[0]) else { return nil }
            return .text(column: column.name)
        case "date":
            return .date(column: column.name)
        default:
            return nil
        }
    }

    private static func sizes(_ type: String?) -> [Int]? {
        guard let type, let start = type.firstIndex(of: "("), let end = type.firstIndex(of: ")"), start < end else { return nil }
        return type[type.index(after: start)..<end].split(separator: ",").compactMap { Int($0) }
    }
}
