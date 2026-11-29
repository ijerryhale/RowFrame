//
//  selections.test.mjs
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
import { inputOperandCount, reversedRange, scalarValue, selectionControlId } from "../src/reports/selections.ts";

test("selection controls validate dates and keep exact text and numeric values", () => {
  assert.deepEqual(scalarValue("text", ""), { type: "text", text: "" });
  assert.deepEqual(scalarValue("boolean", "false"), { type: "boolean", selected: false });
  assert.deepEqual(scalarValue("decimal", "12345678901234567890.05"), { type: "decimal", text: "12345678901234567890.05" });
  assert.deepEqual(scalarValue("date", "2024-02-29"), { type: "date", text: "2024-02-29" });
  for (const [type, text] of [["integer", "2.5"], ["decimal", "2e7"], ["date", "2025-02-29"], ["date", "0000-01-01"]]) {
    assert.equal(typeof scalarValue(type, text), "string");
  }
  assert.equal(reversedRange("decimal", "12345678901234567890.05", "12345678901234567890.04"), true);
  assert.equal(reversedRange("decimal", "-12345678901234567890.05", "-12345678901234567890.04"), false);
  assert.equal(reversedRange("decimal", "-0.00", "0"), false);
  assert.equal(reversedRange("date", "2024-02-29", "2024-02-28"), true);
});

test("validation paths resolve to the applied selection in the current draft", () => {
  const range = { inputId: "booked-on", lower: { type: "date", text: "2024-01-01" }, upper: { type: "date", text: "2024-01-02" } };
  const draft = { inputs: [range], filters: [{ fieldId: "note", operator: "isBlank" }] };
  assert.equal(inputOperandCount(range), 2);
  assert.equal(selectionControlId("/inputs/0/value", draft), "report-input-booked-on");
  assert.equal(selectionControlId("/filters/0/operator", draft), "report-filter-0");
  assert.equal(selectionControlId("/filters", draft), "report-filters");
  assert.equal(selectionControlId("/filters/1", draft), undefined);
  assert.equal(selectionControlId("/rows/0", draft), undefined);
});
