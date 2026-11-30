//
//  pivot-run.test.mjs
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
import { setImmediate } from "node:timers/promises";
import { test } from "node:test";
import { formatMeasureValue } from "../src/reports/measureDisplay.ts";
import { createPivotRunner, PivotRequestError } from "../src/reports/pivotRun.ts";
import { buildPivotGrid, memberDisplay, newGridLayout, visibleAxis } from "../src/reports/pivotGrid.ts";
import { visibleIntersection } from "../src/reports/pivotMatrix.ts";
import { defaultReportLayout, matchesPivot, pivotDefinition, reportDefinition, restoreDraft } from "../src/reports/state.ts";

test("measure formatting preserves exact digits and applies the declared scale", () => {
  assert.equal(formatMeasureValue("-9223372036854775808", { format: "integer" }), "-9,223,372,036,854,775,808");
  assert.equal(formatMeasureValue("123456789012345678901.25", {
    format: "currency", currencyCode: "USD", decimalScale: 6,
  }), "USD 123,456,789,012,345,678,901.250000");
  assert.equal(formatMeasureValue("1.2345", { format: "decimal", decimalScale: 2 }), "1.2345");
  assert.equal(formatMeasureValue("1234.25", {}), "1234.25");
});

test("ratios render percentages and named rates without floating-point conversion", () => {
  assert.equal(formatMeasureValue("-0.0313", { format: "percentage", decimalScale: 4 }), "-3.13%");
  assert.equal(formatMeasureValue("0.0001", { format: "percentage", decimalScale: 4 }), "0.01%");
  assert.equal(formatMeasureValue("10.1", { format: "percentage", decimalScale: 1 }), "1,010%");
  assert.equal(formatMeasureValue("36028797018963968.5625", { format: "rate", unit: "per visit" }),
    "36,028,797,018,963,968.5625 per visit");
});

const definition = {
  datasetId: "order-details",
  rows: ["region"],
  columns: ["channel"],
  measures: ["sum-line-amount", "row-count"],
  filters: [],
  inputs: [],
};

const accepted = (queryId) => ({ queryId, status: "queued" });
const completed = (queryId, result = { rows: [], columns: [], cells: [], measures: [] }) => ({
  queryId, status: "completed", result, resultProof: `proof-for-${queryId}`,
});
const savedReport = {
  id: "saved", name: "Example", updatedAt: "2026-11-27T12:00:00Z", definition: {
    formatVersion: 2, pivot: definition, layout: defaultReportLayout,
    display: { memberLabels: "both", measureAxis: "rows", excludeZeros: true },
  },
};

function setup({ verifyResult, ...overrides } = {}) {
  const states = [];
  const cancellations = [];
  const verifications = [];
  const runner = createPivotRunner({
    start: async () => accepted("first"),
    confirmReport: async () => {},
    read: async (id) => completed(id),
    verifyResult: async (id, body, signal) => {
      verifications.push({ id, body });
      return verifyResult ? verifyResult(id, body, signal) : 10_000;
    },
    cancel: async (id) => { cancellations.push(id); },
    ...overrides,
  }, (state) => { states.push(state); });
  test.after(() => runner.dispose());
  return { runner, states, cancellations, verifications };
}

test("Cancel aborts polling and drops a completion already in flight", async () => {
  const pending = Promise.withResolvers();
  let signal;
  const { runner, states, cancellations } = setup({
    read: (_id, pollSignal) => {
      signal = pollSignal;
      return pending.promise;
    },
  });
  runner.run(definition);
  await setImmediate();
  runner.cancel();
  assert.equal(signal.aborted, true);
  assert.deepEqual(cancellations, ["first"]);
  pending.resolve(completed("first"));
  await setImmediate();
  assert.deepEqual(states.map(({ status }) => status), ["loading", "cancelled"]);
});

test("Cancel before dispatch skips the pivot request", async () => {
  const submitted = [];
  const { runner, states, cancellations } = setup({
    start: async () => { submitted.push("first"); return accepted("first"); },
  });
  runner.run(definition);
  runner.cancel();
  await setImmediate();
  assert.deepEqual(submitted, []);
  assert.deepEqual(cancellations, []);
  assert.deepEqual(states.map(({ status }) => status), ["loading", "cancelled"]);
});

test("Cancel before the POST receipt deletes the accepted job without polling", async () => {
  const receipt = Promise.withResolvers();
  const reads = [];
  const { runner, states, cancellations } = setup({
    start: () => receipt.promise,
    read: async (id) => { reads.push(id); return completed(id); },
  });
  runner.run(definition);
  await setImmediate();
  runner.cancel();
  receipt.resolve(accepted("first"));
  await setImmediate();
  assert.deepEqual(cancellations, ["first"]);
  assert.deepEqual(reads, []);
  assert.deepEqual(states.map(({ status }) => status), ["loading", "cancelled"]);
});

test("new runs send POSTs in order and skip requests superseded before dispatch", async () => {
  const receipt = Promise.withResolvers();
  const starts = [];
  const reads = [];
  const { runner, states, cancellations } = setup({
    start: (draft) => {
      starts.push(draft.datasetId);
      return draft.datasetId === "order-details" ? receipt.promise : Promise.resolve(accepted("latest"));
    },
    read: async (id) => { reads.push(id); return completed(id); },
  });
  runner.run(definition);
  await setImmediate();
  runner.run({ ...definition, datasetId: "skipped" });
  runner.run({ ...definition, datasetId: "latest" });
  await setImmediate();
  assert.deepEqual(starts, ["order-details"]);

  receipt.resolve(accepted("first"));
  await setImmediate();
  assert.deepEqual(starts, ["order-details", "latest"]);
  assert.deepEqual(cancellations, ["first"]);
  assert.deepEqual(reads, ["latest"]);
  assert.equal(states.at(-1).status, "ready");
});

test("a late result from an earlier run cannot replace the latest result", async () => {
  const oldPoll = Promise.withResolvers();
  const latest = completed("latest", { rows: [], columns: [], cells: [], measures: [] });
  const { runner, states } = setup({
    start: async (draft) => accepted(draft.datasetId),
    read: (id) => id === "latest" ? Promise.resolve(latest) : oldPoll.promise,
  });
  runner.run(definition);
  await setImmediate();
  runner.run({ ...definition, datasetId: "latest" });
  await setImmediate();

  const latestState = states.at(-1);
  assert.equal(latestState.status, "ready");
  assert.equal(latestState.snapshot.result, latest.result);
  oldPoll.resolve(completed("order-details"));
  await setImmediate();
  assert.equal(states.at(-1), latestState);
});

test("a rejected pivot preserves structured validation details", async () => {
  const details = [{ path: "/measures/0", message: "Unknown measure." }];
  const { runner, states } = setup({
    start: async () => { throw new PivotRequestError("Invalid pivot.", details, "invalid_pivot"); },
  });
  runner.run(definition);
  await setImmediate();
  assert.deepEqual(states.at(-1), { status: "error", operation: "run", kind: "invalid", message: "Invalid pivot.", details, definition });
});

test("refresh uses the shared query loop and applies only the active saved snapshot", async () => {
  const pending = Promise.withResolvers();
  const received = [];
  const report = savedReport;
  const { runner, states, cancellations } = setup({
    refresh: (id) => id === "slow" ? pending.promise : Promise.resolve({ ...accepted("fresh"), report }),
  });
  runner.refresh("slow", (value) => received.push(value));
  await setImmediate();
  runner.refresh("saved", (value) => received.push(value));
  pending.resolve({ ...accepted("old"), report: { ...report, name: "Stale" } });
  await setImmediate();
  assert.deepEqual(cancellations, ["old"]);
  assert.deepEqual(received, [report]);
  assert.equal(states.at(-1).status, "ready");
});

test("a timed-out refresh retains the same result and timestamp after both access checks", async () => {
  const proof = Promise.withResolvers();
  const reads = [];
  const checkedReports = [];
  let attempt = 0;
  const { runner, states, verifications } = setup({
    refresh: async () => ({ ...accepted(attempt++ === 0 ? "timeout" : "retry"), report: savedReport }),
    confirmReport: (id) => { checkedReports.push(id); return proof.promise; },
    read: async (id) => {
      reads.push(id);
      return id === "timeout" ? { queryId: id, status: "failed", error: {
        code: "query_timeout", message: "The query exceeded its time limit.",
      } } : completed(id);
    },
  });
  runner.run(definition);
  await setImmediate();
  const previous = states.at(-1).snapshot;
  assert.ok(Date.parse(previous.completedAt));

  runner.refresh(savedReport.id, () => {});
  await setImmediate();
  assert.equal(states.at(-1).kind, "timeout");
  assert.equal(states.at(-1).snapshot, undefined);
  assert.deepEqual(reads, ["first", "timeout"]);
  assert.deepEqual(verifications, [{ id: "first", body: { proof: "proof-for-first", definition } }]);
  assert.deepEqual(checkedReports, [savedReport.id]);
  proof.resolve();
  await setImmediate();
  assert.equal(states.at(-1).snapshot, previous);

  runner.refresh(savedReport.id, () => {});
  await setImmediate();
  assert.equal(states.at(-1).status, "ready");
  assert.equal(states.at(-1).snapshot.queryId, "retry");
  assert.notEqual(states.at(-1).snapshot, previous);
});

test("a refresh proves the definition from its completed receipt even after the saved definition changes", async () => {
  const edited = { ...definition, rows: ["other-row"] };
  const updatedReport = { ...savedReport, definition: { ...savedReport.definition, pivot: edited } };
  let attempts = 0;
  const { runner, states, verifications } = setup({
    refresh: async () => ++attempts === 1 ? { ...accepted("completed-refresh"), report: savedReport }
      : { ...accepted("evicted-refresh"), report: updatedReport },
    read: async (id) => {
      if (id === "evicted-refresh") throw new PivotRequestError("Query not found.", undefined, "query_not_found");
      return completed(id);
    },
  });
  await runner.refresh(savedReport.id, () => {}, edited);
  const previous = states.at(-1).snapshot;
  await runner.refresh(savedReport.id, () => {}, edited);
  await setImmediate();
  assert.equal(states.at(-1).snapshot, previous);
  assert.deepEqual(verifications, [{ id: "completed-refresh", body: { proof: "proof-for-completed-refresh", definition } }]);
});

test("an expired or revoked proof is discarded for subsequent retries", async () => {
  const { runner, states, verifications } = setup({
    refresh: async () => { throw new PivotRequestError("Database busy.", undefined, "query_busy"); },
    verifyResult: async () => {
      throw new PivotRequestError("Result unavailable.", undefined, "result_proof_unavailable");
    },
  });
  runner.run(definition);
  await setImmediate();
  for (let attempt = 0; attempt < 2; attempt++) {
    await runner.refresh(savedReport.id, () => {});
    await setImmediate();
    assert.equal(states.at(-1).snapshot, undefined);
  }
  assert.equal(verifications.length, 1);
});

test("a retained grid disappears when its proof expires without another refresh", async (t) => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const { runner, states, verifications } = setup({
    refresh: async () => { throw new PivotRequestError("Query timed out.", undefined, "query_timeout"); },
  });
  runner.run(definition);
  await setImmediate();
  await runner.refresh(savedReport.id, () => {});
  await setImmediate();
  assert.ok(states.at(-1).snapshot);
  t.mock.timers.tick(10_000);
  assert.equal(states.at(-1).kind, "timeout");
  assert.equal(states.at(-1).snapshot, undefined);
  await runner.refresh(savedReport.id, () => {});
  assert.equal(verifications.length, 1);
});

test("a late proof cannot replace a newer result or publish after session disposal", async () => {
  for (const dispose of [false, true]) {
    const pending = Promise.withResolvers();
    let signal;
    const { runner, states } = setup({
      refresh: async () => { throw new PivotRequestError("Database busy.", undefined, "query_busy"); },
      start: async ({ datasetId }) => accepted(datasetId),
      verifyResult: (_id, _body, controllerSignal) => { signal = controllerSignal; return pending.promise; },
    });
    runner.run(definition);
    await setImmediate();
    await runner.refresh(savedReport.id, () => {});
    if (dispose) runner.dispose();
    else runner.run({ ...definition, datasetId: "newer" });
    await setImmediate();
    const latest = states.at(-1);
    assert.ok(signal.aborted);
    if (!dispose) assert.equal(latest.snapshot.queryId, "newer");
    pending.resolve(10_000);
    await setImmediate();
    assert.equal(states.at(-1), latest);
  }
});

test("budget failures retain their reason and show a prior result only after access checks", async () => {
  for (const phase of ["plan", "result"]) {
    const proof = Promise.withResolvers();
    const budget = { resource: "columnPaths", phase, limit: 100, minimum: 101, fieldId: "channel" };
    const message = "Narrow the column groups.";
    const { runner, states } = setup({
      refresh: async () => {
        if (phase === "plan") throw new PivotRequestError(message, undefined, "result_too_large", budget);
        return { ...accepted("over-budget"), report: savedReport };
      },
      confirmReport: () => proof.promise,
      read: async (id) => id === "over-budget" ? { queryId: id, status: "failed",
        error: { code: "result_too_large", message, budget } } : completed(id),
    });
    runner.run(definition);
    await setImmediate();
    const previous = states.at(-1).snapshot;
    const finished = runner.refresh(savedReport.id, () => {}, definition);
    await finished;
    assert.equal(states.at(-1).kind, "budget");
    assert.deepEqual(states.at(-1).budget, budget);
    assert.deepEqual(states.at(-1).definition, definition);
    assert.equal(states.at(-1).snapshot, undefined);
    proof.resolve();
    await setImmediate();
    assert.equal(states.at(-1).snapshot, previous);
  }
});

test("explicit refresh denial clears a result even if its prior proof could be verified", async () => {
  const reads = [];
  const { runner, states, verifications } = setup({
    refresh: async () => { throw new PivotRequestError("Report not found.", undefined, "report_not_found"); },
    read: async (id) => { reads.push(id); return completed(id); },
  });
  runner.run(definition);
  await setImmediate();
  runner.refresh(savedReport.id, () => {});
  await setImmediate();
  assert.equal(states.at(-1).kind, "access");
  assert.equal(states.at(-1).snapshot, undefined);
  assert.deepEqual(reads, ["first"]);
  assert.deepEqual(verifications, []);
  runner.run(definition);
  assert.equal(states.at(-1).snapshot, undefined);
});

test("lost verification hides a result until a retry can confirm access again", async () => {
  let disconnected = false;
  const { runner, states } = setup({
    refresh: async () => { throw new TypeError("Failed to fetch"); },
    verifyResult: async () => {
      if (disconnected) throw new TypeError("Failed to fetch");
      return 10_000;
    },
  });
  runner.run(definition);
  await setImmediate();
  const previous = states.at(-1).snapshot;
  disconnected = true;
  runner.refresh(savedReport.id, () => {});
  await setImmediate();
  assert.equal(states.at(-1).kind, "connection");
  assert.equal(states.at(-1).snapshot, undefined);
  disconnected = false;
  await runner.refresh(savedReport.id, () => {});
  await setImmediate();
  assert.equal(states.at(-1).snapshot, previous);
});

test("changing reports aborts pending result verification even if the response still arrives", async () => {
  const pending = Promise.withResolvers();
  let proofSignal;
  const { runner, states } = setup({
    refresh: async () => ({ ...accepted("second"), report: savedReport }),
    verifyResult: (_id, _body, signal) => { proofSignal = signal; return pending.promise; },
    read: (id) => id === "second" ? new Promise(() => {}) : Promise.resolve(completed(id)),
  });
  runner.run(definition);
  await setImmediate();
  runner.refresh(savedReport.id, () => {});
  await setImmediate();
  runner.cancel();
  runner.clear();
  pending.resolve(10_000);
  await setImmediate();
  assert.equal(proofSignal.aborted, true);
  assert.deepEqual(states.at(-1), { status: "idle" });
});

test("reopening a report hides its cached result until both the proof and report are authorized", async () => {
  const proof = Promise.withResolvers();
  let checks = 0;
  const { runner, states } = setup({
    confirmReport: (id) => {
      assert.equal(id, savedReport.id);
      return ++checks === 1 ? proof.promise
        : Promise.reject(new PivotRequestError("Report access changed", undefined, "report_forbidden"));
    },
  });
  runner.run(definition);
  await setImmediate();
  const previous = states.at(-1).snapshot;
  runner.recheckAccess(savedReport.id);
  assert.deepEqual(states.at(-1), { status: "checking" });
  proof.resolve();
  await setImmediate();
  assert.equal(states.at(-1).snapshot, previous);

  runner.recheckAccess(savedReport.id);
  await setImmediate();
  assert.equal(states.at(-1).kind, "access");
  assert.equal(states.at(-1).snapshot, undefined);
  runner.run(definition);
  assert.equal(states.at(-1).snapshot, undefined);
});

test("canceling a queued refresh replaces an in-flight access check without reviving the old status", async () => {
  const oldProof = Promise.withResolvers();
  let oldSignal;
  let checks = 0;
  const { runner, states, cancellations } = setup({
    confirmReport: (_id, signal) => {
      if (++checks !== 1) return Promise.resolve();
      oldSignal = signal;
      return oldProof.promise;
    },
  });
  runner.run(definition);
  await setImmediate();
  const previous = states.at(-1).snapshot;
  runner.recheckAccess(savedReport.id);
  runner.cancel(savedReport.id);
  assert.ok(oldSignal.aborted);
  assert.deepEqual(cancellations, []);
  oldProof.resolve();
  await setImmediate();
  assert.equal(states.at(-1).status, "cancelled");
  assert.equal(states.at(-1).snapshot, previous);
});

test("freshness follows the query definition, including axis order and exact filter values", () => {
  const filter = { value: { value: "9007199254740993", type: "integer" }, operator: "equals", fieldId: "event-id" };
  const pivot = { ...definition, filters: [filter], rows: ["region", "event-type"] };
  const draft = restoreDraft({ ...savedReport.definition, pivot });
  assert.equal(matchesPivot(draft, pivot), true);
  assert.equal(matchesPivot({ ...draft, display: { ...draft.display, excludeZeros: false } }, pivot), true);
  assert.equal(matchesPivot({ ...draft, rows: [...draft.rows].reverse() }, pivot), false);
  assert.equal(matchesPivot({ ...draft, measures: [] }, pivot), false);
  assert.equal(matchesPivot(draft, { ...pivot, filters: [{ ...filter, value: { ...filter.value, value: "9007199254740992" } }] }), false);
});

test("disposing the prior session drops a delayed refresh receipt and pending pivot result", async () => {
  const pendingRefresh = Promise.withResolvers();
  const received = [];
  const first = setup({ refresh: () => pendingRefresh.promise });
  first.runner.refresh("saved", (report) => received.push(report));
  await setImmediate();
  first.runner.dispose();
  pendingRefresh.resolve({ ...accepted("refresh"), report: savedReport });

  const pendingPoll = Promise.withResolvers();
  let signal;
  const second = setup({ read: (_id, pollSignal) => {
    signal = pollSignal;
    return pendingPoll.promise;
  } });
  second.runner.run(definition);
  await setImmediate();
  second.runner.dispose();
  pendingPoll.resolve(completed("first"));
  await setImmediate();

  assert.deepEqual(received, []);
  assert.deepEqual(first.cancellations, ["refresh"]);
  assert.deepEqual(first.states.map(({ status }) => status), ["loading"]);
  assert.equal(signal.aborted, true);
  assert.deepEqual(second.cancellations, ["first"]);
  assert.deepEqual(second.states.map(({ status }) => status), ["loading"]);
});

test("saved definitions restore ordered placements, exact typed selections, layout, and display options", () => {
  const saved = {
    formatVersion: 2,
    pivot: {
      ...definition,
      rows: ["warehouse", "region"],
      measures: ["row-count", "sum-line-amount"],
      filters: [
        { fieldId: "region", operator: "equals", value: { type: "member", value: "9007199254740993" } },
        { fieldId: "line-amount", operator: "oneOf", values: [
          { type: "decimal", value: "12345678901234567890.05" }, { type: "decimal", value: "0.10" },
        ] },
      ],
      inputs: [
        { inputId: "second", value: { type: "boolean", value: false } },
        { inputId: "first", value: { type: "integer", value: "9007199254740993" } },
        { inputId: "date", value: { type: "date", value: "2026-11-27" } },
      ],
    },
    display: { memberLabels: "id", measureAxis: "rows", excludeZeros: true },
    layout: {
      levels: [
        { fieldId: "warehouse", direction: "desc", measureId: "sum-line-amount", subtotal: false },
        { fieldId: "channel", direction: "asc", subtotal: true },
      ],
      showRowTotals: false, showColumnTotals: true, showGrandTotal: false,
    },
  };
  const draft = restoreDraft(saved);
  assert.deepEqual(pivotDefinition(draft), saved.pivot);
  assert.deepEqual(draft.display, saved.display);
  assert.deepEqual(reportDefinition(draft), saved);
  const edited = reportDefinition({ ...draft, columns: [], measures: ["row-count"] });
  assert.deepEqual(edited.layout.levels, [{ fieldId: "warehouse", direction: "desc", subtotal: false }]);
});

test("the grid preserves axis and measure order, identity, and exact values", () => {
  const axis = (fieldId, memberId, label) => ({ members: [{ fieldId, memberId, label }] });
  const grid = buildPivotGrid({
    rows: [
      axis("region", "9007199254740994", "West"),
      axis("region", "9007199254740993", "West"),
      axis("region", "9007199254740995", "East"),
    ],
    columns: [axis("channel", "13", "Partner"), axis("channel", "12", "Direct")],
    measures: [
      { id: "row-count", label: "Row count", valueType: "integer" },
      { id: "sum-line-amount", label: "Line amount", valueType: "decimal" },
    ],
    cells: [
      { row: 0, column: 1, values: [{ type: "integer", value: "2" }, { type: "decimal", value: "0.30" }] },
      { row: 0, column: 0, values: [{ type: "integer", value: "1" }, { type: "decimal", value: "12345678901234567890.05" }] },
      { row: 1, column: 0, values: [{ type: "integer", value: "1" }, null] },
    ],
  }, 1, 1);
  const rowPaths = grid.rows.root.children;
  const columnPaths = grid.columns.root.children;
  assert.deepEqual(rowPaths.map(({ members }) => memberDisplay(grid.rows, members[0], "label")), [
    { label: "West", qualifier: "9007199254740994" },
    { label: "West", qualifier: "9007199254740993" },
    { label: "East", qualifier: undefined },
  ]);
  assert.notEqual(rowPaths[0].key, rowPaths[1].key);
  assert.deepEqual(columnPaths.map(({ members }) => members[0].label), ["Partner", "Direct"]);
  assert.deepEqual(grid.measures.map(({ label }) => label), ["Row count", "Line amount"]);
  assert.deepEqual(grid.values(rowPaths[0].key, columnPaths[0].key).map(({ value }) => value), ["1", "12345678901234567890.05"]);
  assert.deepEqual(grid.values(rowPaths[1].key, columnPaths[0].key), [{ type: "integer", value: "1" }, null]);
  assert.equal(grid.values(rowPaths[2].key, columnPaths[1].key), undefined);
});

test("zero suppression uses present detail cells and leaves service totals addressable", () => {
  const tuple = (fieldId, id) => ({ members: [{ fieldId, memberId: id, label: id }] });
  const number = (value) => ({ type: "decimal", value });
  const grid = buildPivotGrid({
    rows: ["zero", "null", "mixed", "absent"].map((id) => tuple("row", id)),
    columns: ["zero", "null", "mixed"].map((id) => tuple("column", id)),
    measures: [
      { id: "amount", label: "Amount", valueType: "decimal" },
      { id: "detail-only", label: "Detail only", valueType: "decimal" },
    ],
    cells: [
      { row: 0, column: 0, values: [number("-0.00"), number("0")] },
      { row: 1, column: 1, values: [number("0.00"), null] },
      { row: 2, column: 1, values: [number("0"), number("0")] },
      { row: 2, column: 2, values: [number("0.0001"), number("0")] },
    ],
    totals: [{ rowLevel: 0, columnLevel: 0, values: [number("0.0001"), null] }],
  }, 1, 1, new Map([["detail-only", []]]));
  const layout = newGridLayout();
  const rows = visibleAxis(grid, "rows", layout, true);
  const columns = visibleAxis(grid, "columns", layout, true);
  assert.deepEqual(rows.flatMap(({ path }) => path.members.map(({ memberId }) => memberId)), ["absent", "mixed", "null"]);
  assert.deepEqual(columns.flatMap(({ path }) => path.members.map(({ memberId }) => memberId)), ["mixed", "null"]);
  const rowTotal = rows.at(-1);
  const columnTotal = columns.at(-1);
  assert.equal(visibleIntersection(grid, layout, rowTotal, columnTotal), true);
  assert.deepEqual(grid.values(rowTotal.path.key, columnTotal.path.key), [number("0.0001"), null]);
  assert.equal(grid.supports(1, 0, 0), false);
  assert.equal(grid.supports(1, 1, 1), true);
});
