//
//  PostgresDateBucket.swift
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

struct PostgresDateBucket: Sendable {
    typealias SourceType = DateBucketSourceType

    let sourceColumn: String
    let sourceType: SourceType
    let period: DateBucketPeriod
    let settings: DateBucketSettings

    private var fiscalStart: Int? { period.isFiscal ? settings.fiscalYearStartMonth : nil }
    private var anchor: Int { fiscalStart ?? 1 }
    private var timeZone: String? { sourceType == .date ? nil : settings.timeZone }

    var id: FieldID {
        let source = DiscoveredDatasetID.encode(sourceColumn)
        let zone = timeZone.map { "." + DiscoveredDatasetID.encode($0) } ?? ""
        let fiscal = fiscalStart.map { "." + String($0) } ?? ""
        return FieldID("bucket.\(period.rawValue).\(source)\(zone)\(fiscal)")
    }

    func definition(label: String) -> FieldDefinition {
        .init(id: id, label: "\(label) (\(period.label))", valueType: .member, allowedPlacements: [.rows, .columns, .filters])
    }

    func metadata(sourceField: FieldID?) -> DateBucketMetadata {
        .init(sourceColumn: sourceColumn, sourceFieldId: sourceField?.rawValue, sourceType: sourceType,
              period: period, calendar: settings.calendar, timeZone: timeZone, fiscalYearStartMonth: fiscalStart)
    }

    static func periods(for settings: DateBucketSettings) -> [DateBucketPeriod] {
        DateBucketPeriod.allCases.filter { !$0.isFiscal || settings.fiscalYearStartMonth != nil }
    }

    var key: String {
        let column = PostgresJoinedSource.quote(sourceColumn)
        // A timestamp without time zone already holds local civil time. Only instants need translation.
        let local: String
        if sourceType == .timestamptz, let timeZone {
            // DateBucketSettings validates the IANA name and restricts it to ASCII without SQL delimiters.
            local = "pg_catalog.timezone('\(timeZone)', \(column))"
        } else {
            local = column
        }
        let unit: String
        switch period.months {
        case 1: unit = "month"
        case 3: unit = "quarter"
        default: unit = "year"
        }
        let interval = "pg_catalog.make_interval(months => \(anchor - 1))"
        return """
            (CASE WHEN pg_catalog.isfinite(\(local)) THEN
                (pg_catalog.date_trunc('\(unit)', (\(local))::date::timestamp - \(interval)) + \(interval))::date
             END)
            """
    }

    func accepts(_ member: String) -> Bool {
        let parts = member.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0].utf8.count >= 4, parts[0].utf8.count <= 7, parts[1].utf8.count == 2,
              parts[0].utf8.allSatisfy({ (48...57).contains($0) }), parts[1].utf8.allSatisfy({ (48...57).contains($0) }),
              let year = Int(parts[0]), (1...294_276).contains(year),
              let month = Int(parts[1]), (1...12).contains(month), parts[2] == "01" else { return false }
        return (month - anchor + 12).isMultiple(of: period.months)
    }

    var display: String {
        let start = key
        let year = "pg_catalog.to_char(\(start), 'YYYY')"
        let month = "EXTRACT(MONTH FROM \(start))::integer"
        let fiscalYear = "(EXTRACT(YEAR FROM \(start))::integer + CASE WHEN \(anchor) > 1 AND \(month) >= \(anchor) THEN 1 ELSE 0 END)"
        let fiscalMonth = "((\(month) - \(anchor) + 12) % 12)"
        switch period {
        case .month: return "pg_catalog.to_char(\(start), 'YYYY-MM')"
        case .quarter: return "\(year) || ' Q' || EXTRACT(QUARTER FROM \(start))::integer"
        case .year: return year
        case .fiscalMonth: return "'FY' || \(fiscalYear) || ' M' || pg_catalog.lpad((\(fiscalMonth) + 1)::text, 2, '0')"
        case .fiscalQuarter: return "'FY' || \(fiscalYear) || ' Q' || (\(fiscalMonth) / 3 + 1)"
        case .fiscalYear: return "'FY' || \(fiscalYear)"
        }
    }
}
