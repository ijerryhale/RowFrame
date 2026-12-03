//
//  PivotResultAssembly.swift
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
import RowFrameCore

enum PivotResultAssembly {
    static let maxGroups = 500
    static let maxAxisPaths = 100
    static let maxLogicalCells = 10_000

    static func requireGroupBudget(_ count: Int) throws {
        guard count <= maxGroups else {
            throw PivotBudgetFailure(resource: .groups, phase: .result, limit: maxGroups, minimum: count)
        }
    }

    static func planBudget(rowDepth: Int, columnDepth: Int, measures: Int) -> PivotBudgetFailure? {
        let rowLevels = rowDepth + 1
        let columnLevels = columnDepth + 1
        let budgets: [PivotBudgetFailure] = [
            .init(resource: .rowPaths, phase: .plan, limit: maxAxisPaths, minimum: rowLevels),
            .init(resource: .columnPaths, phase: .plan, limit: maxAxisPaths, minimum: columnLevels),
            .init(resource: .groups, phase: .plan, limit: maxGroups, minimum: rowLevels * columnLevels),
            .init(resource: .logicalCells, phase: .plan, limit: maxLogicalCells, minimum: measures),
        ]
        return budgets.first { $0.minimum > $0.limit }
    }

    struct Path {
        let key: String
        let members: [PivotResult.Member]

        var level: Int { members.count }

        static let root = Self(key: DiscoveredDatasetID.encode("[]"), members: [])

        init(members: [PivotResult.Member], encoder: JSONEncoder) throws {
            let identifiers = members.map { [$0.fieldId, $0.memberId] }
            let encoded = try encoder.encode(identifiers)
            self.init(key: DiscoveredDatasetID.encode(String(decoding: encoded, as: UTF8.self)), members: members)
        }

        private init(key: String, members: [PivotResult.Member]) {
            self.key = key
            self.members = members
        }
    }

    private struct AxisPaths {
        let all: [Path]
        let detail: [Path]
        let indices: [String: Int]

        init(all: [Path], detail: [Path]) {
            self.all = Self.unique([.root] + all)
            self.detail = Self.unique(detail)
            indices = Dictionary(uniqueKeysWithValues: self.detail.enumerated().map { ($0.element.key, $0.offset) })
        }

        var hierarchy: [PivotResult.Hierarchy.Path] {
            all.map { .init(key: $0.key, level: $0.level, members: $0.members, detailIndex: indices[$0.key]) }
        }

        func widestField(in dimensions: [String]) -> String? {
            let counts = Dictionary(grouping: all, by: \.level).mapValues(\.count)
            func growth(at index: Int) -> Int { (counts[index + 1] ?? 0) - (counts[index] ?? 0) }
            return dimensions.indices.max { growth(at: $0) < growth(at: $1) }.map { dimensions[$0] }
        }

        private static func unique(_ paths: [Path]) -> [Path] {
            let byKey = Dictionary(paths.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
            return byKey.values.sorted { left, right in
                if axisLess(left.members, right.members) { return true }
                if axisLess(right.members, left.members) { return false }
                return left.key < right.key
            }
        }
    }

    struct GroupKey: Hashable {
        let row: String
        let column: String
    }

    struct Group {
        let row: Path
        let column: Path
        let values: [PivotResult.Value?]

        var key: GroupKey { .init(row: row.key, column: column.key) }
    }

    static func assemble(
        details: [Group], rollups: [Group], rowFields: [String], columnFields: [String],
        metrics: [PivotResult.Measure], measureDefinitions: [MeasureDefinition],
        displayedValues: (Group) throws -> [PivotResult.Value?] = { $0.values }
    ) throws -> (result: PivotResult, counts: PivotDiagnostics.Counts) {
        let rowPaths = AxisPaths(all: details.map(\.row) + rollups.map(\.row), detail: details.map(\.row))
        let columnPaths = AxisPaths(all: details.map(\.column) + rollups.map(\.column), detail: details.map(\.column))
        for (resource, paths, dimensions) in [(PivotBudgetFailure.Resource.rowPaths, rowPaths, rowFields), (.columnPaths, columnPaths, columnFields)] {
            if paths.all.count > Self.maxAxisPaths {
                throw PivotBudgetFailure(resource: resource, phase: .result, limit: Self.maxAxisPaths,
                                         minimum: paths.all.count, fieldId: paths.widestField(in: dimensions))
            }
        }
        let cellCount = rowPaths.all.count * columnPaths.all.count * metrics.count
        guard cellCount <= Self.maxLogicalCells else {
            throw PivotBudgetFailure(resource: .logicalCells, phase: .result, limit: Self.maxLogicalCells, minimum: cellCount)
        }
        let positioned = try details.map { cell in
            guard let row = rowPaths.indices[cell.row.key], let column = columnPaths.indices[cell.column.key] else {
                throw DatasetReadFailure.invalidPlan
            }
            return PivotResult.Cell(row: row, column: column, values: try displayedValues(cell))
        }.sorted { ($0.row, $0.column) < ($1.row, $1.column) }
        var totals: [PivotResult.Total] = []
        var subtotals: [PivotResult.Hierarchy.Subtotal] = []
        for group in rollups {
            let values = try displayedValues(group)
            let rowLevel = group.row.level
            let columnLevel = group.column.level
            if (rowLevel == 0 || rowLevel == rowFields.count) && (columnLevel == 0 || columnLevel == columnFields.count) {
                let row: Int? = rowLevel == 0 ? nil : rowPaths.indices[group.row.key]
                let column: Int? = columnLevel == 0 ? nil : columnPaths.indices[group.column.key]
                guard rowLevel == 0 || row != nil, columnLevel == 0 || column != nil else { throw DatasetReadFailure.invalidPlan }
                totals.append(.init(rowLevel: rowLevel, columnLevel: columnLevel, row: row, column: column, values: values))
            } else {
                subtotals.append(.init(rowKey: group.row.key, columnKey: group.column.key,
                                       rowLevel: rowLevel, columnLevel: columnLevel, values: values))
            }
        }
        func order(_ total: PivotResult.Total) -> (Int, Int, Int, Int) {
            (-total.rowLevel, -total.columnLevel, total.row ?? -1, total.column ?? -1)
        }
        let hierarchy: PivotResult.Hierarchy? = rowFields.count > 1 || columnFields.count > 1
            ? .init(rowPaths: rowPaths.hierarchy, columnPaths: columnPaths.hierarchy, subtotals: subtotals.sorted {
                (-$0.rowLevel, -$0.columnLevel, $0.rowKey, $0.columnKey) < (-$1.rowLevel, -$1.columnLevel, $1.rowKey, $1.columnKey)
            }, measureRollups: measureDefinitions.map { measure in MeasureRollup.allCases.filter(measure.validRollups.contains) })
            : nil
        let result = PivotResult(
            rows: rowPaths.detail.map { .init(members: $0.members) },
            columns: columnPaths.detail.map { .init(members: $0.members) },
            measures: metrics,
            cells: positioned,
            totals: totals.sorted { order($0) < order($1) },
            hierarchy: hierarchy
        )
        let counts = PivotDiagnostics.Counts(groups: details.count + rollups.count, rowPaths: rowPaths.all.count,
                                           columnPaths: columnPaths.all.count, logicalCells: cellCount)
        return (result, counts)
    }

    private static func axisLess(_ lhs: [PivotResult.Member], _ rhs: [PivotResult.Member]) -> Bool {
        lhs.lexicographicallyPrecedes(rhs) {
            guard let a = $0.memberId else { return $1.memberId != nil }
            guard let b = $1.memberId else { return false }
            return a.count == b.count ? a < b : a.count < b.count
        }
    }
}

struct PivotMeasureLayout: Sendable {
    let definitions: [MeasureDefinition]
    let aggregates: [MeasureDefinition]
    private let columns: [Int]

    init(measures: [MeasureDefinition], catalog: DatasetDefinition) throws {
        definitions = measures
        var aggregates: [MeasureDefinition] = []
        var indices: [MeasureID: Int] = [:]
        columns = try measures.map { measure in
            let aggregate: MeasureDefinition
            if case .percentOfTotal(let percent) = measure.aggregation {
                guard let base = catalog.additiveBase(for: percent) else { throw DatasetReadFailure.invalidPlan }
                aggregate = base
            } else {
                aggregate = measure
            }
            if let column = indices[aggregate.id] { return column }
            let column = aggregates.count
            aggregates.append(aggregate)
            indices[aggregate.id] = column
            return column
        }
        self.aggregates = aggregates
    }

    func displayedValues(in groups: [PivotResultAssembly.Group]) throws -> (PivotResultAssembly.Group) throws -> [PivotResult.Value?] {
        guard definitions.contains(where: { $0.aggregation.kind == .percentOfTotal }) else { return { $0.values } }
        var totals: [PivotResultAssembly.GroupKey: [PivotResult.Value?]] = [:]
        for group in groups {
            guard totals.updateValue(group.values, forKey: group.key) == nil else {
                throw DatasetReadFailure.invalidPlan
            }
        }
        let root = PivotResultAssembly.Path.root.key
        return { group in
            try definitions.enumerated().map { index, measure in
                let column = columns[index]
                let numerator = group.values[column]
                guard case .percentOfTotal(let percent) = measure.aggregation else { return numerator }
                let denominatorKey: PivotResultAssembly.GroupKey
                switch percent.denominator {
                case .grandTotal: denominatorKey = .init(row: root, column: root)
                case .rowTotal: denominatorKey = .init(row: group.row.key, column: root)
                case .columnTotal: denominatorKey = .init(row: root, column: group.column.key)
                }
                guard let numerator, let denominator = totals[denominatorKey]?[column] else { return nil }
                guard let scale = measure.decimalScale else { throw DatasetReadFailure.invalidPlan }
                return try ExactRatio.divide(numerator.value, by: denominator.value, scale: scale)
                    .map { .init(type: .decimal, value: $0) }
            }
        }
    }
}
