//
//  session-draft.test.mjs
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
import { canRestoreDraft, readSessionDrafts, sessionDraftScope, writeSessionDrafts } from "../src/reports/sessionDraft.ts";
import { defaultReportLayout, newDraft, reportDefinition, restoreDraft } from "../src/reports/state.ts";

const session = {
  status: "signedIn", csrfToken: "old",
  user: { issuer: "https://development.example.com", id: "analyst" }, workspace: { id: "development" },
};
const dataset = {
  id: "orders",
  fields: [
    { id: "region", valueType: "member", allowedPlacements: ["rows", "columns", "filters"] },
    { id: "revenue", valueType: "decimal", allowedPlacements: ["filters"] },
  ],
  measures: [{ id: "total", fieldId: "revenue", aggregation: "sum" }],
  inputs: [{ id: "year", valueType: "integer" }],
};
const report = {
  name: "Unsaved orders", savedId: "existing-report",
  savedUpdatedAt: "2026-11-28T13:12:11.123456Z",
  draft: {
    ...newDraft(dataset.id), rows: ["region"], measures: ["total"],
    layout: { ...defaultReportLayout, showGrandTotal: false },
    filters: [{ fieldId: "region", operator: "equals", value: { type: "member", memberId: "9007199254740993" } }],
    inputs: [{ inputId: "year", value: { type: "integer", text: "2026" } }],
  },
};

test("independent tab drafts survive session rotation with their selection and are discarded when the scope changes", () => {
  const entries = new Map();
  const storage = { getItem: (key) => entries.get(key), setItem: (key, value) => entries.set(key, value),
    removeItem: (key) => entries.delete(key) };
  const scope = sessionDraftScope(session);
  const drafts = [report, { name: "Unsaved events", savedId: undefined, draft: newDraft("events") }];
  writeSessionDrafts(scope, drafts, 1, storage);
  assert.deepEqual(readSessionDrafts(sessionDraftScope({ ...session, csrfToken: "new" }), storage), { drafts, active: 1 });
  assert.ok(![...entries.values()][0].includes("csrfToken"));

  for (const other of [
    { ...session, user: { ...session.user, issuer: "https://test.example.com" } },
    { ...session, user: { ...session.user, id: "peer" } },
    { ...session, workspace: { id: "test" } },
  ]) {
    writeSessionDrafts(scope, drafts, 1, storage);
    assert.equal(readSessionDrafts(sessionDraftScope(other), storage), undefined);
    assert.equal(readSessionDrafts(scope, storage), undefined);
  }

  storage.setItem("rowframe:unsaved-report:v1", JSON.stringify({ scope, ...report }));
  assert.deepEqual(readSessionDrafts(scope, storage), { drafts: [report], active: -1 });
});

test("recovery checks access to fields, measure sources, filter placements, and inputs", () => {
  assert.equal(canRestoreDraft(report.draft, dataset), true);
  assert.equal(canRestoreDraft(newDraft(dataset.id), dataset), true);
  assert.equal(canRestoreDraft(report.draft, { ...dataset, id: "other" }), false);
  assert.equal(canRestoreDraft(report.draft, { ...dataset, fields: dataset.fields.slice(0, 1) }), false);
  assert.equal(canRestoreDraft(report.draft, { ...dataset, inputs: [] }), false);
  assert.equal(canRestoreDraft(report.draft, { ...dataset, fields: [
    { ...dataset.fields[0], allowedPlacements: ["rows", "columns"] }, dataset.fields[1],
  ] }), false);
});

test("ratio recovery needs access to both numeric components", () => {
  const ratio = { id: "ratio.net", aggregation: "weightedRatio",
    weightedRatio: { numeratorFieldId: "revenue", denominatorFieldId: "quantity" } };
  const quantity = { id: "quantity", valueType: "integer" };
  const draft = { ...report.draft, measures: [ratio.id] };
  const available = { ...dataset, measures: [ratio], fields: [...dataset.fields, quantity] };
  assert.equal(canRestoreDraft(draft, available), true);
  assert.equal(canRestoreDraft(draft, { ...available, fields: dataset.fields }), false);
});

test("percent of total recovery needs an available additive base", () => {
  const share = { id: "percent.net", aggregation: "percentOfTotal",
    percentOfTotal: { baseMeasureId: "total", denominator: "rowTotal" } };
  const available = { ...dataset, measures: [share, ...dataset.measures] };
  const draft = { ...report.draft, measures: [share.id] };
  assert.equal(canRestoreDraft(draft, available), true);
  assert.equal(canRestoreDraft(draft, { ...available, measures: [share] }), false);
  assert.equal(canRestoreDraft(draft, { ...available, measures: [share, { ...dataset.measures[0], aggregation: "average" }] }), false);
  assert.equal(canRestoreDraft(draft, { ...available, fields: dataset.fields.slice(0, 1) }), false);
});

test("typed filter and input selections survive draft recovery and exact saved-definition round trips", () => {
  const lower = { type: "decimal", value: "12345678901234567890.01" };
  const upper = { type: "decimal", value: "12345678901234567890.05" };
  const available = { ...dataset, fields: [dataset.fields[0], { ...dataset.fields[1], filterOperators: ["between", "greaterThan"] },
    { id: "note", valueType: "text", allowedPlacements: ["filters"], filterOperators: ["isBlank", "isNull"] }],
  inputs: [{ id: "regions", valueType: "member", kind: "members" }, { id: "revenue-range", valueType: "decimal", kind: "range" }] };
  const pivot = {
    datasetId: dataset.id, rows: ["region"], columns: [], measures: ["total"], filters: [
      { fieldId: "revenue", operator: "between", lower, upper },
      { fieldId: "revenue", operator: "greaterThan", value: lower },
      { fieldId: "note", operator: "isNull" }, { fieldId: "note", operator: "isBlank" },
    ], inputs: [
      { inputId: "regions", values: ["9007199254740993", "9007199254740994"].map((value) => ({ type: "member", value })) },
      { inputId: "revenue-range", lower, upper },
    ],
  };
  const saved = { formatVersion: 2, pivot, display: report.draft.display, layout: defaultReportLayout };
  const draft = restoreDraft(saved);
  assert.equal(canRestoreDraft(draft, available), true);
  assert.deepEqual(reportDefinition(draft), saved);
  assert.equal(canRestoreDraft(draft, { ...available, inputs: available.inputs.slice(0, 1) }), false);
  assert.equal(canRestoreDraft(draft, { ...available, fields: available.fields.slice(0, 2) }), false);
});
