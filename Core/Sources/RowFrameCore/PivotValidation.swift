//
//  PivotValidation.swift
//  RowFrame
//
//  Copyright (c) 2026 Jerry Hale.
//
//  This file is part of RowFrame and is licensed under the GNU Affero
//  General Public License, version 3 only. See LICENSE for the full text.
//
//  SPDX-License-Identifier: AGPL-3.0-only
//

public enum PivotValidationError: Error, Equatable, Sendable {
    public enum ValueLocation: Equatable, Sendable {
        case filter(FieldID)
        case input(InputID)
    }

    case wrongDataset(DatasetID)
    case unknownField(FieldID)
    case invalidPlacement(FieldID, FieldPlacement)
    case duplicateAxisField(FieldID)
    case noMeasures
    case unknownMeasure(MeasureID)
    case duplicateMeasure(MeasureID)
    case unsupportedAggregation(MeasureID, FieldID)
    case invalidMeasureDefinition(MeasureID)
    case emptyFilter(FieldID)
    case unsupportedFilterOperator(FieldID, PivotFilter.Operator)
    case unknownInput(InputID)
    case duplicateInput(InputID)
    case missingInput(InputID)
    case invalidInputSelection(InputID)
    case wrongValueType(ValueLocation, expected: ValueType, actual: ValueType)
    case malformedValue(ValueLocation)
    case reversedRange(ValueLocation)
}

extension PivotDefinition {
    public func validate(against dataset: DatasetDefinition) throws(PivotValidationError) {
        guard datasetID == dataset.id else { throw .wrongDataset(datasetID) }
        var axisFields: Set<FieldID> = []
        for (placement, fields) in [(FieldPlacement.rows, rows), (.columns, columns)] {
            for id in fields {
                try dataset.field(id, for: placement)
                guard axisFields.insert(id).inserted else { throw .duplicateAxisField(id) }
            }
        }

        guard !measures.isEmpty else { throw .noMeasures }
        var selectedMeasures: Set<MeasureID> = []
        for id in measures {
            guard let measure = dataset.measures.first(where: { $0.id == id }) else { throw .unknownMeasure(id) }
            guard selectedMeasures.insert(id).inserted else { throw .duplicateMeasure(id) }
            try dataset.validateMeasure(measure)
        }

        for filter in filters {
            let field = try dataset.field(filter.fieldID, for: .filters)
            guard field.filterOperators.contains(filter.predicate.operation) else {
                throw .unsupportedFilterOperator(field.id, filter.predicate.operation)
            }
            if case .oneOf(let values) = filter.predicate, values.isEmpty { throw .emptyFilter(field.id) }
            try filter.predicate.validateOperands(as: field.valueType, at: .filter(field.id))
        }

        try dataset.validateInputs(inputs)
    }
}

extension DatasetDefinition {
    public func additiveBase(for percent: PercentOfTotal) -> MeasureDefinition? {
        guard let base = measures.first(where: { $0.id == percent.baseMeasureID }),
              base.aggregation.kind == .sum || base.aggregation.kind == .rowCount else { return nil }
        return base
    }

    public func validateMeasure(_ measure: MeasureDefinition) throws(PivotValidationError) {
        if case .percentOfTotal(let percent) = measure.aggregation {
            guard let base = additiveBase(for: percent), measure.format == .percentage, measure.unit == "%",
                  let scale = measure.decimalScale, (0...30).contains(scale),
                  base.currency != .unresolved, measure.currency == base.currency,
                  measure.validRollups == base.validRollups else { throw .invalidMeasureDefinition(measure.id) }
            try validateMeasure(base)
            return
        }
        var operands: [ValueType] = []
        for source in measure.aggregation.fieldIDs {
            let field = try self.field(source)
            if measure.aggregation.kind.isNumericAggregate, field.valueType != .integer && field.valueType != .decimal {
                throw .unsupportedAggregation(measure.id, source)
            }
            operands.append(field.valueType)
        }

        let result = measure.aggregation.resultType(operand: operands.first)
        if let scale = measure.decimalScale, !(0...30).contains(scale) || result != .decimal {
            throw .invalidMeasureDefinition(measure.id)
        }
        let isRatio = measure.aggregation.kind == .weightedRatio
        if isRatio {
            guard measure.decimalScale != nil, measure.currency != .unresolved,
                  (measure.format == .percentage && measure.unit == "%") ||
                  (measure.format == .rate && !measure.unit.isEmpty && measure.unit != "%") else {
                throw .invalidMeasureDefinition(measure.id)
            }
        } else if (measure.format == .currency) != (measure.currency != nil) {
            throw .invalidMeasureDefinition(measure.id)
        }
        switch measure.currency {
        case .scoped(let field):
            guard measure.aggregation.kind.isNumericAggregate, try self.field(field).valueType == .text else {
                throw .invalidMeasureDefinition(measure.id)
            }
        case .fixed(let code):
            guard measure.aggregation.kind.isNumericAggregate, MeasureCurrency.isCode(code) else {
                throw .invalidMeasureDefinition(measure.id)
            }
        case .unresolved:
            guard measure.aggregation.kind.isNumericAggregate else { throw .invalidMeasureDefinition(measure.id) }
        case nil:
            guard isRatio || measure.format.rawValue == result.rawValue else { throw .invalidMeasureDefinition(measure.id) }
        }
    }

    public func validateInputs(_ values: [PivotInput]) throws(PivotValidationError) {
        var providedInputs: Set<InputID> = []
        for input in values {
            guard let definition = inputs.first(where: { $0.id == input.inputID }) else {
                throw .unknownInput(input.inputID)
            }
            guard providedInputs.insert(input.inputID).inserted else { throw .duplicateInput(input.inputID) }
            switch (definition.kind, input.selection) {
            case (.scalar, .scalar):
                break
            case (.members, .scalar) where definition.valueType == .member:
                break
            case (.members, .members(let ids)) where definition.valueType == .member && !ids.isEmpty:
                break
            case (.range, .range) where definition.valueType.isOrdered:
                break
            default:
                throw .invalidInputSelection(definition.id)
            }
            try input.selection.predicate.validateOperands(as: definition.valueType, at: .input(definition.id))
        }
        for input in inputs where input.isRequired && !providedInputs.contains(input.id) {
            throw .missingInput(input.id)
        }
    }
}

private extension DatasetDefinition {
    @discardableResult
    func field(_ id: FieldID, for placement: FieldPlacement? = nil) throws(PivotValidationError) -> FieldDefinition {
        guard let field = fields.first(where: { $0.id == id }) else { throw .unknownField(id) }
        if let placement, !field.allowedPlacements.contains(placement) {
            throw .invalidPlacement(id, placement)
        }
        return field
    }
}

private extension PivotFilter.Predicate {
    func validateOperands(as type: ValueType, at location: PivotValidationError.ValueLocation) throws(PivotValidationError) {
        for value in operands { try value.validate(as: type, at: location) }
        if case .between(let lower, let upper) = self, upper.isLower(than: lower) {
            throw .reversedRange(location)
        }
    }
}

private extension PivotValue {
    func validate(as expected: ValueType, at location: PivotValidationError.ValueLocation) throws(PivotValidationError) {
        guard type == expected else { throw .wrongValueType(location, expected: expected, actual: type) }
        guard isWellFormed else { throw .malformedValue(location) }
    }

    func isLower(than other: PivotValue) -> Bool {
        switch (self, other) {
        case (.date(let left), .date(let right)): left < right
        case (.integer(let left), .integer(let right)), (.decimal(let left), .decimal(let right)):
            ExactNumber(left) < ExactNumber(right)
        default: false
        }
    }
}

private struct ExactNumber: Comparable {
    let negative: Bool
    let whole: Substring
    let fraction: Substring

    init(_ value: String) {
        let magnitude = value.first == "-" ? value.dropFirst() : value[...]
        let parts = magnitude.split(separator: ".", maxSplits: 1)
        whole = parts[0].drop(while: { $0 == "0" })
        let digits = parts.count == 2 ? parts[1] : ""
        fraction = digits.lastIndex(where: { $0 != "0" }).map { digits[...$0] } ?? ""
        negative = value.first == "-" && !(whole.isEmpty && fraction.isEmpty)
    }

    static func < (left: Self, right: Self) -> Bool {
        if left.negative != right.negative { return left.negative }
        let lhs = (left.whole.count, left.whole, left.fraction)
        let rhs = (right.whole.count, right.whole, right.fraction)
        return left.negative ? rhs < lhs : lhs < rhs
    }
}
