//
//  MySQLDateBucket.swift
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

struct MySQLDateBucket: Sendable {
    enum SourceType: String, Codable, Sendable { case date, timestamp }
    enum Period: String, CaseIterable, Codable, Sendable {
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

    static let nullMemberID = "null"
    let sourceColumn: String
    let sourceType: SourceType
    let period: Period
    let calendar: DateBucketSettings.Calendar
    let timeZone: String?
    let fiscalYearStartMonth: Int?

    init(column: String, type: SourceType, period: Period, settings: DateBucketSettings) {
        sourceColumn = column
        sourceType = type
        self.period = period
        calendar = settings.calendar
        timeZone = type == .timestamp ? settings.timeZone : nil
        fiscalYearStartMonth = period.isFiscal ? settings.fiscalYearStartMonth : nil
    }

    var fieldID: String {
        let source = DiscoveredDatasetID.encode(sourceColumn)
        let zone = timeZone.map { "." + DiscoveredDatasetID.encode($0) } ?? ""
        let fiscal = fiscalYearStartMonth.map { "." + String($0) } ?? ""
        return "bucket.\(period.rawValue).\(source)\(zone)\(fiscal)"
    }

    var namedTimeZone: String? {
        guard let timeZone, timeZone != "UTC" else { return nil }
        return timeZone
    }

    private var anchor: Int { fiscalYearStartMonth ?? 1 }

    private var localDate: String {
        let column = MySQLCatalogView.quote(sourceColumn)
        guard sourceType == .timestamp else { return column }
        // UNIX_TIMESTAMP reads the stored instant directly for a TIMESTAMP column.
        let utc = "TIMESTAMPADD(MICROSECOND, CAST(UNIX_TIMESTAMP(\(column)) * 1000000 AS SIGNED), '1970-01-01 00:00:00.000000')"
        guard let zone = namedTimeZone else { return "DATE(\(utc))" }
        // Zone names are checked against an ASCII allowlist and Foundation before binding.
        return "DATE(CONVERT_TZ(\(utc), '+00:00', '\(zone)'))"
    }

    private var startDate: String {
        let day = localDate
        let monthStart = "DATE_SUB(\(day), INTERVAL (DAYOFMONTH(\(day)) - 1) DAY)"
        guard period.months > 1 else { return monthStart }
        let priorMonths = "MOD(MONTH(\(day)) - \(anchor) + 12, \(period.months))"
        return "DATE_SUB(\(monthStart), INTERVAL \(priorMonths) MONTH)"
    }

    var keySQL: String {
        // The empty SQL key sorts first and is distinct from a rolled-up SQL NULL.
        "COALESCE(CAST(\(startDate) AS CHAR CHARACTER SET utf8mb4), '')"
    }

    var labelSQL: String {
        let day = localDate
        let year = "DATE_FORMAT(\(day), '%Y')"
        let fiscalYear = "CONCAT('FY', (YEAR(\(day)) + IF(\(anchor) > 1 AND MONTH(\(day)) >= \(anchor), 1, 0)))"
        let fiscalMonth = "MOD(MONTH(\(day)) - \(anchor) + 12, 12)"
        let label: String
        switch period {
        case .month: label = "DATE_FORMAT(\(day), '%Y-%m')"
        case .quarter: label = "CONCAT(\(year), ' Q', QUARTER(\(day)))"
        case .year: label = year
        case .fiscalMonth: label = "CONCAT(\(fiscalYear), ' M', LPAD(\(fiscalMonth) + 1, 2, '0'))"
        case .fiscalQuarter: label = "CONCAT(\(fiscalYear), ' Q', (\(fiscalMonth) DIV 3) + 1)"
        case .fiscalYear: label = fiscalYear
        }
        return "CASE WHEN \(startDate) IS NULL THEN 'NULL' ELSE \(label) END"
    }

    func sqlKey(for memberID: String) -> String? {
        if memberID == Self.nullMemberID { return "" }
        let bytes = Array(memberID.utf8)
        guard bytes.count == 10, bytes[4] == 45, bytes[7] == 45, bytes.suffix(2).elementsEqual([48, 49]),
              bytes.prefix(4).allSatisfy({ (48...57).contains($0) }), !bytes.prefix(4).allSatisfy({ $0 == 48 }),
              let month = Int(String(decoding: bytes[5...6], as: UTF8.self)), (1...12).contains(month),
              bytes[5...6].allSatisfy({ (48...57).contains($0) }),
              (month - anchor + 12).isMultiple(of: period.months) else { return nil }
        return memberID
    }
}
