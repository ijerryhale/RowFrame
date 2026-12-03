//
//  DiscoveredDatasets.swift
//  RowFrame
//
//  Copyright (c) 2026 Jerry Hale.
//
//  This file is part of RowFrame and is licensed under the GNU Affero
//  General Public License, version 3 only. See LICENSE for the full text.
//
//  SPDX-License-Identifier: AGPL-3.0-only
//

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
        encode(Data(value.utf8))
    }

    static func encode(_ value: Data) -> String {
        value.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func decode(_ value: String) -> String? {
        decodeBytes(value).flatMap { String(data: $0, encoding: .utf8) }
    }

    static func decodeBytes(_ value: String) -> Data? {
        var encoded = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        encoded.append(String(repeating: "=", count: (4 - encoded.count % 4) % 4))
        guard let bytes = Data(base64Encoded: encoded), encode(bytes) == value else { return nil }
        return bytes
    }
}

struct PostgresDatasetID: Sendable {
    enum Kind: String, Sendable {
        case discovered = "postgres-source", curated = "postgres-curated", published = "postgres-published"
    }

    let kind: Kind
    let sourceID: String
    let name: DatasetSourceName

    var value: String {
        [kind.rawValue, sourceID, DiscoveredDatasetID.encode(name.schema), DiscoveredDatasetID.encode(name.name)].joined(separator: ".")
    }

    init(kind: Kind, sourceID: String, name: DatasetSourceName) {
        self.kind = kind
        self.sourceID = sourceID
        self.name = name
    }

    init?(_ value: String) {
        guard value.utf8.count <= 240 else { return nil }
        let parts = value.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 4, let kind = Kind(rawValue: parts[0]),
              parts[1].count == 43, DiscoveredDatasetID.decodeBytes(parts[1])?.count == 32,
              let name = Self.name(schema: parts[2], relation: parts[3]) else { return nil }
        self.init(kind: kind, sourceID: parts[1], name: name)
    }

    static func isLegacy(_ value: String) -> Bool {
        if value == "postgres-order-details" { return true }
        guard value.utf8.count <= 200 else { return false }
        let parts = value.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        return parts.count == 3 && parts[0] == Kind.discovered.rawValue && name(schema: parts[1], relation: parts[2]) != nil
    }

    static func name(schema: String, relation: String) -> DatasetSourceName? {
        guard let schema = DiscoveredDatasetID.decode(schema), PostgresConnectionProfile.isIdentifier(schema),
              let relation = DiscoveredDatasetID.decode(relation), PostgresConnectionProfile.isIdentifier(relation) else { return nil }
        return .init(schema: schema, name: relation)
    }
}

struct WeightedRatioSettings: Content {
    let numeratorFieldId: String
    let denominatorFieldId: String
    let eligibleRows: WeightedRatio.EligibleRows
    let rounding: WeightedRatio.Rounding
    let zeroDenominator: WeightedRatio.ZeroDenominator

    init(_ ratio: WeightedRatio) {
        numeratorFieldId = ratio.numerator.rawValue
        denominatorFieldId = ratio.denominator.rawValue
        eligibleRows = ratio.eligibleRows
        rounding = ratio.rounding
        zeroDenominator = ratio.zeroDenominator
    }

    var ratio: WeightedRatio {
        .init(numerator: FieldID(numeratorFieldId), denominator: FieldID(denominatorFieldId),
              eligibleRows: eligibleRows, rounding: rounding, zeroDenominator: zeroDenominator)
    }
}

struct PercentOfTotalSettings: Content {
    let baseMeasureId: String
    let denominator: PercentOfTotal.Denominator

    init(_ percent: PercentOfTotal) {
        baseMeasureId = percent.baseMeasureID.rawValue
        denominator = percent.denominator
    }

    var percent: PercentOfTotal {
        .init(baseMeasureID: MeasureID(baseMeasureId), denominator: denominator)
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
        let currencyFieldId: String?
        let normalizedCurrency: String?
        let weightedRatio: WeightedRatioSettings?
        let percentOfTotal: PercentOfTotalSettings?
        let format: String?
        let decimalScale: Int?
    }

    struct Input: Content {
        let fieldId: String
        let label: String
        let required: Bool
        let kind: InputDefinition.Kind?
    }

    let label: String
    let grain: String
    let fields: [Field]
    let measures: [Measure]
    let inputs: [Input]
    let dateBuckets: DateBucketSettings?
    let joinPaths: [CuratedJoin]?
}

struct CuratedDatasetRecord: Content {
    let revision: String
    let definition: CuratedDatasetDraft
}

actor CuratedDatasetStore {
    struct Stored: Codable, Sendable {
        let revision: String
        let definition: CuratedDatasetDraft
        let sourceBinding: String?

        var record: CuratedDatasetRecord { .init(revision: revision, definition: definition) }
    }

    private let directory: URL

    init(directory: URL) {
        self.directory = directory
    }

    func read(for workspace: WorkspaceID, id: String) throws -> Stored? {
        do {
            return try readMySQLSettings(Stored.self, from: file(for: workspace, id: id))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return nil
        } catch {
            throw Self.unavailable
        }
    }

    func publish(
        _ definition: CuratedDatasetDraft, replacing revision: String?, for workspace: WorkspaceID,
        id: String, sourceBinding: String? = nil, authorize: @Sendable () throws -> Void
    ) throws -> CuratedDatasetRecord {
        try authorize()
        guard try read(for: workspace, id: id)?.revision == revision else {
            throw APIProblem(.conflict, code: "dataset_revision_changed", message: "The shared definition changed. Reopen it and try again.")
        }
        let record = Stored(revision: UUID().uuidString.lowercased(), definition: definition, sourceBinding: sourceBinding)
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
        return record.record
    }

    private func file(for workspace: WorkspaceID, id: String) -> URL {
        let key = SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", Int($0)) }.joined()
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
        draft: CuratedDatasetDraft? = nil, revision: String? = nil,
        scoped: WorkspaceMemberships.RestrictedSource? = nil
    ) throws -> DatasetBinding {
        let metadata = JSONEncoder()
        metadata.outputFormatting = .sortedKeys
        let fingerprint = Data(SHA256.hash(data: try metadata.encode(source))).base64EncodedString()
        let supported = source.columns.compactMap { column in
            field(column).map { (FieldID("field." + DiscoveredDatasetID.encode(column.name)), $0) }
        }
        var fields = Dictionary(uniqueKeysWithValues: supported)
        let dateBuckets = draft?.dateBuckets ?? .standard
        guard dateBuckets.isValid else {
            throw APIProblem(.unprocessableEntity, code: "invalid_dataset_definition",
                             message: "Choose a valid reporting time zone and a fiscal start month from 1 through 12.")
        }
        let currencyColumns = source.columns.map(\.name).filter(isCurrencyColumn)
        let fieldTypes = fields.mapValues(\.valueType)
        let candidates = [DatasetBinding.rowCount] + supported.flatMap { id, binding in
            let column = binding.valueColumn
            let suffix = DiscoveredDatasetID.encode(column)
            let distinct = DatasetBinding.distinctMeasure("distinctCount." + suffix, field: id, label: column)
            guard let scale = binding.numericScale else { return [distinct] }
            let currency = inferredCurrency(for: column, markers: currencyColumns, fields: fieldTypes)
            return [.sum(id), .min(id), .max(id), .average(id)].map { (aggregation: MeasureAggregation) in
                DatasetBinding.numericMeasure(aggregation.kind.rawValue + "." + suffix, label: column, aggregation: aggregation,
                                              operand: binding.valueType, scale: scale, currency: currency)
            } + [distinct]
        }
        let suggestions = Set(candidates.filter { measure in
            if measure.currency == .unresolved { return false }
            switch measure.aggregation {
            case .rowCount: return true
            case .sum(let field):
                guard let name = fields[field]?.valueColumn.lowercased() else { return false }
                return name != "id" && !name.hasSuffix("_id")
            default: return false
            }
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
            measures = try curatedMeasures(draft.measures, candidates: candidates,
                                           columns: fields.mapValues(\.valueColumn), fieldTypes: fieldTypes,
                                           currencyColumns: currencyColumns)
            for input in draft.inputs {
                let fieldID = FieldID(input.fieldId)
                guard let field = fields[fieldID], label(input.label) else { throw invalidDefinition }
                let kind = input.kind ?? .scalar
                guard kind == .scalar || (kind == .range && field.valueType.isOrdered) else { throw invalidDefinition }
                let id = InputID("input." + DiscoveredDatasetID.encode(field.valueColumn))
                guard inputBindings[id] == nil else { throw invalidDefinition }
                inputBindings[id] = .scalar(fieldID)
                inputs.append(.init(id: id, label: input.label, valueType: field.valueType, isRequired: input.required, kind: kind))
            }
        }

        var definitions = supported.map { id, binding in
            FieldDefinition(id: id, label: labels[id] ?? binding.valueColumn, valueType: binding.valueType,
                            allowedPlacements: [.rows, .columns, .filters])
        }
        for column in source.columns {
            guard let sourceType = MySQLDateBucket.SourceType(rawValue: column.dataType) else { continue }
            let sourceID = FieldID("field." + DiscoveredDatasetID.encode(column.name))
            for period in MySQLDateBucket.Period.allCases where !period.isFiscal || dateBuckets.fiscalYearStartMonth != nil {
                let bucket = MySQLDateBucket(column: column.name, type: sourceType, period: period, settings: dateBuckets)
                let id = FieldID(bucket.fieldID)
                fields[id] = .dateBucket(bucket)
                definitions.append(.init(id: id, label: "\(labels[sourceID] ?? column.name) (\(period.label))",
                                         valueType: .member, allowedPlacements: [.rows, .columns, .filters]))
            }
        }
        let grain = draft?.grain ?? Self.grain
        let title = draft?.label ?? "\(source.schema).\(source.name)"
        let grants = Set(fields.keys)
        var fieldGrants: [WorkspaceRole: Set<FieldID>] = [.administrator: grants, .broadAnalyst: grants]
        var rowPolicy = DatasetBinding.RowPolicy.unrestricted
        if let scoped {
            let customerField = FieldID("field." + DiscoveredDatasetID.encode(scoped.customerColumn))
            let allowed = Set(scoped.restrictedColumns)
            guard case .integer(_, true) = fields[customerField],
                  allowed.isSubset(of: Set(supported.map { $0.1.valueColumn })) else {
                throw WorkspaceDatasets.sourceUnavailable
            }
            rowPolicy = .customers(customerField)
            fieldGrants[.restrictedAnalyst] = Set(fields.compactMap { id, field in allowed.contains(field.valueColumn) ? id : nil })
        }
        let definition = DatasetDefinition(id: DatasetID(id.value), label: title, grain: grain,
                                           fields: definitions, measures: measures, inputs: inputs)
        for measure in measures {
            do { try definition.validateMeasure(measure) } catch { throw invalidDefinition }
        }
        return DatasetBinding(definition: definition, revision: "rf22:\(revision ?? "discovered"):\(fingerprint)", viewName: source.name,
                              fields: fields, inputs: inputBindings, rowPolicy: rowPolicy,
                              fieldGrants: fieldGrants, schema: source.schema,
                              suggestedMeasures: draft == nil ? suggestions : Set(measures.map(\.id)))
    }

    static func curatedMeasures(
        _ draft: [CuratedDatasetDraft.Measure], candidates: [MeasureDefinition], columns: [FieldID: String],
        fieldTypes: [FieldID: ValueType], currencyColumns: [String]
    ) throws -> [MeasureDefinition] {
        let byID = Dictionary(uniqueKeysWithValues: candidates.map { ($0.id.rawValue, $0) })
        guard Set(draft.map(\.measureId)).count == draft.count,
              draft.allSatisfy({ label($0.label) && label($0.unit) }) else { throw invalidDefinition }
        let direct = try draft.filter { $0.percentOfTotal == nil }.map { measure in
            if let settings = measure.weightedRatio {
                return try weightedMeasure(measure, ratio: settings.ratio, columns: columns, fieldTypes: fieldTypes,
                                           currencyColumns: currencyColumns)
            }
            return try curatedMeasure(measure, available: byID[measure.measureId], fields: fieldTypes)
        }
        let directByID = Dictionary(uniqueKeysWithValues: direct.map { ($0.id.rawValue, $0) })
        return try draft.map { measure in
            if let direct = directByID[measure.measureId] { return direct }
            guard let settings = measure.percentOfTotal, let base = directByID[settings.baseMeasureId],
                  base.aggregation.kind == .sum || base.aggregation.kind == .rowCount,
                  isDerivedMeasureID(measure.measureId, prefix: "percent."), measure.format == "percentage",
                  measure.weightedRatio == nil, measure.currencyFieldId == nil, measure.normalizedCurrency == nil else {
                throw invalidDefinition
            }
            return MeasureDefinition(id: MeasureID(measure.measureId), label: measure.label,
                                     aggregation: .percentOfTotal(settings.percent), format: .percentage, unit: measure.unit,
                                     validRollups: base.validRollups, decimalScale: measure.decimalScale, currency: base.currency)
        }
    }

    private static func weightedMeasure(
        _ measure: CuratedDatasetDraft.Measure, ratio: WeightedRatio, columns: [FieldID: String],
        fieldTypes: [FieldID: ValueType], currencyColumns: [String]
    ) throws -> MeasureDefinition {
        let id = measure.measureId
        guard isDerivedMeasureID(id, prefix: "ratio."),
              let numerator = columns[ratio.numerator], let denominator = columns[ratio.denominator],
              let format = measure.format.flatMap(DisplayFormat.init(rawValue:)), let scale = measure.decimalScale,
              measure.currencyFieldId == nil, measure.normalizedCurrency == nil else { throw invalidDefinition }
        // Both field IDs resolve against this single source binding and therefore share its row grain.
        let currencies = [numerator, denominator].compactMap {
            inferredCurrency(for: $0, markers: currencyColumns, fields: fieldTypes)
        }
        let currency = currencies.first
        guard currency != .unresolved, currencies.allSatisfy({ $0 == currency }) else {
            throw APIProblem(.unprocessableEntity, code: "invalid_dataset_definition",
                             message: "Weighted ratio fields must share the same readable currency field when they contain money.")
        }
        guard format != .percentage || currencies.count != 1 else {
            throw APIProblem(.unprocessableEntity, code: "invalid_dataset_definition",
                             message: "Use a named rate when only one component contains money.")
        }
        return MeasureDefinition(id: MeasureID(id), label: measure.label, aggregation: .weightedRatio(ratio), format: format,
                                 unit: measure.unit, validRollups: DatasetBinding.rollups, decimalScale: scale,
                                 currency: currency)
    }

    private static func isDerivedMeasureID(_ id: String, prefix: String) -> Bool {
        guard id.hasPrefix(prefix) else { return false }
        let suffix = id.utf8.dropFirst(prefix.utf8.count)
        return (1...120).contains(suffix.count) && suffix.allSatisfy {
            (48...57).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
        }
    }

    static func curatedMeasure(
        _ measure: CuratedDatasetDraft.Measure, available: MeasureDefinition?, fields: [FieldID: ValueType]
    ) throws -> MeasureDefinition {
        guard let available, label(measure.label), label(measure.unit), measure.format == nil, measure.decimalScale == nil,
              measure.weightedRatio == nil, measure.percentOfTotal == nil else { throw invalidDefinition }
        let currency = try publicationCurrency(measure, available: available, fields: fields)
        let unit: String
        switch currency {
        case .fixed(let code): unit = code
        case .scoped, .unresolved: unit = "currency"
        case nil: unit = measure.unit
        }
        return .init(id: available.id, label: measure.label, aggregation: available.aggregation,
                     format: currency == nil ? available.format : .currency, unit: unit,
                     validRollups: available.validRollups, decimalScale: available.decimalScale, currency: currency)
    }

    private static func publicationCurrency(
        _ measure: CuratedDatasetDraft.Measure, available: MeasureDefinition, fields: [FieldID: ValueType]
    ) throws -> MeasureCurrency? {
        if let code = measure.normalizedCurrency {
            guard available.aggregation.kind.isNumericAggregate, measure.currencyFieldId == nil, MeasureCurrency.isCode(code) else {
                throw invalidDefinition
            }
            return .fixed(code)
        }
        if let field = measure.currencyFieldId.map(FieldID.init) {
            guard available.aggregation.kind.isNumericAggregate, fields[field] == .text else { throw invalidDefinition }
            return .scoped(field)
        }
        let unit = measure.unit.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let declaresCurrency = available.aggregation.kind.isNumericAggregate &&
            (unit == "CURRENCY" || (MeasureCurrency.isCode(unit) && Locale.Currency(unit).isISOCurrency))
        guard available.currency != .unresolved, available.currency != nil || !declaresCurrency else {
            throw APIProblem(.unprocessableEntity, code: "currency_policy_required",
                             message: "Choose a readable currency code field or an approved normalized currency for this measure.")
        }
        return available.currency
    }

    static func isCurrencyColumn(_ column: String) -> Bool {
        let name = column.lowercased()
        return name == "currency" || name == "currency_code" || name.hasSuffix("_currency") || name.hasSuffix("_currency_code")
    }

    static func inferredCurrency(
        for column: String, markers: [String], fields: [FieldID: ValueType]
    ) -> MeasureCurrency? {
        let name = column.lowercased()
        let related = markers.filter { marker in
            [name + "_currency", name + "_currency_code"].contains(marker.lowercased())
        }
        // An explicitly paired currency field also identifies money columns with business-specific names.
        let monetary: Set<Substring> = ["amount", "price", "cost", "revenue", "fee", "payment", "balance",
                                       "currency", "tax", "charge", "subtotal"]
        let qualifiedName = "_" + name
        let salesTotal = qualifiedName.hasSuffix("_gross_sales") || qualifiedName.hasSuffix("_net_sales")
        guard !related.isEmpty || salesTotal || name.split(separator: "_").contains(where: monetary.contains) else { return nil }
        let global = markers.filter { ["currency", "currency_code"].contains($0.lowercased()) }
        let applicable = related.isEmpty ? global : related
        if applicable.count == 1, let marker = applicable.first {
            let field = FieldID("field." + DiscoveredDatasetID.encode(marker))
            return fields[field] == .text ? .scoped(field) : .unresolved
        }
        return .unresolved
    }

    static func label(_ value: String, limit: Int = 120) -> Bool {
        (1...limit).contains(value.unicodeScalars.count) && !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    static func field(_ column: MySQLCatalogDiscovery.Column) -> MySQLFieldBinding? {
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
