import assert from "node:assert/strict";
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
const events = catalog + "/order-events";
const members = events + "/fields/region/members";
const queries = "/api/v1/pivots";
const reports = "/api/v1/reports";
const [westA, westB, east] = ["9007199254740993", "9007199254740994", "9007199254740995"];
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
  datasetId: "order-events", rows: ["region"], columns: ["event-type"], measures: ["row-count"], filters: [],
  inputs: value ? [{ inputId: "selected-region", value: { type: "member", value } }] : [],
});
const report = (definition) => ({
  name: "RF16 Order events", definition: {
    formatVersion: 1, pivot: definition, display: { memberLabels: "both", measureAxis: "columns", excludeZeros: false },
  },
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

function checkGroups(actual, region, scope = "TRUE") {
  assert.deepEqual(actual.measures.map(({ id, valueType }) => [id, valueType]), [["row-count", "integer"]]);
  const expected = [[1, 1], [1, 0], [0, 1], [0, 0]].flatMap(([row, column]) => {
    const keys = [...(row ? ["territory_id"] : []), ...(column ? ["event_type_id"] : [])];
    return sql(`SELECT ${row ? "territory_id" : "NULL"}, ${column ? "event_type_id" : "NULL"}, COUNT(*)
      FROM rowframe_fixture.approved_order_events WHERE territory_id IN (${[].concat(region).join(", ")}) AND ${scope}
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
    assert.deepEqual((await json(await caller.get(catalog), 200)).datasets.map(({ id }) => id), ["order-lines", "order-events"]);
    const metadata = await json(await caller.get(events), 200);
    assert.equal(metadata.grain, "One row per order event");
    assert.ok(metadata.revision);
    assert.deepEqual(metadata.fields.map(({ id, format }) => [id, format]), [
      ["region", "member"], ["event-type", "member"], ["event-id", "integer"], ["region-name", "text"],
    ]);
    assert.deepEqual(metadata.measures, [{
      id: "row-count", label: "Row count", aggregation: "rowCount", format: "integer", unit: "rows",
      validRollups: ["rowTotal", "columnTotal", "grandTotal"],
    }]);
    assert.deepEqual(metadata.inputs, [{ id: "selected-region", label: "Region", valueType: "member", required: true, memberFieldId: "region", kind: "members" }]);
  }
  assert.deepEqual((await json(await restricted.get(members), 200)).members.map(({ id }) => id), [westA, westB]);
  assert.deepEqual((await json(await broad.get(members), 200)).members.map(({ id }) => id), [westA, westB, east]);
  assert.equal((await json(await viewer.get(events), 403)).code, "dataset_forbidden");
  const { nextCursor } = await json(await broad.get(members + "?limit=1"), 200);
  assert.ok(nextCursor);
  assert.equal((await broad.get(catalog + "/order-lines/fields/region/members?cursor=" + encodeURIComponent(nextCursor))).status, 400);

  const multiple = (regions) => [{ inputId: "selected-region", values: regions.map((value) => ({ type: "member", value })) }];
  const scopedEvents = events + "/fields/event-type/members";
  const pathKeys = (paths) => paths.filter((path) => path.members.some(({ memberId }) => memberId === westA || memberId === westB))
    .map(({ key }) => key).sort();
  let broadKeys;
  for (const [caller, regions] of [[broad, [westA, westB, east]], [restricted, [westA, westB]]]) {
    const definition = { ...pivot(), rows: ["region-name", "region"], columns: ["event-type", "event-id"], inputs: multiple(regions),
      filters: [{ fieldId: "event-type", operator: "oneOf", values: ["1", "2"].map((value) => ({ type: "member", value })) }] };
    const { queryId } = await json(await caller.post(queries, definition), 202);
    const nested = await result(caller, queryId);
    compareHierarchy(nested, {
      rows: ["BINARY territory_name", "territory_id"], columns: ["event_type_id", "event_id"], measures: ["COUNT(*)"],
      source: `rowframe_fixture.approved_order_events WHERE territory_id IN (${regions.join(", ")}) AND event_type_id IN (1, 2)`,
      sql: (statement) => sql(statement).map(([line]) => line),
    });
    const repeated = nested.hierarchy.rowPaths.filter(({ level, members }) => level === 2 && members[1].label === "West");
    assert.equal(repeated.length, 2);
    if (caller === broad) broadKeys = pathKeys(nested.hierarchy.rowPaths);
    else {
      assert.deepEqual(pathKeys(nested.hierarchy.rowPaths), broadKeys);
      assert.ok(!nested.hierarchy.rowPaths.some(({ members }) => members.some(({ memberId }) => memberId === east)));
    }
  }
  for (const [caller, regions] of [[broad, [westA, east]], [restricted, [westA, westB]]]) {
    const inputs = multiple(regions);
    const query = { ...pivot(), inputs };
    const run = await json(await caller.post(queries, query), 202);
    checkGroups(await result(caller, run.queryId), regions);
    const saved = await json(await caller.post(reports, report(query)), 201);
    savedIds.push(saved.id);
    assert.deepEqual((await json(await caller.get(`${reports}/${saved.id}`), 200)).definition.pivot, query);
    const refreshed = await json(await caller.post(`${reports}/${saved.id}/refresh`), 202);
    checkGroups(await result(caller, refreshed.queryId), regions);
    const first = await json(await caller.post(members, { inputs, limit: 1 }), 200);
    assert.equal(first.members[0].id, regions[0]);
    assert.ok(first.nextCursor);
    const second = await json(await caller.post(members, { inputs, limit: 1, cursor: first.nextCursor }), 200);
    assert.equal(second.members[0].id, regions[1]);
    assert.equal(second.nextCursor, undefined);
    await json(await caller.post(members, { inputs: multiple([westA]), limit: 1, cursor: first.nextCursor }), 400);
  }
  const types = await json(await broad.post(scopedEvents, { inputs: multiple([westA, east]) }), 200);
  assert.deepEqual(types.members.map(({ id }) => id), ["1", "2"]);
  for (const path of [queries, scopedEvents]) {
    const inputs = multiple([westA, east]);
    const denied = await json(await restricted.post(path, path === queries ? { ...pivot(), inputs } : { inputs }), 403);
    assert.equal(denied.code, "input_forbidden");
    assert.equal(denied.details[0].path, "/inputs/0");
  }

  for (const [caller, definition, status, code] of [
    [broad, pivot(), 422, "invalid_pivot"],
    [broad, pivot("12.5"), 422, "invalid_pivot"],
    [broad, pivot("999"), 422, "invalid_pivot"],
    [broad, { ...pivot(), inputs: [{ inputId: "selected-region", value: { type: "text", value: "West" } }] }, 422, "invalid_pivot"],
    [restricted, pivot(east), 403, "input_forbidden"],
    [broad, { ...pivot(), inputs: multiple([]) }, 422, "invalid_pivot"],
    [broad, { ...pivot(), inputs: multiple([westA, "999"]) }, 422, "invalid_pivot"],
    [broad, { ...pivot(), inputs: multiple(Array(129).fill(westA)) }, 422, "invalid_pivot"],
  ]) {
    for (const [path, request] of [[queries, definition], [reports, report(definition)]]) {
      const error = await json(await caller.post(path, request), status);
      assert.equal(error.code, code);
      assert.match(error.details[0].path, /^\/inputs/);
    }
  }

  const bare = { ...pivot(westA), rows: [], columns: [] };
  const bareRun = await json(await broad.post(queries, bare), 202);
  const bareGrid = await result(broad, bareRun.queryId);
  assert.deepEqual(bareGrid.cells, [{ row: 0, column: 0, values: [{ type: "integer", value: "3" }] }]);

  let lastQuery;
  let savedPath;
  for (const [caller, scope] of [[broad, "TRUE"], [restricted, `territory_id IN (${westA}, ${westB})`]]) {
    for (const region of [westA, westB]) {
      const { queryId } = await json(await caller.post(queries, pivot(region)), 202);
      checkGroups(await result(caller, queryId), region, scope);
    }
    const saved = await json(await caller.post(reports, report(pivot(westB))), 201);
    savedIds.push(saved.id);
    savedPath = reports + "/" + saved.id;
    assert.deepEqual(await json(await caller.get(savedPath), 200), saved);
    const refresh = await json(await caller.post(savedPath + "/refresh"), 202);
    assert.deepEqual(refresh.report, saved);
    checkGroups(await result(caller, refresh.queryId), westB, scope);
    lastQuery = queries + "/" + refresh.queryId;
  }

  replacePolicy(JSON.stringify({ fixture: { "fixture-restricted": [westA] } }));
  assert.equal((await restricted.get(lastQuery)).status, 404);
  assert.equal((await restricted.get(savedPath)).status, 403);
  assert.equal((await restricted.post(savedPath + "/refresh")).status, 403);
  assert.deepEqual((await json(await restricted.get(members), 200)).members.map(({ id }) => id), [westA]);

  replacePolicy("{");
  for (const response of [
    await broad.get(catalog), await broad.get(events), await broad.get(members), await broad.post(queries, pivot(westA)),
    await broad.post(reports, report(pivot(westA))), await restricted.get(savedPath), await restricted.post(savedPath + "/refresh"),
  ]) {
    assert.equal((await json(response, 503)).code, "row_policy_unavailable");
  }
  console.log("Verified scalar and multi-member inputs, scoped member pages, denied selections, SQL detail and totals, and saved-report refresh.");
} finally {
  replacePolicy(originalPolicy);
  if (savedIds.length) sql(`DELETE FROM rowframe_reports.saved_reports WHERE id IN (${savedIds.map((id) => `'${id}'`).join(", ")})`);
}
