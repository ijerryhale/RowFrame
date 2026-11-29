//
//  PivotBudgetFailure.swift
//  RowFrame
//
//  Copyright (c) 2026 Jerry Hale.
//
//  This file is part of RowFrame and is licensed under the GNU Affero
//  General Public License, version 3 only. See LICENSE for the full text.
//
//  SPDX-License-Identifier: AGPL-3.0-only
//

struct PivotBudgetFailure: Error, Codable, Sendable {
    enum Resource: String, Codable, Sendable { case groups, rowPaths, columnPaths, logicalCells }
    enum Phase: String, Codable, Sendable { case plan, result }

    let resource: Resource
    let phase: Phase
    let limit: Int
    let minimum: Int
    var fieldId: String? = nil

    var errorBody: APIErrorBody {
        let message: String
        switch resource {
        case .groups:
            message = phase == .plan
                ? "This layout requires at least \(minimum) grouping levels. The limit is \(limit). Remove an axis field."
                : "This pivot has more than \(limit) result groups. Filter the data or remove an axis field."
        case .rowPaths:
            message = "This pivot exceeds the limit of \(limit) row paths, including subtotals and the total. Narrow the row groups."
        case .columnPaths:
            message = "This pivot exceeds the limit of \(limit) column paths, including subtotals and the total. Narrow the column groups."
        case .logicalCells:
            message = "This pivot exceeds the limit of \(limit) cells, including empty intersections, measures, and totals. Narrow an axis or remove a measure."
        }
        return .init(code: "result_too_large", message: message, budget: self)
    }
}
