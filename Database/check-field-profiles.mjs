//
//  check-field-profiles.mjs
//  RowFrame
//
//  Copyright (c) 2026 Jerry Hale.
//
//  This file is part of RowFrame and is licensed under the GNU Affero
//  General Public License, version 3 only. See LICENSE for the full text.
//
//  SPDX-License-Identifier: AGPL-3.0-only
//

// Check member profiling and paging under input filters, access restrictions, and query limits.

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
const scopedCustomer = "124";
const otherCustomer = "145";
const events = "/api/v1/datasets/orders";
const memberPath = events + "/fields/status/members";
const profilePath = events + "/field-profile";
const pivots = "/api/v1/pivots";
const input = (value) => [{ inputId: "selected-customer", value: { type: "member", value } }];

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

async function withOrderLock(run) {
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
    locking.stdin.write("SET SESSION lock_wait_timeout = 3; LOCK TABLES rowframe_fixture_cases.orders WRITE; SELECT 'locked';\n");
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

const scopedProfile = (inputs) => ({ inputs, fieldIds: ["status", "customer"] });

try {
  const broad = await client("fixture-analyst");
  const restricted = await client("fixture-restricted");
  const viewer = await client("fixture-viewer");

  await json(await broad.post(profilePath, scopedProfile(input(otherCustomer)), ""), 403, "csrf_invalid");
  await json(await broad.post(memberPath, { inputs: input(otherCustomer) }, ""), 403, "csrf_invalid");
  await json(await viewer.post(profilePath, scopedProfile(input(otherCustomer))), 403, "dataset_forbidden");
  await json(await broad.post(profilePath, scopedProfile([])), 422, "invalid_pivot");
  await json(await broad.post(memberPath, { inputs: [] }), 422, "invalid_pivot");
  await json(await restricted.post(profilePath, scopedProfile(input(otherCustomer))), 403, "input_forbidden");
  await json(await restricted.post(memberPath, { inputs: input(otherCustomer), q: shared }), 403, "input_forbidden");
  for (const fieldIds of [[], ["customer", "customer"], Array.from({ length: 9 }, (_, i) => `field-${i}`)]) {
    await json(await broad.post(profilePath, { fieldIds, inputs: input(otherCustomer) }), 422, "invalid_profile_fields");
  }
  await json(await restricted.post("/api/v1/datasets/order-details/field-profile", { fieldIds: ["product-line"], inputs: [] }),
    422, "invalid_profile_fields");

  assert.equal(sql(`SELECT COUNT(DISTINCT status_id) FROM rowframe_fixture_cases.orders WHERE customer_number = ${otherCustomer}`), "1251");
  const wide = await json(await broad.post(profilePath, scopedProfile(input(otherCustomer))), 200);
  assert.equal(wide.status, "available");
  assert.equal(wide.rowBudget, 1000);
  assert.equal(wide.sampleSize, 1000);
  assert.equal(wide.detailColumnLimit, 99);
  assert.deepEqual(wide.fields, [
    { fieldId: "status", sampledDistinctCount: 1000, estimatedColumns: 1000 },
    { fieldId: "customer", sampledDistinctCount: 1, estimatedColumns: 1 },
  ]);
  const scopedCustomerProfile = await json(await restricted.post(profilePath, scopedProfile(input(scopedCustomer))), 200);
  assert.deepEqual(scopedCustomerProfile, await json(await broad.post(profilePath, scopedProfile(input(scopedCustomer))), 200));
  assert.equal(scopedCustomerProfile.sampleSize, 3);
  assert.deepEqual(scopedCustomerProfile.fields.map(({ sampledDistinctCount }) => sampledDistinctCount), [2, 1]);
  assert.deepEqual(await json(await restricted.post(memberPath, { inputs: input(scopedCustomer), q: shared }), 200), { members: [] });
  assert.deepEqual(await json(await restricted.get(memberPath + "?q=hidden"), 200), { members: [] });

  const list = await json(await broad.post(memberPath, { inputs: input(otherCustomer), limit: 25 }), 200);
  assert.equal(list.members.length, 25);
  assert.ok(list.nextCursor);
  const search = { inputs: input(otherCustomer), q: shared, limit: 1 };
  const first = await json(await broad.post(memberPath, search), 200);
  assert.deepEqual(first.members, [{ id: hiddenIds[0], label: shared, value: { type: "member", value: hiddenIds[0] } }]);
  assert.ok(first.nextCursor);
  const second = await json(await broad.post(memberPath, { ...search, cursor: first.nextCursor }), 200);
  assert.deepEqual(second, { members: [{ id: hiddenIds[1], label: shared, value: { type: "member", value: hiddenIds[1] } }] });
  const byId = await json(await broad.post(memberPath, { ...search, q: hiddenIds[1] }), 200);
  assert.deepEqual(byId, second);
  await json(await broad.post(memberPath, { ...search, inputs: input(scopedCustomer), cursor: first.nextCursor }), 400, "invalid_member_search");
  const anotherSession = await client("fixture-analyst");
  await json(await anotherSession.post(memberPath, { ...search, cursor: first.nextCursor }), 400, "invalid_member_search");

  const pivot = { datasetId: "orders", rows: [], columns: ["status"], measures: ["row-count"], filters: [], inputs: input(otherCustomer) };
  const oversized = await result(broad, pivot);
  assert.equal(oversized.error.code, "result_too_large");
  assert.equal(oversized.result, undefined);
  const narrowed = await result(broad, { ...pivot, filters: [
    { fieldId: "status", operator: "oneOf", values: [...first.members, ...second.members].map(({ value }) => value) },
  ] });
  assert.equal(narrowed.status, "completed");
  assert.deepEqual(narrowed.result.columns.map(({ members }) => [members[0].memberId, members[0].label]),
    hiddenIds.map((id) => [id, shared]));
  assert.equal(narrowed.result.totals.at(-1).values[0].value, "2");

  const idsThrough = (upper) => [{ fieldId: "order-number", operator: "between",
    lower: { type: "integer", value: "10001" }, upper: { type: "integer", value: upper } }];
  const flatFifty = await result(broad, { ...pivot, filters: idsThrough("10050") });
  assert.equal(flatFifty.status, "completed");
  assert.equal(flatFifty.result.columns.length, 50);
  const nested = { ...pivot, columns: ["status", "order-number"] };
  const nestedFortyNine = await result(broad, { ...nested, filters: idsThrough("10049") });
  assert.equal(nestedFortyNine.status, "completed");
  assert.equal(nestedFortyNine.result.hierarchy.columnPaths.length, 99);
  const nestedFifty = await result(broad, { ...nested, filters: idsThrough("10050") });
  assert.equal(nestedFifty.status, "failed");
  assert.equal(nestedFifty.error.code, "result_too_large");
  assert.equal(nestedFifty.result, undefined);

  replacePolicy(JSON.stringify({ fixture: { "fixture-analyst": [otherCustomer] } }));
  await json(await broad.post(memberPath, { ...search, cursor: first.nextCursor }), 400, "invalid_member_search");
  replacePolicy(originalPolicy);

  await withOrderLock(async () => {
    const started = performance.now();
    const result = await json(await broad.post(profilePath, scopedProfile(input(otherCustomer))), 200);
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
