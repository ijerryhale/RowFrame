//
//  check-published-datasets.mjs
//  RowFrame
//
//  Copyright (c) 2026 Jerry Hale.
//
//  This file is part of RowFrame and is licensed under the GNU Affero
//  General Public License, version 3 only. See LICENSE for the full text.
//
//  SPDX-License-Identifier: AGPL-3.0-only
//

// Exercise nested grouping and typed selections on published datasets across analyst roles.

import assert from "node:assert/strict";
import { savedDefinition } from "./report-fixture.mjs";
import { execFileSync } from "node:child_process";
import { readFileSync, renameSync, writeFileSync } from "node:fs";
import { setTimeout as pause } from "node:timers/promises";
import { app, FixtureBrowser, signIn } from "../Identity/fixture-browser.mjs";
import { compareHierarchy } from "./check-pivot-hierarchy.mjs";

const admin = process.env.ROWFRAME_MYSQL_TEST_ADMIN_CNF;
const policyFile = process.env.ROWFRAME_RF12_TEST_POLICY_FILE;
assert.ok(admin && policyFile, "Run against the disposable workspace fixture.");
const originalPolicy = readFileSync(policyFile, "utf8");
assert.deepEqual(JSON.parse(originalPolicy), {});

const catalog = "/api/v1/datasets";
const orders = catalog + "/orders";
const members = orders + "/fields/customer/members";
const queries = "/api/v1/pivots";
const reports = "/api/v1/reports";
const [firstCustomer, secondCustomer, otherCustomer] = ["124", "141", "145"];
const savedIds = [];

function sql(statement) {
  return execFileSync(process.env.MYSQL_BIN ?? "mysql", [
    `--defaults-file=${admin}`, "--batch", "--skip-column-names", "--execute", statement,
  ], { encoding: "utf8", timeout: 5_000 }).trimEnd().split("\n").map((row) => row.split("\t"));
}

function replacePolicy(content) {
  writeFileSync(policyFile + ".rf16", content, { mode: 0o600 });
  renameSync(policyFile + ".rf16", policyFile);
}

async function client(account, workspace) {
  const browser = new FixtureBrowser();
  await signIn(browser, account, workspace);
  const { csrfToken } = await (await browser.request("/api/v1/session")).json();
  return {
    get: (path) => browser.request(path),
    post: (path, body) => browser.request(path, {
      method: "POST", headers: { Origin: app, "X-CSRF-Token": csrfToken, "Content-Type": "application/json" },
      body: body === undefined ? undefined : JSON.stringify(body),
    }),
  };
}

async function json(response, status) {
  const body = await response.json();
  assert.equal(response.status, status, JSON.stringify(body));
  return body;
}

const pivot = (value) => ({
  datasetId: "orders", rows: ["customer"], columns: ["status"], measures: ["row-count"], filters: [],
  inputs: value ? [{ inputId: "selected-customer", value: { type: "member", value } }] : [],
});
const report = (definition) => ({
  name: "RF16 Orders", definition: savedDefinition(definition),
});

async function result(client, queryId) {
  for (let attempt = 0; attempt < 60; attempt++) {
    const state = await json(await client.get(`${queries}/${queryId}`), 200);
    if (state.status === "completed") return state.result;
    assert.ok(["queued", "running"].includes(state.status), JSON.stringify(state));
    await pause(100);
  }
  assert.fail("Pivot did not finish.");
}

function checkGroups(actual, customer, scope = "TRUE") {
  assert.deepEqual(actual.measures.map(({ id, valueType }) => [id, valueType]), [["row-count", "integer"]]);
  const expected = [[1, 1], [1, 0], [0, 1], [0, 0]].flatMap(([row, column]) => {
    const keys = [...(row ? ["customer_number"] : []), ...(column ? ["status_id"] : [])];
    return sql(`SELECT ${row ? "customer_number" : "NULL"}, ${column ? "status_id" : "NULL"}, COUNT(*)
      FROM rowframe_fixture.approved_orders WHERE customer_number IN (${[].concat(customer).join(", ")}) AND ${scope}
      ${keys.length ? "GROUP BY " + keys.join(", ") : ""}`);
  });
  const cell = ({ row, column, values }) => {
    assert.equal(values[0].type, "integer");
    return [
      row === undefined ? "NULL" : actual.rows[row].members[0].memberId,
      column === undefined ? "NULL" : actual.columns[column].members[0].memberId,
      values[0].value,
    ];
  };
  assert.deepEqual([...actual.cells, ...actual.totals].map(cell).sort(), expected.sort());
}

try {
  const broad = await client("fixture-analyst");
  const restricted = await client("fixture-restricted");
  const test = await client("fixture-analyst", "fixture-test");
  const viewer = await client("fixture-viewer");
  for (const caller of [broad, restricted, test]) {
    assert.deepEqual((await json(await caller.get(catalog), 200)).datasets.map(({ id }) => id), ["order-details", "orders"]);
    const metadata = await json(await caller.get(orders), 200);
    assert.equal(metadata.grain, "One row per order");
    assert.ok(metadata.revision);
    assert.deepEqual(metadata.fields.map(({ id, format }) => [id, format]), [
      ["customer", "member"], ["status", "member"], ["order-number", "integer"], ["customer-name", "text"], ["order-date", "date"],
    ]);
    assert.deepEqual(metadata.measures, [{
      id: "row-count", label: "Row count", aggregation: "rowCount", format: "integer", unit: "rows",
      validRollups: ["rowTotal", "columnTotal", "grandTotal"],
    }]);
    assert.deepEqual(metadata.inputs, [{ id: "selected-customer", label: "Customer", valueType: "member", required: true, memberFieldId: "customer", kind: "members" }]);
  }
  assert.deepEqual((await json(await restricted.get(members), 200)).members.map(({ id }) => id), [firstCustomer, secondCustomer]);
  assert.deepEqual((await json(await broad.get(members), 200)).members.map(({ id }) => id), [firstCustomer, secondCustomer, otherCustomer]);
  assert.equal((await json(await viewer.get(orders), 403)).code, "dataset_forbidden");
  const { nextCursor } = await json(await broad.get(members + "?limit=1"), 200);
  assert.ok(nextCursor);
  assert.equal((await broad.get(catalog + "/order-details/fields/customer/members?cursor=" + encodeURIComponent(nextCursor))).status, 400);

  const multiple = (customers) => [{ inputId: "selected-customer", values: customers.map((value) => ({ type: "member", value })) }];
  const scopedStatuses = orders + "/fields/status/members";
  const pathKeys = (paths) => paths.filter((path) => path.members.some(({ memberId }) => memberId === firstCustomer || memberId === secondCustomer))
    .map(({ key }) => key).sort();
  const dimensions = {
    "customer-name": "BINARY customer_name", customer: "customer_number", status: "status_id", "order-date": "order_date",
  };
  const nestedReports = [];
  let broadKeys;
  for (const [caller, customers] of [[broad, [firstCustomer, secondCustomer, otherCustomer]], [restricted, [firstCustomer, secondCustomer]]]) {
    const definition = { ...pivot(), rows: ["customer-name", "customer"], columns: ["status", "order-date"], inputs: multiple(customers),
      filters: [
        { fieldId: "status", operator: "oneOf", values: ["1", "2"].map((value) => ({ type: "member", value })) },
        { fieldId: "order-number", operator: "between", lower: { type: "integer", value: "2" }, upper: { type: "integer", value: "8" } },
      ] };
    const scope = caller === broad ? "TRUE" : `customer_number IN (${firstCustomer}, ${secondCustomer})`;
    const reference = {
      measures: ["COUNT(*)"],
      source: `rowframe_fixture.approved_orders WHERE ${scope} AND customer_number IN (${customers.join(", ")})
        AND status_id IN (1, 2) AND order_number BETWEEN 2 AND 8`,
      sql: (statement) => sql(statement).map(([line]) => line),
    };
    const compare = (grid, rows, columns) => compareHierarchy(grid, {
      ...reference, rows: rows.map((id) => dimensions[id]), columns: columns.map((id) => dimensions[id]),
    });
    const { queryId } = await json(await caller.post(queries, definition), 202);
    const nested = await result(caller, queryId);
    compare(nested, definition.rows, definition.columns);
    const repeated = nested.hierarchy.rowPaths.filter(({ level, members }) => level === 2 && members[1].label === "Twin Models");
    assert.equal(repeated.length, 2);
    assert.notEqual(repeated[0].key, repeated[1].key);
    if (caller === broad) broadKeys = pathKeys(nested.hierarchy.rowPaths);
    else {
      assert.deepEqual(pathKeys(nested.hierarchy.rowPaths), broadKeys);
      assert.ok(!nested.hierarchy.rowPaths.some(({ members }) => members.some(({ memberId }) => memberId === otherCustomer)));
    }
    for (const [rows, columns] of [[["customer"], []], [[], ["status"]], [[], []]]) {
      const flat = await json(await caller.post(queries, { ...definition, rows, columns }), 202);
      compare(await result(caller, flat.queryId), rows, columns);
    }
    const saved = await json(await caller.post(reports, report(definition)), 201);
    savedIds.push(saved.id);
    const path = `${reports}/${saved.id}`;
    assert.deepEqual((await json(await caller.get(path), 200)).definition.pivot, definition);
    nestedReports.push({ caller, definition, nested, queryId, path, compare });
  }
  const restrictedNested = nestedReports.find(({ caller }) => caller === restricted);
  sql("UPDATE rowframe_fixture_cases.orders SET status_id = 2 WHERE order_number = 6");
  try {
    for (const check of nestedReports) {
      const { queryId } = await json(await check.caller.post(`${check.path}/refresh`), 202);
      check.refreshId = queryId;
      const grid = await result(check.caller, queryId);
      check.compare(grid, check.definition.rows, check.definition.columns);
      assert.deepEqual(grid.hierarchy.rowPaths, check.nested.hierarchy.rowPaths);
      assert.deepEqual(grid.hierarchy.columnPaths, check.nested.hierarchy.columnPaths);
      assert.notDeepEqual(grid.cells, check.nested.cells);
    }
  } finally {
    sql("UPDATE rowframe_fixture_cases.orders SET status_id = 3 WHERE order_number = 6");
  }
  for (const [caller, customers] of [[broad, [firstCustomer, otherCustomer]], [restricted, [firstCustomer, secondCustomer]]]) {
    const inputs = multiple(customers);
    const query = { ...pivot(), inputs };
    const run = await json(await caller.post(queries, query), 202);
    checkGroups(await result(caller, run.queryId), customers);
    const saved = await json(await caller.post(reports, report(query)), 201);
    savedIds.push(saved.id);
    assert.deepEqual((await json(await caller.get(`${reports}/${saved.id}`), 200)).definition.pivot, query);
    const refreshed = await json(await caller.post(`${reports}/${saved.id}/refresh`), 202);
    checkGroups(await result(caller, refreshed.queryId), customers);
    const first = await json(await caller.post(members, { inputs, limit: 1 }), 200);
    assert.equal(first.members[0].id, customers[0]);
    assert.ok(first.nextCursor);
    const second = await json(await caller.post(members, { inputs, limit: 1, cursor: first.nextCursor }), 200);
    assert.equal(second.members[0].id, customers[1]);
    assert.equal(second.nextCursor, undefined);
    await json(await caller.post(members, { inputs: multiple([firstCustomer]), limit: 1, cursor: first.nextCursor }), 400);
  }
  const types = await json(await broad.post(scopedStatuses, { inputs: multiple([firstCustomer, otherCustomer]) }), 200);
  assert.deepEqual(types.members.map(({ id }) => id), ["1", "2"]);
  for (const path of [queries, scopedStatuses]) {
    const inputs = multiple([firstCustomer, otherCustomer]);
    const denied = await json(await restricted.post(path, path === queries ? { ...pivot(), inputs } : { inputs }), 403);
    assert.equal(denied.code, "input_forbidden");
    assert.equal(denied.details[0].path, "/inputs/0");
  }

  for (const [caller, definition, status, code] of [
    [broad, pivot(), 422, "invalid_pivot"],
    [broad, pivot("12.5"), 422, "invalid_pivot"],
    [broad, pivot("999"), 422, "invalid_pivot"],
    [broad, { ...pivot(), inputs: [{ inputId: "selected-customer", value: { type: "text", value: "Twin Models" } }] }, 422, "invalid_pivot"],
    [restricted, pivot(otherCustomer), 403, "input_forbidden"],
    [broad, { ...pivot(), inputs: multiple([]) }, 422, "invalid_pivot"],
    [broad, { ...pivot(), inputs: multiple([firstCustomer, "999"]) }, 422, "invalid_pivot"],
    [broad, { ...pivot(), inputs: multiple(Array(129).fill(firstCustomer)) }, 422, "invalid_pivot"],
  ]) {
    for (const [path, request] of [[queries, definition], [reports, report(definition)]]) {
      const error = await json(await caller.post(path, request), status);
      assert.equal(error.code, code);
      assert.match(error.details[0].path, /^\/inputs/);
    }
  }

  const allowedPivot = pivot(firstCustomer);
  for (const change of [
    { rows: ["customer_number"] },
    { columns: ["status_id"] },
    { measures: ["COUNT(*)"] },
    { filters: [{ fieldId: "order_number", operator: "isNull" }] },
    { filters: [{ fieldId: "order-number", operator: "equals", value: { type: "integer", value: "18446744073709551616" } }] },
    { filters: [{ fieldId: "status", operator: "greaterThan", value: { type: "member", value: "1" } }] },
  ]) {
    const invalid = { ...allowedPivot, ...change };
    assert.equal((await json(await broad.post(queries, invalid), 422)).code, "invalid_pivot");
    assert.equal((await json(await broad.post(reports, report(invalid)), 422)).code, "invalid_pivot");
  }

  let lastQuery;
  let savedPath;
  for (const [caller, scope] of [[broad, "TRUE"], [restricted, `customer_number IN (${firstCustomer}, ${secondCustomer})`]]) {
    for (const customer of [firstCustomer, secondCustomer]) {
      const { queryId } = await json(await caller.post(queries, pivot(customer)), 202);
      checkGroups(await result(caller, queryId), customer, scope);
    }
    const saved = await json(await caller.post(reports, report(pivot(secondCustomer))), 201);
    savedIds.push(saved.id);
    savedPath = reports + "/" + saved.id;
    assert.deepEqual(await json(await caller.get(savedPath), 200), saved);
    const refresh = await json(await caller.post(savedPath + "/refresh"), 202);
    assert.deepEqual(refresh.report, saved);
    checkGroups(await result(caller, refresh.queryId), secondCustomer, scope);
    lastQuery = queries + "/" + refresh.queryId;
  }

  replacePolicy(JSON.stringify({ fixture: { "fixture-restricted": [firstCustomer] } }));
  assert.equal((await restricted.get(lastQuery)).status, 404);
  assert.equal((await restricted.get(savedPath)).status, 403);
  assert.equal((await restricted.post(savedPath + "/refresh")).status, 403);
  for (const id of [restrictedNested.queryId, restrictedNested.refreshId]) {
    assert.equal((await json(await restricted.get(`${queries}/${id}`), 404)).code, "query_not_found");
  }
  assert.equal((await json(await restricted.post(queries, restrictedNested.definition), 403)).code, "input_forbidden");
  assert.equal((await json(await restricted.post(`${restrictedNested.path}/refresh`), 403)).code, "report_forbidden");
  assert.deepEqual((await json(await restricted.get(members), 200)).members.map(({ id }) => id), [firstCustomer]);

  replacePolicy("{");
  for (const response of [
    await broad.get(catalog), await broad.get(orders), await broad.get(members), await broad.post(queries, pivot(firstCustomer)),
    await broad.post(reports, report(pivot(firstCustomer))), await restricted.get(savedPath), await restricted.post(savedPath + "/refresh"),
  ]) {
    assert.equal((await json(response, 503)).code, "row_policy_unavailable");
  }
  console.log("Matched all nine nested grouping levels on Run and refresh for both analyst roles, plus single-axis and axis-free results. Verified typed input and filter validation, stable paths, and revocation.");
} finally {
  replacePolicy(originalPolicy);
  if (savedIds.length) sql(`DELETE FROM rowframe_reports.saved_reports WHERE id IN (${savedIds.map((id) => `'${id}'`).join(", ")})`);
}
