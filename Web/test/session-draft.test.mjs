import assert from "node:assert/strict";
import { test } from "node:test";
import { canRestoreDraft, readSessionDraft, sessionDraftScope, writeSessionDraft } from "../src/reports/sessionDraft.ts";
import { newDraft } from "../src/reports/state.ts";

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
  draft: {
    ...newDraft(dataset.id), rows: ["region"], measures: ["total"],
    filters: [{ fieldId: "region", operator: "equals", value: { type: "member", memberId: "9007199254740993" } }],
    inputs: [{ inputId: "year", value: { type: "integer", text: "2026" } }],
  },
};

test("a tab draft survives session rotation and is discarded for a different issuer, subject, or workspace", () => {
  const entries = new Map();
  const storage = { getItem: (key) => entries.get(key), setItem: (key, value) => entries.set(key, value),
    removeItem: (key) => entries.delete(key) };
  const scope = sessionDraftScope(session);
  writeSessionDraft(scope, report, storage);
  assert.deepEqual(readSessionDraft(sessionDraftScope({ ...session, csrfToken: "new" }), storage), report);
  assert.ok(![...entries.values()][0].includes("csrfToken"));

  for (const other of [
    { ...session, user: { ...session.user, issuer: "https://test.example.com" } },
    { ...session, user: { ...session.user, id: "peer" } },
    { ...session, workspace: { id: "test" } },
  ]) {
    writeSessionDraft(scope, report, storage);
    assert.equal(readSessionDraft(sessionDraftScope(other), storage), undefined);
    assert.equal(readSessionDraft(scope, storage), undefined);
  }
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
