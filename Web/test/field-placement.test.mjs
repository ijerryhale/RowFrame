import assert from "node:assert/strict";
import { test } from "node:test";
import { arrangeFields } from "../src/reports/fieldPlacement.ts";
import { newDraft, pivotDefinition } from "../src/reports/state.ts";

const catalog = {
  fields: new Map([
    ["region", { id: "region", label: "Region", allowedPlacements: ["rows", "columns", "filters"] }],
    ["channel", { id: "channel", label: "Channel", allowedPlacements: ["rows", "columns", "filters"] }],
    ["row-only", { id: "row-only", label: "Row only", allowedPlacements: ["rows"] }],
    ["amount", { id: "amount", label: "Line amount", allowedPlacements: ["filters"] }],
  ]),
  measures: new Map([
    ["row-count", { id: "row-count", label: "Row count", blocked: false }],
    ["sum", { id: "sum", label: "Sum", blocked: false }],
    ["currency", { id: "currency", label: "Unresolved currency", blocked: true }],
  ]),
};

function apply(draft, command, focus) {
  const result = arrangeFields(draft, catalog, command);
  assert.equal(result.status, "changed");
  assert.deepEqual(result.focus, focus);
  return result.draft;
}

test("inserts, reorders, moves and removes fields and ordered measures", () => {
  let draft = newDraft("order-lines");
  draft = apply(draft, { type: "place", item: { placement: "field", id: "channel" }, to: "rows" }, { zone: "rows", index: 0 });
  draft = apply(draft, { type: "place", item: { placement: "field", id: "region" }, to: "rows", at: 0 }, { zone: "rows", index: 0 });
  assert.deepEqual(draft.rows, ["region", "channel"]);
  draft = apply(draft, { type: "place", item: { placement: "rows", id: "region" }, to: "rows", at: 2 }, { zone: "rows", index: 1 });
  assert.deepEqual(draft.rows, ["channel", "region"]);
  draft = apply(draft, { type: "place", item: { placement: "rows", id: "channel" }, to: "columns" }, { zone: "columns", index: 0 });
  assert.deepEqual([draft.rows, draft.columns], [["region"], ["channel"]]);
  for (const [index, id] of ["row-count", "sum"].entries()) {
    draft = apply(draft, { type: "place", item: { placement: "measure", id }, to: "measures" }, { zone: "measures", index });
  }
  draft = apply(draft, { type: "place", item: { placement: "measures", id: "sum" }, to: "measures", at: 0 }, { zone: "measures", index: 0 });
  assert.deepEqual(pivotDefinition(draft).measures, ["sum", "row-count"]);
  assert.deepEqual(arrangeFields(draft, catalog, { type: "place", item: { placement: "measures", id: "sum" }, to: "measures", at: 1 }),
    { status: "unchanged" });
  draft = apply(draft, { type: "remove", position: { zone: "rows", index: 0 } }, { zone: "rows", index: -1 });
  assert.deepEqual(draft.rows, []);
});

test("rejects invalid moves and validates all fields before swapping either axis", () => {
  const draft = { ...newDraft("order-lines"), rows: Object.freeze(["region", "row-only"]),
    columns: Object.freeze(["channel"]), measures: Object.freeze(["sum"]) };
  Object.freeze(draft);
  for (const [command, label] of [
    [{ type: "swap" }, "Row only"],
    [{ type: "place", item: { placement: "field", id: "amount" }, to: "rows" }, "Line amount"],
    [{ type: "place", item: { placement: "measures", id: "sum" }, to: "filters" }, "Sum"],
    [{ type: "place", item: { placement: "measure", id: "currency" }, to: "measures" }, "Unresolved currency"],
    [{ type: "place", item: { placement: "field", id: "denied" }, to: "columns" }, "denied"],
  ]) {
    const result = arrangeFields(draft, catalog, command);
    assert.equal(result.status, "invalid");
    assert.ok(result.message.includes(label));
  }
  assert.deepEqual([draft.rows, draft.columns, draft.measures], [["region", "row-only"], ["channel"], ["sum"]]);
});

test("moving filtered fields and swapping axes preserve typed filters, inputs and measure order", () => {
  const region = { fieldId: "region", operator: "oneOf", values: [{ type: "member", memberId: "9007199254740993" }] };
  const amount = { fieldId: "amount", operator: "equals", value: { type: "decimal", text: "12345678901234567890.05" } };
  const draft = { ...newDraft("order-lines"), rows: ["region"], columns: ["channel"], measures: ["sum", "row-count"],
    filters: [region, amount], inputs: [{ inputId: "required", value: { type: "text", text: "keep" } }] };
  const swapped = apply(draft, { type: "swap" });
  assert.strictEqual(swapped.rows, draft.columns);
  assert.strictEqual(swapped.columns, draft.rows);
  assert.strictEqual(swapped.filters, draft.filters);
  assert.strictEqual(swapped.inputs, draft.inputs);
  assert.strictEqual(swapped.measures, draft.measures);
  const moved = apply(swapped, { type: "place", item: { placement: "filters", index: 0 }, to: "rows", at: 0 }, { zone: "rows", index: 0 });
  assert.deepEqual([moved.rows, moved.columns], [["region", "channel"], []]);
  assert.strictEqual(moved.filters, draft.filters);
  const reordered = apply(moved, { type: "place", item: { placement: "filters", index: 1 }, to: "filters", at: 0 }, { zone: "filters", index: 0 });
  assert.strictEqual(reordered.filters[0], amount);
  assert.strictEqual(reordered.filters[1], region);
  assert.deepEqual(arrangeFields(reordered, catalog, { type: "place", item: { placement: "rows", id: "region" }, to: "filters" }),
    { status: "filter", id: "region", index: 1, existing: true });
  assert.deepEqual(arrangeFields(reordered, catalog, { type: "place", item: { placement: "rows", id: "channel" }, to: "filters", at: 0 }),
    { status: "filter", id: "channel", index: 0, existing: false });
});
