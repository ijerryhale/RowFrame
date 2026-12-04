//
//  ExactRatio.swift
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

enum ExactRatio {
    private struct DecimalDigits {
        let digits: [Int]
        let scale: Int
        let negative: Bool

        init(_ text: String) throws {
            negative = text.first == "-"
            let unsigned = negative ? text.utf8.dropFirst() : text.utf8[...]
            let parts = unsigned.split(separator: 46, omittingEmptySubsequences: false)
            guard (1...2).contains(parts.count),
                  parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy { (48...57).contains($0) } }) else {
                throw DatasetReadFailure.invalidPlan
            }
            scale = parts.count == 2 ? parts[1].count : 0
            let decimalBytes = parts.joined()
            let significantBytes = decimalBytes.drop(while: { $0 == 48 })
            digits = significantBytes.map { Int($0) - 48 }
        }
    }

    static func divide(_ numerator: String, by denominator: String, scale: Int,
                       rounding: WeightedRatio.Rounding = .halfAwayFromZero,
                       zeroDenominator: WeightedRatio.ZeroDenominator = .null) throws -> String? {
        let top = try DecimalDigits(numerator)
        let bottom = try DecimalDigits(denominator)
        switch zeroDenominator {
        case .null:
            guard !bottom.digits.isEmpty else { return nil }
        }

        // Generate the output digits and one extra rounding digit using integer long division.
        let shift = scale + 1 + bottom.scale - top.scale
        let dividend = top.digits + Array(repeating: 0, count: max(shift, 0))
        let divisor = bottom.digits + Array(repeating: 0, count: max(-shift, 0))
        let multiples = (0...9).map { multiply(divisor, by: $0) }
        var remainder: [Int] = []
        var quotient: [Int] = []
        for digit in dividend {
            if digit != 0 || !remainder.isEmpty { remainder.append(digit) }
            let next = multiples.lastIndex { multiple in
                remainder.count > multiple.count ||
                    (remainder.count == multiple.count && !remainder.lexicographicallyPrecedes(multiple))
            } ?? 0
            quotient.append(next)
            if next != 0 { subtract(multiples[next], from: &remainder) }
        }

        switch rounding {
        case .halfAwayFromZero:
            if (quotient.popLast() ?? 0) >= 5 {
                var index = quotient.endIndex
                while index > 0 && quotient[index - 1] == 9 {
                    index -= 1
                    quotient[index] = 0
                }
                if index == 0 { quotient.insert(1, at: 0) }
                else { quotient[index - 1] += 1 }
            }
        }

        let significant = quotient.drop(while: { $0 == 0 })
        let sign = !significant.isEmpty && top.negative != bottom.negative ? "-" : ""
        let digits = String(repeating: "0", count: max(0, scale + 1 - significant.count)) +
            String(decoding: significant.map { UInt8($0 + 48) }, as: UTF8.self)
        if scale == 0 { return sign + digits }
        return sign + digits.dropLast(scale) + "." + digits.suffix(scale)
    }

    private static func multiply(_ digits: [Int], by digit: Int) -> [Int] {
        guard digit != 0 else { return [] }
        var result = digits
        var carry = 0
        for index in result.indices.reversed() {
            let product = result[index] * digit + carry
            result[index] = product % 10
            carry = product / 10
        }
        if carry != 0 { result.insert(carry, at: 0) }
        return result
    }

    private static func subtract(_ subtrahend: [Int], from digits: inout [Int]) {
        let offset = digits.count - subtrahend.count
        var borrow = 0
        for index in digits.indices.reversed() {
            let subtrahendDigit = index >= offset ? subtrahend[index - offset] : 0
            let difference = digits[index] - subtrahendDigit - borrow
            borrow = difference < 0 ? 1 : 0
            digits[index] = difference + borrow * 10
        }
        digits.removeFirst(digits.prefix(while: { $0 == 0 }).count)
    }
}
