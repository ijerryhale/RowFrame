//
//  report-fixture.mjs
//  RowFrame
//
//  Copyright (c) 2026 Jerry Hale.
//
//  This file is part of RowFrame and is licensed under the GNU Affero
//  General Public License, version 3 only. See LICENSE for the full text.
//
//  SPDX-License-Identifier: AGPL-3.0-only
//

export const defaultReportLayout = {
  levels: [], showRowTotals: true, showColumnTotals: true, showGrandTotal: true,
};

export function savedDefinition(pivot, display = {}) {
  return {
    formatVersion: 2,
    pivot,
    display: { memberLabels: "both", measureAxis: "columns", excludeZeros: false, ...display },
    layout: defaultReportLayout,
  };
}
