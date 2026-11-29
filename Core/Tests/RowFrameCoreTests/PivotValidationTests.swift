//
//  PivotValidationTests.swift
//  RowFrame
//
//  Copyright (c) 2026 Jerry Hale.
//
//  This file is part of RowFrame and is licensed under the GNU Affero
//  General Public License, version 3 only. See LICENSE for the full text.
//
//  SPDX-License-Identifier: AGPL-3.0-only
//

import RowFrameCore
import Testing

struct PivotValidationTests {
    @Test func nestedGroupingsRequireTheApplicableRollups() {
        let expected: [[Set<MeasureRollup>]] = [
            [[.grandTotal], [.rowTotal, .columnTotal], [.columnTotal]],
            [[.rowTotal, .columnTotal], [.rowTotal, .columnTotal], [.columnTotal]],
            [[.rowTotal], [.rowTotal], []],
        ]
        for row in 0...2 {
            for column in 0...2 {
                #expect(MeasureRollup.required(rowLevel: row, columnLevel: column, rowDepth: 2, columnDepth: 2) == expected[row][column])
            }
        }
        #expect(MeasureRollup.required(rowLevel: 0, columnLevel: 0, rowDepth: 0, columnDepth: 0).isEmpty)
        #expect(MeasureRollup.required(rowLevel: 1, columnLevel: 0, rowDepth: 2, columnDepth: 0) == [.columnTotal])
        #expect(MeasureRollup.required(rowLevel: 0, columnLevel: 1, rowDepth: 0, columnDepth: 2) == [.rowTotal])
    }

    private let datasetID = DatasetID("order-details")
    private let customer = FieldID("customer")
    private let productLine = FieldID("product-line")
    private let amount = FieldID("line-amount")
    private let total = MeasureID("sum-line-amount")
    private let count = MeasureID("row-count")
    private let invalidSum = MeasureID("sum-customer")
    private let asOf = InputID("as-of")

    private var dataset: DatasetDefinition {
        DatasetDefinition(
            id: datasetID,
            label: "Order details",
            grain: "One row per order and product",
            fields: [
                FieldDefinition(id: customer, label: "Customer", valueType: .member, allowedPlacements: [.rows, .columns, .filters]),
                FieldDefinition(id: productLine, label: "Product line", valueType: .member, allowedPlacements: [.rows, .columns, .filters]),
                FieldDefinition(id: amount, label: "Line amount", valueType: .decimal, allowedPlacements: [.filters]),
            ],
            measures: [
                MeasureDefinition(id: total, label: "Line amount", aggregation: .sum(amount),
                                  format: .decimal, unit: "currency", validRollups: [.rowTotal, .columnTotal, .grandTotal]),
                MeasureDefinition(id: count, label: "Row count", aggregation: .rowCount,
                                  format: .integer, unit: "rows", validRollups: [.rowTotal, .columnTotal, .grandTotal]),
                MeasureDefinition(id: invalidSum, label: "Invalid sum", aggregation: .sum(customer),
                                  format: .decimal, unit: "currency", validRollups: []),
            ],
            inputs: [InputDefinition(id: asOf, label: "As of", valueType: .date, isRequired: true)]
        )
    }

    @Test func acceptsOrderedAxesAndExactValues() throws {
        let definition = PivotDefinition(
            datasetID: datasetID,
            rows: [customer],
            columns: [productLine],
            measures: [total, count],
            filters: [
                PivotFilter(fieldID: customer, predicate: .oneOf([.member(MemberID("9007199254740993"))])),
                PivotFilter(fieldID: amount, predicate: .equals(.decimal("12345678901234567890.30"))),
            ],
            inputs: [PivotInput(inputID: asOf, value: .date("2024-02-29"))]
        )
        try definition.validate(against: dataset)
        #expect(definition.rows == [customer])
        #expect(definition.columns == [productLine])
        #expect(definition.measures == [total, count])
    }

    @Test func rejectsInvalidAxisPlacement() {
        let definition = PivotDefinition(datasetID: datasetID, rows: [amount], columns: [], measures: [total])
        #expect(throws: PivotValidationError.invalidPlacement(amount, .rows)) {
            try definition.validate(against: dataset)
        }
    }

    @Test func rejectsUnknownFieldAndDuplicatePlacement() {
        let unknown = FieldID("outside-catalog")
        let unknownField = PivotDefinition(datasetID: datasetID, rows: [unknown], columns: [], measures: [total])
        let duplicate = PivotDefinition(datasetID: datasetID, rows: [customer], columns: [customer], measures: [total])
        #expect(throws: PivotValidationError.unknownField(unknown)) {
            try unknownField.validate(against: dataset)
        }
        #expect(throws: PivotValidationError.duplicateAxisField(customer)) {
            try duplicate.validate(against: dataset)
        }
    }

    @Test func rejectsWrongFilterValueType() {
        let definition = PivotDefinition(
            datasetID: datasetID,
            rows: [],
            columns: [],
            measures: [total],
            filters: [PivotFilter(fieldID: amount, predicate: .oneOf([.decimal("0.30"), .text("0.30")]))]
        )
        #expect(throws: PivotValidationError.wrongValueType(.filter(amount), expected: .decimal, actual: .text)) {
            try definition.validate(against: dataset)
        }
    }

    @Test func rejectsMalformedDecimalAndEmptyFilter() {
        let malformed = PivotDefinition(
            datasetID: datasetID, rows: [], columns: [], measures: [total],
            filters: [PivotFilter(fieldID: amount, predicate: .equals(.decimal("3e-1")))]
        )
        let emptyList = PivotDefinition(
            datasetID: datasetID, rows: [], columns: [], measures: [total],
            filters: [PivotFilter(fieldID: customer, predicate: .oneOf([]))]
        )
        #expect(throws: PivotValidationError.malformedValue(.filter(amount))) {
            try malformed.validate(against: dataset)
        }
        #expect(throws: PivotValidationError.emptyFilter(customer)) {
            try emptyList.validate(against: dataset)
        }
    }

    @Test func validatesExactRangeOrderAndFilterOperators() throws {
        func check(_ field: FieldID, _ predicate: PivotFilter.Predicate) throws {
            try PivotDefinition(datasetID: datasetID, rows: [], columns: [], measures: [count],
                filters: [.init(fieldID: field, predicate: predicate)], inputs: [.init(inputID: asOf, value: .date("2024-02-29"))])
                .validate(against: dataset)
        }
        try check(amount, .between(lower: .decimal("-012345678901234567890.02"), upper: .decimal("-12345678901234567890.0100")))
        try check(amount, .between(lower: .decimal("-0.000"), upper: .decimal("0.0")))
        try check(customer, .isNull)
        #expect(throws: PivotValidationError.reversedRange(.filter(amount))) {
            try check(amount, .between(lower: .decimal("12345678901234567890.02"), upper: .decimal("12345678901234567890.01")))
        }
        #expect(throws: PivotValidationError.unsupportedFilterOperator(customer, .greaterThan)) {
            try check(customer, .compare(.greaterThan, .member(MemberID("2"))))
        }
        #expect(throws: PivotValidationError.unsupportedFilterOperator(amount, .isBlank)) { try check(amount, .isBlank) }
    }

    @Test func validatesRangeAndMemberInputSelections() throws {
        let locations = InputID("locations")
        let withSelections = DatasetDefinition(id: datasetID, label: "Orders", grain: "One row per order", fields: [], measures: [], inputs: [
            .init(id: asOf, label: "Dates", valueType: .date, isRequired: true, kind: .range),
            .init(id: locations, label: "Locations", valueType: .member, isRequired: false, kind: .members),
        ])
        let range = PivotInput(inputID: asOf, selection: .range(lower: .date("2024-02-29"), upper: .date("2024-03-01")))
        try withSelections.validateInputs([range, .init(inputID: locations, selection: .members([MemberID("1"), MemberID("2")]))])
        try withSelections.validateInputs([range, .init(inputID: locations, value: .member(MemberID("1")))])
        #expect(throws: PivotValidationError.reversedRange(.input(asOf))) {
            try withSelections.validateInputs([.init(inputID: asOf, selection: .range(lower: .date("2024-03-01"), upper: .date("2024-02-29")))])
        }
        #expect(throws: PivotValidationError.invalidInputSelection(locations)) {
            try withSelections.validateInputs([range, .init(inputID: locations, selection: .members([]))])
        }
        #expect(throws: PivotValidationError.invalidInputSelection(asOf)) {
            try withSelections.validateInputs([.init(inputID: asOf, value: .date("2024-02-29"))])
        }
    }

    @Test func rejectsSumOfNonnumericField() {
        let definition = PivotDefinition(datasetID: datasetID, rows: [], columns: [], measures: [invalidSum])
        #expect(throws: PivotValidationError.unsupportedAggregation(invalidSum, customer)) {
            try definition.validate(against: dataset)
        }
    }

    @Test func validatesTypedAggregationsAndCurrencyBindings() throws {
        let measureID = MeasureID("test-measure")
        let rollups: Set<MeasureRollup> = [.rowTotal, .columnTotal, .grandTotal]
        let distinct = MeasureDefinition(id: measureID, label: "Customers", aggregation: .distinctCount(customer),
                                         format: .integer, unit: "members", validRollups: rollups)
        try dataset.validateMeasure(distinct)
        #expect(distinct.aggregation.resultType(operand: .member) == .integer)
        let average = MeasureDefinition(id: measureID, label: "Average", aggregation: .average(customer),
                                        format: .decimal, unit: "amount", validRollups: rollups, decimalScale: 6)
        #expect(throws: PivotValidationError.unsupportedAggregation(measureID, customer)) {
            try dataset.validateMeasure(average)
        }
        let invalidCurrency = MeasureDefinition(id: measureID, label: "Minimum", aggregation: .min(amount),
                                                format: .currency, unit: "currency", validRollups: rollups,
                                                decimalScale: 2, currency: .scoped(customer))
        #expect(throws: PivotValidationError.invalidMeasureDefinition(measureID)) {
            try dataset.validateMeasure(invalidCurrency)
        }
    }

    @Test func validatesRequiredInputAndDate() {
        let missing = PivotDefinition(datasetID: datasetID, rows: [], columns: [], measures: [count])
        let invalidDate = PivotDefinition(
            datasetID: datasetID, rows: [], columns: [], measures: [count],
            inputs: [PivotInput(inputID: asOf, value: .date("2026-02-29"))]
        )
        #expect(throws: PivotValidationError.missingInput(asOf)) {
            try missing.validate(against: dataset)
        }
        #expect(throws: PivotValidationError.malformedValue(.input(asOf))) {
            try invalidDate.validate(against: dataset)
        }
    }

    @Test func weightedRatioRequiresBothNumericFieldsAndAnExplicitScale() throws {
        let measureID = MeasureID("ratio.example")
        func ratio(denominator: FieldID, scale: Int?) -> MeasureDefinition {
            MeasureDefinition(id: measureID, label: "Example ratio", aggregation: .weightedRatio(.init(
                numerator: amount, denominator: denominator, eligibleRows: .pairedNonNull,
                rounding: .halfAwayFromZero, zeroDenominator: .null
            )), format: .percentage, unit: "%", validRollups: [.grandTotal], decimalScale: scale)
        }
        try dataset.validateMeasure(ratio(denominator: amount, scale: 4))
        #expect(throws: PivotValidationError.unsupportedAggregation(measureID, customer)) {
            try dataset.validateMeasure(ratio(denominator: customer, scale: 4))
        }
        let foreign = FieldID("another-source")
        #expect(throws: PivotValidationError.unknownField(foreign)) {
            try dataset.validateMeasure(ratio(denominator: foreign, scale: 4))
        }
        #expect(throws: PivotValidationError.invalidMeasureDefinition(measureID)) {
            try dataset.validateMeasure(ratio(denominator: amount, scale: nil))
        }
    }

    @Test func percentOfTotalRequiresAnAuthorizedAdditiveBaseAndItsRollups() throws {
        let id = MeasureID("percent.example")
        let rollups = Set(MeasureRollup.allCases)
        func percent(_ base: MeasureID, scale: Int = 4, validRollups: Set<MeasureRollup> = rollups) -> MeasureDefinition {
            .init(id: id, label: "Example share", aggregation: .percentOfTotal(.init(baseMeasureID: base, denominator: .rowTotal)),
                  format: .percentage, unit: "%", validRollups: validRollups, decimalScale: scale)
        }
        try dataset.validateMeasure(percent(total))
        try dataset.validateMeasure(percent(count))
        for invalid in [percent(id), percent(MeasureID("hidden")), percent(total, scale: 31), percent(count, validRollups: [])] {
            #expect(throws: PivotValidationError.invalidMeasureDefinition(id)) { try dataset.validateMeasure(invalid) }
        }
        #expect(throws: PivotValidationError.unsupportedAggregation(invalidSum, customer)) {
            try dataset.validateMeasure(percent(invalidSum, validRollups: []))
        }
    }
}
