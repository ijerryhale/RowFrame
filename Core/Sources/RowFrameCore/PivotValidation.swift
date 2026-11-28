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
    case unknownInput(InputID)
    case duplicateInput(InputID)
    case missingInput(InputID)
    case wrongValueType(ValueLocation, expected: ValueType, actual: ValueType)
    case malformedValue(ValueLocation)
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
            let values: [PivotValue]
            switch filter.predicate {
            case .equals(let value): values = [value]
            case .oneOf(let options): values = options
            }
            guard !values.isEmpty else { throw .emptyFilter(field.id) }
            for value in values {
                try value.validate(as: field.valueType, at: .filter(field.id))
            }
        }

        try dataset.validateInputs(inputs)
    }
}

extension DatasetDefinition {
    public func validateMeasure(_ measure: MeasureDefinition) throws(PivotValidationError) {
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
            try input.value.validate(as: definition.valueType, at: .input(definition.id))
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

private extension PivotValue {
    func validate(as expected: ValueType, at location: PivotValidationError.ValueLocation) throws(PivotValidationError) {
        guard type == expected else { throw .wrongValueType(location, expected: expected, actual: type) }
        guard isWellFormed else { throw .malformedValue(location) }
    }
}
