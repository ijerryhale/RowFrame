import assert from "node:assert/strict";
import { test } from "node:test";
import { arrangeFields } from "../src/reports/fieldPlacement.ts";
import { newDraft, pivotDefinition } from "../src/reports/state.ts";

const catalog = {
  fields: new Map([
    ["customer", { id: "customer", label: "Customer", allowedPlacements: ["rows", "columns", "filters"] }],
    ["product-line", { id: "product-line", label: "Product line", allowedPlacements: ["rows", "columns", "filters"] }],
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
  let draft = newDraft("order-details");
  draft = apply(draft, { type: "place", item: { placement: "field", id: "product-line" }, to: "rows" }, { zone: "rows", index: 0 });
  draft = apply(draft, { type: "place", item: { placement: "field", id: "customer" }, to: "rows", at: 0 }, { zone: "rows", index: 0 });
  assert.deepEqual(draft.rows, ["customer", "product-line"]);
  draft = apply(draft, { type: "place", item: { placement: "rows", id: "customer" }, to: "rows", at: 2 }, { zone: "rows", index: 1 });
  assert.deepEqual(draft.rows, ["product-line", "customer"]);
  draft = apply(draft, { type: "place", item: { placement: "rows", id: "product-line" }, to: "columns" }, { zone: "columns", index: 0 });
  assert.deepEqual([draft.rows, draft.columns], [["customer"], ["product-line"]]);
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
  const draft = { ...newDraft("order-details"), rows: Object.freeze(["customer", "row-only"]),
    columns: Object.freeze(["product-line"]), measures: Object.freeze(["sum"]) };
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
  assert.deepEqual([draft.rows, draft.columns, draft.measures], [["customer", "row-only"], ["product-line"], ["sum"]]);
});

test("moving filtered fields and swapping axes preserve typed filters, inputs and measure order", () => {
  const customer = { fieldId: "customer", operator: "oneOf", values: [{ type: "member", memberId: "9007199254740993" }] };
  const amount = { fieldId: "amount", operator: "equals", value: { type: "decimal", text: "12345678901234567890.05" } };
  const draft = { ...newDraft("order-details"), rows: ["customer"], columns: ["product-line"], measures: ["sum", "row-count"],
    filters: [customer, amount], inputs: [{ inputId: "required", value: { type: "text", text: "keep" } }] };
  const swapped = apply(draft, { type: "swap" });
  assert.strictEqual(swapped.rows, draft.columns);
  assert.strictEqual(swapped.columns, draft.rows);
  assert.strictEqual(swapped.filters, draft.filters);
  assert.strictEqual(swapped.inputs, draft.inputs);
  assert.strictEqual(swapped.measures, draft.measures);
  const moved = apply(swapped, { type: "place", item: { placement: "filters", index: 0 }, to: "rows", at: 0 }, { zone: "rows", index: 0 });
  assert.deepEqual([moved.rows, moved.columns], [["customer", "product-line"], []]);
  assert.strictEqual(moved.filters, draft.filters);
  const reordered = apply(moved, { type: "place", item: { placement: "filters", index: 1 }, to: "filters", at: 0 }, { zone: "filters", index: 0 });
  assert.strictEqual(reordered.filters[0], amount);
  assert.strictEqual(reordered.filters[1], customer);
  assert.deepEqual(arrangeFields(reordered, catalog, { type: "place", item: { placement: "rows", id: "customer" }, to: "filters" }),
    { status: "filter", id: "customer", index: 1, existing: true });
  assert.deepEqual(arrangeFields(reordered, catalog, { type: "place", item: { placement: "rows", id: "product-line" }, to: "filters", at: 0 }),
    { status: "filter", id: "product-line", index: 0, existing: false });
});
