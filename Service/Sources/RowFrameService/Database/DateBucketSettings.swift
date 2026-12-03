//
//  DateBucketSettings.swift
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
import Vapor

enum DateBucketSourceType: String, Codable, Sendable {
    case date, timestamp, timestamptz
}

struct DateBucketSettings: Content {
    enum Calendar: String, Codable, Sendable { case gregorian }

    let calendar: Calendar
    let timeZone: String
    let fiscalYearStartMonth: Int?

    static let standard = Self(calendar: .gregorian, timeZone: "UTC", fiscalYearStartMonth: nil)

    var isValid: Bool {
        (1...64).contains(timeZone.utf8.count) &&
            timeZone.utf8.allSatisfy {
                (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || [43, 45, 47, 95].contains($0)
            } &&
            TimeZone(identifier: timeZone) != nil &&
            (fiscalYearStartMonth.map { (1...12).contains($0) } ?? true)
    }
}

enum DateBucketPeriod: String, CaseIterable, Codable, Sendable {
    case month, quarter, year, fiscalMonth, fiscalQuarter, fiscalYear

    var months: Int {
        switch self {
        case .month, .fiscalMonth: 1
        case .quarter, .fiscalQuarter: 3
        case .year, .fiscalYear: 12
        }
    }

    var isFiscal: Bool {
        switch self {
        case .month, .quarter, .year: false
        case .fiscalMonth, .fiscalQuarter, .fiscalYear: true
        }
    }

    var label: String {
        switch self {
        case .month: "Month"
        case .quarter: "Quarter"
        case .year: "Year"
        case .fiscalMonth: "Fiscal month"
        case .fiscalQuarter: "Fiscal quarter"
        case .fiscalYear: "Fiscal year"
        }
    }
}
