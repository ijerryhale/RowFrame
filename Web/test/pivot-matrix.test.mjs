//
//  pivot-matrix.test.mjs
//  RowFrame
//
//  Copyright (c) 2026 Jerry Hale.
//
//  This file is part of RowFrame and is licensed under the GNU Affero
//  General Public License, version 3 only. See LICENSE for the full text.
//
//  SPDX-License-Identifier: AGPL-3.0-only
//

import assert from "node:assert/strict";
import { test } from "node:test";
import { buildPivotGrid, newGridLayout, visibleAxis } from "../src/reports/pivotGrid.ts";
import { buildPivotMatrix, cellRange, selectionTSV } from "../src/reports/pivotMatrix.ts";

const member = (fieldId, memberId) => ({ fieldId, memberId, label: memberId });
const tuple = (...members) => ({ members });
const decimal = (value) => ({ type: "decimal", value });
const count = (value) => ({ type: "integer", value });
const grid = buildPivotGrid({
  rows: [tuple(member("region", "East"), member("store", "East 1")), tuple(member("region", "West"), member("store", "West 1"))],
  columns: [tuple(member("quarter", "Q1")), tuple(member("quarter", "Q2"))],
  measures: [
    { id: "sales", label: "Sales", valueType: "decimal" },
    { id: "orders", label: "Orders", valueType: "integer" },
  ],
  cells: [
    { row: 0, column: 0, values: [decimal("9007199254740993.010"), count("2")] },
    { row: 1, column: 1, values: [null, count("0")] },
  ],
  totals: [{ rowLevel: 0, columnLevel: 0, values: [decimal("9007199254740993.010"), null] }],
  hierarchy: {
    rowPaths: [
      { key: "root", level: 0, members: [] },
      { key: "east", level: 1, members: [member("region", "East")] },
      { key: "east-1", level: 2, members: [member("region", "East"), member("store", "East 1")], detailIndex: 0 },
      { key: "west", level: 1, members: [member("region", "West")] },
      { key: "west-1", level: 2, members: [member("region", "West"), member("store", "West 1")], detailIndex: 1 },
    ],
    columnPaths: [
      { key: "root", level: 0, members: [] },
      { key: "q1", level: 1, members: [member("quarter", "Q1")], detailIndex: 0 },
      { key: "q2", level: 1, members: [member("quarter", "Q2")], detailIndex: 1 },
    ],
    subtotals: [{ rowKey: "east", rowLevel: 1, columnKey: "q1", columnLevel: 1, values: [decimal("9007199254740993.010"), null] }],
    measureRollups: [["rowTotal", "columnTotal", "grandTotal"], ["rowTotal"]],
  },
}, 2, 1);

function matrix(layout, measuresOnRows = false) {
  return buildPivotMatrix(grid, visibleAxis(grid, "rows", layout, false),
    visibleAxis(grid, "columns", layout, false), layout, measuresOnRows);
}

test("selection addresses follow path and measure identities through collapse and placement", () => {
  const layout = newGridLayout();
  const first = { rowKey: "east-1", columnKey: "q1", measureId: "sales" };
  const second = { ...first, measureId: "orders" };
  const original = matrix(layout);
  assert.deepEqual(original.resolve(first), { row: 1, column: 0 });
  assert.deepEqual(original.resolve(second), { row: 1, column: 1 });

  const collapsed = matrix({ ...layout, rows: { ...layout.rows, collapsed: new Set(["east"]) } });
  const ancestor = collapsed.resolve(first);
  assert.deepEqual(collapsed.cellAt(ancestor), { ...first, rowKey: "east", measure: 0 });

  const transposed = matrix(layout, true);
  assert.deepEqual(transposed.resolve(first), { row: 2, column: 0 });
  assert.deepEqual(transposed.resolve(second), { row: 3, column: 0 });
  assert.equal(selectionTSV(transposed, cellRange(transposed.resolve(first), transposed.resolve(second))),
    "9007199254740993.010\n2");
});

test("TSV uses model values, keeps placeholders distinct, and skips header-only rows", () => {
  const layout = newGridLayout();
  const visible = matrix(layout);
  const block = cellRange({ row: 2, column: 3 }, { row: 0, column: 0 });
  assert.equal(selectionTSV(visible, block),
    "9007199254740993.010\tN/A\t\t\n9007199254740993.010\t2\t\t\n\t\t\t");

  const noSubtotals = matrix({
    ...layout,
    rows: { ...layout.rows, levels: new Map([["region", { direction: "asc", subtotal: false }]]) },
  });
  assert.equal(selectionTSV(noSubtotals, { top: 0, bottom: 3, left: 0, right: 3 }),
    "9007199254740993.010\t2\t\t\n\t\tNULL\t0");
});

test("grid keeps missing intersections, zero, NULL and unsupported rollups distinct on both measure axes", () => {
  const layout = newGridLayout();
  for (const measuresOnRows of [false, true]) {
    const visible = matrix(layout, measuresOnRows);
    const value = (rowKey, columnKey, measureId) => visible.valueAt(visible.resolve({ rowKey, columnKey, measureId }));

    assert.deepEqual(value("east-1", "q2", "sales"), { kind: "missing" });
    assert.deepEqual(value("west-1", "q2", "orders"), { kind: "number", exact: "0" });
    assert.deepEqual(value("west-1", "q2", "sales"), { kind: "null" });
    assert.deepEqual(value("east", "q1", "orders"), { kind: "unsupported" });
    assert.deepEqual(value("east", "q2", "orders"), { kind: "missing" });
  }
});
