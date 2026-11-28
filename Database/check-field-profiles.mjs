import assert from "node:assert/strict";
import { execFileSync, spawn } from "node:child_process";
import { once } from "node:events";
import { existsSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { createInterface } from "node:readline";
import { setTimeout as pause } from "node:timers/promises";
import { app, FixtureBrowser, signIn } from "../Identity/fixture-browser.mjs";

const adminConfig = process.env.ROWFRAME_MYSQL_TEST_ADMIN_CNF;
const policyFile = process.env.ROWFRAME_RF12_TEST_POLICY_FILE;
const directory = process.env.ROWFRAME_MYSQL_PROFILE_DIR;
assert.ok(adminConfig && policyFile && directory, "Use the disposable workspace workflow fixture.");
const mysql = process.env.MYSQL_BIN ?? "mysql";
const originalPolicy = readFileSync(policyFile, "utf8");
const testProfile = join(directory, "fixture-test.json");
assert.ok(!existsSync(testProfile));
const shared = "Shared hidden label";
const hiddenIds = ["18446744073709550001", "18446744073709550002"];
const west = "9007199254740993";
const east = "9007199254740995";
const events = "/api/v1/datasets/order-events";
const memberPath = events + "/fields/event-type/members";
const profilePath = events + "/field-profile";
const pivots = "/api/v1/pivots";
const input = (value) => [{ inputId: "selected-region", value: { type: "member", value } }];

async function client(account, workspace) {
  const browser = new FixtureBrowser();
  await signIn(browser, account, workspace);
  const { csrfToken } = await (await browser.request("/api/v1/session")).json();
  const write = (method, path, body, csrf = csrfToken) => browser.request(path, {
    method, headers: { Origin: app, "X-CSRF-Token": csrf, "Content-Type": "application/json" },
    body: JSON.stringify(body),
  });
  return { get: (path) => browser.request(path), post: write.bind(null, "POST"), put: write.bind(null, "PUT") };
}

async function json(response, status, code) {
  assert.equal(response.headers.get("cache-control"), "no-store");
  const body = await response.json();
  assert.equal(response.status, status, JSON.stringify(body));
  if (code) assert.equal(body.code, code, JSON.stringify(body));
  return body;
}

function sql(query) {
  return execFileSync(mysql, [`--defaults-file=${adminConfig}`, "--batch", "--skip-column-names", "--execute", query],
    { encoding: "utf8", timeout: 5_000 }).trim();
}

function replacePolicy(data) {
  writeFileSync(policyFile + ".rf19", data, { mode: 0o600 });
  renameSync(policyFile + ".rf19", policyFile);
}

async function withEventLock(run) {
  const locking = spawn(mysql, [`--defaults-file=${adminConfig}`, "--batch", "--skip-column-names", "--unbuffered"],
    { stdio: ["pipe", "pipe", "inherit"] });
  const closed = once(locking, "close");
  const output = createInterface({ input: locking.stdout });
  try {
    const marker = Promise.race([
      once(output, "line").then(([line]) => line),
      closed.then(() => { throw new Error("MySQL closed before locking the fixture."); }),
      pause(5_000, "lock timeout", { ref: false }),
    ]);
    locking.stdin.write("SET SESSION lock_wait_timeout = 3; LOCK TABLES rowframe_fixture.order_events WRITE; SELECT 'locked';\n");
    assert.equal(await marker, "locked");
    return await run();
  } finally {
    locking.stdin.end("UNLOCK TABLES;\n");
    await closed;
    output.close();
  }
}

async function result(caller, pivot) {
  const { queryId } = await json(await caller.post(pivots, pivot), 202);
  for (let i = 0; i < 60; i++) {
    const state = await json(await caller.get(`${pivots}/${queryId}`), 200);
    if (state.status === "completed" || state.status === "failed") return state;
    await pause(50);
  }
  assert.fail("The pivot did not finish.");
}

const scopedProfile = (inputs) => ({ inputs, fieldIds: ["event-type", "region"] });

try {
  const broad = await client("fixture-analyst");
  const restricted = await client("fixture-restricted");
  const viewer = await client("fixture-viewer");

  await json(await broad.post(profilePath, scopedProfile(input(east)), ""), 403, "csrf_invalid");
  await json(await broad.post(memberPath, { inputs: input(east) }, ""), 403, "csrf_invalid");
  await json(await viewer.post(profilePath, scopedProfile(input(east))), 403, "dataset_forbidden");
  await json(await broad.post(profilePath, scopedProfile([])), 422, "invalid_pivot");
  await json(await broad.post(memberPath, { inputs: [] }), 422, "invalid_pivot");
  await json(await restricted.post(profilePath, scopedProfile(input(east))), 403, "input_forbidden");
  await json(await restricted.post(memberPath, { inputs: input(east), q: shared }), 403, "input_forbidden");
  for (const fieldIds of [[], ["region", "region"], Array.from({ length: 9 }, (_, i) => `field-${i}`)]) {
    await json(await broad.post(profilePath, { fieldIds, inputs: input(east) }), 422, "invalid_profile_fields");
  }
  await json(await restricted.post("/api/v1/datasets/order-lines/field-profile", { fieldIds: ["channel"], inputs: [] }),
    422, "invalid_profile_fields");

  assert.equal(sql(`SELECT COUNT(DISTINCT event_type_id) FROM rowframe_fixture.order_events WHERE territory_id = ${east}`), "1251");
  const wide = await json(await broad.post(profilePath, scopedProfile(input(east))), 200);
  assert.equal(wide.status, "available");
  assert.equal(wide.rowBudget, 1000);
  assert.equal(wide.sampleSize, 1000);
  assert.equal(wide.detailColumnLimit, 99);
  assert.deepEqual(wide.fields, [
    { fieldId: "event-type", sampledDistinctCount: 1000, estimatedColumns: 1000 },
    { fieldId: "region", sampledDistinctCount: 1, estimatedColumns: 1 },
  ]);
  const westProfile = await json(await restricted.post(profilePath, scopedProfile(input(west))), 200);
  assert.deepEqual(westProfile, await json(await broad.post(profilePath, scopedProfile(input(west))), 200));
  assert.equal(westProfile.sampleSize, 3);
  assert.deepEqual(westProfile.fields.map(({ sampledDistinctCount }) => sampledDistinctCount), [2, 1]);
  assert.deepEqual(await json(await restricted.post(memberPath, { inputs: input(west), q: shared }), 200), { members: [] });
  assert.deepEqual(await json(await restricted.get(memberPath + "?q=hidden"), 200), { members: [] });

  const list = await json(await broad.post(memberPath, { inputs: input(east), limit: 25 }), 200);
  assert.equal(list.members.length, 25);
  assert.ok(list.nextCursor);
  const search = { inputs: input(east), q: shared, limit: 1 };
  const first = await json(await broad.post(memberPath, search), 200);
  assert.deepEqual(first.members, [{ id: hiddenIds[0], label: shared, value: { type: "member", value: hiddenIds[0] } }]);
  assert.ok(first.nextCursor);
  const second = await json(await broad.post(memberPath, { ...search, cursor: first.nextCursor }), 200);
  assert.deepEqual(second, { members: [{ id: hiddenIds[1], label: shared, value: { type: "member", value: hiddenIds[1] } }] });
  const byId = await json(await broad.post(memberPath, { ...search, q: hiddenIds[1] }), 200);
  assert.deepEqual(byId, second);
  await json(await broad.post(memberPath, { ...search, inputs: input(west), cursor: first.nextCursor }), 400, "invalid_member_search");
  const anotherSession = await client("fixture-analyst");
  await json(await anotherSession.post(memberPath, { ...search, cursor: first.nextCursor }), 400, "invalid_member_search");

  const pivot = { datasetId: "order-events", rows: [], columns: ["event-type"], measures: ["row-count"], filters: [], inputs: input(east) };
  const oversized = await result(broad, pivot);
  assert.equal(oversized.error.code, "result_too_large");
  assert.equal(oversized.result, undefined);
  const narrowed = await result(broad, { ...pivot, filters: [
    { fieldId: "event-type", operator: "oneOf", values: [...first.members, ...second.members].map(({ value }) => value) },
  ] });
  assert.equal(narrowed.status, "completed");
  assert.deepEqual(narrowed.result.columns.map(({ members }) => [members[0].memberId, members[0].label]),
    hiddenIds.map((id) => [id, shared]));
  assert.equal(narrowed.result.totals.at(-1).values[0].value, "2");

  const idsThrough = (upper) => [{ fieldId: "event-id", operator: "between",
    lower: { type: "integer", value: "10001" }, upper: { type: "integer", value: upper } }];
  const flatFifty = await result(broad, { ...pivot, filters: idsThrough("10050") });
  assert.equal(flatFifty.status, "completed");
  assert.equal(flatFifty.result.columns.length, 50);
  const nested = { ...pivot, columns: ["event-type", "event-id"] };
  const nestedFortyNine = await result(broad, { ...nested, filters: idsThrough("10049") });
  assert.equal(nestedFortyNine.status, "completed");
  assert.equal(nestedFortyNine.result.hierarchy.columnPaths.length, 99);
  const nestedFifty = await result(broad, { ...nested, filters: idsThrough("10050") });
  assert.equal(nestedFifty.status, "failed");
  assert.equal(nestedFifty.error.code, "result_too_large");
  assert.equal(nestedFifty.result, undefined);

  replacePolicy(JSON.stringify({ fixture: { "fixture-analyst": [east] } }));
  await json(await broad.post(memberPath, { ...search, cursor: first.nextCursor }), 400, "invalid_member_search");
  replacePolicy(originalPolicy);

  await withEventLock(async () => {
    const started = performance.now();
    const result = await json(await broad.post(profilePath, scopedProfile(input(east))), 200);
    assert.deepEqual(result, { status: "unavailable", rowBudget: 1000, reason: "timeout" });
    assert.ok(performance.now() - started < 5000, "The profiling request should time out while the lock is still held.");
  });

  const operator = await client("fixture-test-admin", "fixture-test");
  const testAnalyst = await client("fixture-analyst", "fixture-test");
  const connection = "/api/v1/workspaces/fixture-test/connection";
  const { profile } = await json(await operator.get(connection), 200);
  await json(await operator.put(connection, { ...profile, allowedSchemas: ["rowframe_catalog"] }), 200);
  const discovered = (await json(await testAnalyst.get("/api/v1/datasets"), 200)).datasets
    .find(({ label }) => label === "rowframe_catalog.inspections");
  assert.ok(discovered);
  const source = `/api/v1/datasets/${discovered.id}`;
  const { fields } = await json(await testAnalyst.get(source), 200);
  const reference = fields.find(({ label }) => label === "reference").id;
  const observed = await json(await testAnalyst.post(source + "/field-profile", { fieldIds: [reference], inputs: [] }), 200);
  assert.equal(observed.sampleSize, 3);
  assert.equal(observed.fields[0].sampledDistinctCount, 2, "NULL occupies a separate pivot axis position.");
  const text = await json(await testAnalyst.post(`${source}/fields/${reference}/members`, { q: "West", inputs: [] }), 200);
  assert.deepEqual(text.members, [{ id: "text.V2VzdA", label: "West", value: { type: "text", value: "West" } }]);
  const inspection = fields.find(({ label }) => label === "inspection_id").id;
  const inspectionPath = `${source}/fields/${inspection}/members`;
  const firstInspection = await json(await testAnalyst.post(inspectionPath, { inputs: [], limit: 1 }), 200);
  assert.ok(firstInspection.nextCursor);
  sql("ALTER TABLE rowframe_catalog.inspections ADD COLUMN rf19_revision_marker TINYINT");
  try {
    await json(await testAnalyst.post(inspectionPath, { inputs: [], limit: 1, cursor: firstInspection.nextCursor }),
      400, "invalid_member_search");
  } finally {
    sql("ALTER TABLE rowframe_catalog.inspections DROP COLUMN rf19_revision_marker");
  }

  console.log("Verified bounded, input-scoped profiling, paginated filters, restricted access, and Run limits.");
} finally {
  if (readFileSync(policyFile, "utf8") !== originalPolicy) replacePolicy(originalPolicy);
  rmSync(testProfile, { force: true });
}
