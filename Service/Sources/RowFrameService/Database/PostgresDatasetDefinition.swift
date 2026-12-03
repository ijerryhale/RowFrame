//
//  PostgresDatasetDefinition.swift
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

struct PostgresDatasetDefinition {
    private struct ColumnBinding: Encodable {
        let name: String
        let dataType: String
        let position: Int
        let nullable: Bool

        init(_ column: DatasetSourceColumn) {
            name = column.name
            dataType = column.dataType
            position = column.position
            nullable = column.nullable
        }
    }

    private struct SourceBinding: Encodable {
        let relation: Int64
        let columns: [ColumnBinding]
    }

    let catalog: DatasetDefinition
    let metadata: DatasetSourceMetadata
    let buckets: [FieldID: PostgresDateBucket]
    let inputBindings: [InputID: DatasetBinding.Input]
    let suggestedMeasures: Set<MeasureID>
    let catalogRevision: String
    let sourceBinding: String

    init(_ source: PostgresCatalogDiscovery.Source, id: PostgresDatasetID, draft: CuratedDatasetDraft? = nil) throws {
        let settings = draft?.dateBuckets ?? .standard
        guard settings.isValid else { throw DiscoveredDatasetFactory.invalidDefinition }
        var fields: [FieldDefinition] = []
        var metadata: [FieldID: DatasetSourceColumn] = [:]
        var unsupported: [DatasetSourceColumn] = []
        for column in source.columns {
            guard let type = column.valueType else {
                if column.builtin.flatMap(PostgresDateBucket.SourceType.init(rawValue:)) == nil {
                    unsupported.append(column.metadata)
                }
                continue
            }
            let id = FieldID("field." + DiscoveredDatasetID.encode(column.metadata.name))
            fields.append(.init(id: id, label: column.metadata.name, valueType: type, allowedPlacements: [.rows, .columns, .filters]))
            metadata[id] = column.metadata
        }
        let fieldTypes = Dictionary(uniqueKeysWithValues: fields.map { ($0.id, $0.valueType) })
        let candidates = Self.candidates(fields: fields, metadata: metadata, fieldTypes: fieldTypes,
                                        columns: source.columns.map(\.metadata))
        var labels: [FieldID: String] = [:]
        var measures = candidates
        var inputs: [InputDefinition] = []
        var bindings: [InputID: DatasetBinding.Input] = [:]
        var referenced: Set<FieldID> = []
        if let draft {
            guard DiscoveredDatasetFactory.label(draft.label), DiscoveredDatasetFactory.label(draft.grain, limit: 240),
                  !draft.measures.isEmpty,
                  Set(draft.measures.map(\.measureId)).count == draft.measures.count else {
                throw DiscoveredDatasetFactory.invalidDefinition
            }
            for field in draft.fields {
                let id = FieldID(field.fieldId)
                guard fieldTypes[id] != nil, labels[id] == nil, DiscoveredDatasetFactory.label(field.label) else {
                    throw DiscoveredDatasetFactory.invalidDefinition
                }
                labels[id] = field.label
                referenced.insert(id)
            }
            let byID = Dictionary(uniqueKeysWithValues: candidates.map { ($0.id.rawValue, $0) })
            measures = try draft.measures.map {
                try DiscoveredDatasetFactory.curatedMeasure($0, available: byID[$0.measureId], fields: fieldTypes)
            }
            for measure in measures {
                referenced.formUnion(measure.aggregation.fieldIDs)
                if case .scoped(let field) = measure.currency { referenced.insert(field) }
            }
            for input in draft.inputs {
                let fieldID = FieldID(input.fieldId)
                guard let type = fieldTypes[fieldID], let column = metadata[fieldID], DiscoveredDatasetFactory.label(input.label) else {
                    throw DiscoveredDatasetFactory.invalidDefinition
                }
                let kind = input.kind ?? .scalar
                let id = InputID("input." + DiscoveredDatasetID.encode(column.name))
                guard bindings[id] == nil, kind == .scalar || (kind == .range && type.isOrdered) else {
                    throw DiscoveredDatasetFactory.invalidDefinition
                }
                bindings[id] = .scalar(fieldID)
                referenced.insert(fieldID)
                inputs.append(.init(id: id, label: input.label, valueType: type, isRequired: input.required, kind: kind))
            }
        }
        var definitions = fields.map { field in
            FieldDefinition(id: field.id, label: labels[field.id] ?? field.label,
                            valueType: field.valueType, allowedPlacements: field.allowedPlacements)
        }
        var buckets: [FieldID: PostgresDateBucket] = [:]
        for column in source.columns {
            guard let type = column.builtin.flatMap(PostgresDateBucket.SourceType.init(rawValue:)) else { continue }
            let name = column.metadata.name
            let field = FieldID("field." + DiscoveredDatasetID.encode(name))
            for period in PostgresDateBucket.periods(for: settings) {
                let bucket = PostgresDateBucket(sourceColumn: name, sourceType: type, period: period, settings: settings)
                buckets[bucket.id] = bucket
                definitions.append(bucket.definition(label: labels[field] ?? name))
                if type != .date, period == .month { metadata[bucket.id] = column.metadata }
            }
        }
        self.buckets = buckets
        let name = source.candidate.name
        catalog = DatasetDefinition(id: DatasetID(id.value), label: draft?.label ?? "\(name.schema).\(name.name)",
            grain: draft?.grain ?? DiscoveredDatasetFactory.grain, fields: definitions, measures: measures, inputs: inputs)
        for measure in measures {
            do { try catalog.validateMeasure(measure) } catch { throw DiscoveredDatasetFactory.invalidDefinition }
        }
        self.metadata = .init(candidate: source.candidate, fields: metadata, unsupportedColumns: unsupported)
        inputBindings = bindings
        suggestedMeasures = draft == nil ? [DatasetBinding.rowCount.id] : Set(measures.map(\.id))
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let columns = source.columns.map(\.metadata)
        catalogRevision = try Self.fingerprint(source.relation, columns: columns, encoder: encoder)
        let requiredColumns = referenced.compactMap { metadata[$0] }.sorted { $0.position < $1.position }
        sourceBinding = try Self.fingerprint(source.relation, columns: requiredColumns, encoder: encoder)
    }

    private static func candidates(fields: [FieldDefinition], metadata: [FieldID: DatasetSourceColumn],
                                   fieldTypes: [FieldID: ValueType], columns: [DatasetSourceColumn]) -> [MeasureDefinition] {
        let currencyColumns = columns.map(\.name).filter(DiscoveredDatasetFactory.isCurrencyColumn)
        return [DatasetBinding.rowCount] + fields.compactMap { field in
            guard let column = metadata[field.id], field.valueType == .integer || field.valueType == .decimal else { return nil }
            let currency = DiscoveredDatasetFactory.inferredCurrency(for: column.name, markers: currencyColumns, fields: fieldTypes)
            return .init(id: MeasureID("sum." + DiscoveredDatasetID.encode(column.name)), label: column.name,
                         aggregation: .sum(field.id), format: currency == nil ? .decimal : .currency,
                         unit: currency == nil ? "source units" : "currency", validRollups: DatasetBinding.rollups,
                         decimalScale: field.valueType == .integer ? 0 : scale(column.dataType), currency: currency)
        }
    }

    private static func scale(_ type: String) -> Int? {
        guard type.hasPrefix("numeric("), type.hasSuffix(")"), let comma = type.lastIndex(of: ","),
              let scale = Int(type[type.index(after: comma)..<type.index(before: type.endIndex)]),
              (0...30).contains(scale) else { return nil }
        return scale
    }

    private static func fingerprint(_ relation: Int64, columns: [DatasetSourceColumn], encoder: JSONEncoder) throws -> String {
        let binding = SourceBinding(relation: relation, columns: columns.map(ColumnBinding.init))
        return DiscoveredDatasetID.encode(Data(SHA256.hash(data: try encoder.encode(binding))))
    }
}
