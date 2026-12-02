//
//  check-pivots.mjs
//  RowFrame
//
//  Copyright (c) 2026 Jerry Hale.
//
//  This file is part of RowFrame and is licensed under the GNU Affero
//  General Public License, version 3 only. See LICENSE for the full text.
//
//  SPDX-License-Identifier: AGPL-3.0-only
//

// Compare pivot cells with SQL and exercise member paging and changes to session or source access.

import assert from "node:assert/strict";
import { execFileSync, spawn } from "node:child_process";
import { randomUUID } from "node:crypto";
import { once } from "node:events";
import { mkdtempSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { createInterface } from "node:readline";
import { setTimeout as pause } from "node:timers/promises";
import { app, FixtureBrowser, signIn } from "../Identity/fixture-browser.mjs";
import { assertTerminal, diagnosticLog, pivotDiagnostics, serverID } from "./pivot-diagnostic-fixture.mjs";

const queryPath = "/api/v1/pivots";
const memberPath = "/api/v1/datasets/order-details/fields/customer/members";
const definition = {
  datasetId: "order-details",
  rows: ["customer"],
  columns: ["product-line"],
  measures: ["sum-line-amount", "row-count"],
  filters: [],
  inputs: [],
};
const mysql = process.env.MYSQL_BIN ?? "mysql";
const scratch = mkdtempSync(join(tmpdir(), "rowframe-pivots-"));
const queryConfig = join(scratch, "query.cnf");
const connectionFlags = [
  `--defaults-file=${queryConfig}`, "--protocol=TCP", "--ssl-mode=VERIFY_IDENTITY", "--connect-timeout=3",
  `--host=${process.env.ROWFRAME_MYSQL_HOST ?? "127.0.0.1"}`,
  `--port=${process.env.ROWFRAME_MYSQL_PORT ?? "3306"}`,
  `--ssl-ca=${process.env.ROWFRAME_MYSQL_CA ?? ".mysql/tls/ca.pem"}`,
  "--batch", "--skip-column-names",
];

function sql(statement) {
  return execFileSync(mysql, [...connectionFlags, "--execute", statement], { encoding: "utf8", timeout: 5_000 })
    .trimEnd().split("\n").filter(Boolean).map((row) => row.split("\t"));
}

async function until(check, timeout, description) {
  const end = performance.now() + timeout;
  while (performance.now() < end) {
    const instance = await check();
    if (instance) return instance;
    await pause(30);
  }
  assert.fail(description);
}

async function client(account, workspace) {
  const browser = new FixtureBrowser();
  await signIn(browser, account, workspace);
  const session = await (await browser.request("/api/v1/session")).json();
  const headers = { Origin: app, "X-CSRF-Token": session.csrfToken };
  return {
    browser,
    start: (body = definition, scope) => browser.request(queryPath, {
      method: "POST", headers: { ...headers, "Content-Type": "application/json", ...(scope === undefined ? {} : { "X-RowFrame-Report-Scope": scope }) },
      body: JSON.stringify(body),
    }),
    state: (id) => browser.request(`${queryPath}/${id}`),
    verify: (id, proof, body = definition) => browser.request(`${queryPath}/${id}/verify-result`, {
      method: "POST", headers: { ...headers, "Content-Type": "application/json" },
      body: JSON.stringify({ proof, definition: body }),
    }),
    cancel: (id) => browser.request(`${queryPath}/${id}`, { method: "DELETE", headers }),
    signOut: () => browser.request("/api/v1/session/sign-out", { method: "POST", headers }),
  };
}

async function start(owner, body = definition, scope) {
  const receipt = await owner.start(body, scope);
  assert.equal(receipt.status, 202);
  const queued = await receipt.json();
  assert.equal(queued.status, "queued");
  assert.ok(queued.queryId);
  return queued.queryId;
}

async function state(owner, id) {
  const response = await owner.state(id);
  assert.equal(response.status, 200);
  return response.json();
}

function finalState(owner, id) {
  return until(async () => {
    const query = await state(owner, id);
    return ["completed", "cancelled", "failed"].includes(query.status) ? query : undefined;
  }, 8_000, "Query did not reach a terminal state");
}

function assertResult(query, expected) {
  assert.equal(query.status, "completed", JSON.stringify(query.error));
  const { rows, columns, measures, cells } = query.result;
  assert.deepEqual(measures.map(({ id, valueType }) => [id, valueType]), [
    ["sum-line-amount", "decimal"], ["row-count", "integer"],
  ]);
  const actual = cells.map(({ row, column, values }) => [
    rows[row].members[0].memberId, rows[row].members[0].label,
    columns[column].members[0].memberId, columns[column].members[0].label,
    ...values.map(({ value }) => value),
  ]);
  assert.deepEqual(actual, expected);
}

const baselineSQL = `
  SELECT customer_number, customer_name, product_line_id, product_line, SUM(line_amount), COUNT(*)
  FROM rowframe_fixture.approved_order_details
  GROUP BY customer_number, customer_name, product_line_id, product_line
  ORDER BY customer_number, product_line_id
`;

function runningMySQL() {
  return sql("SHOW FULL PROCESSLIST").find((row) => row[7]?.includes("FROM `rowframe_fixture`.`approved_order_details`"));
}

async function withFixtureLock(adminConfig, run) {
  const locking = spawn(mysql, [
    `--defaults-file=${adminConfig}`, "--protocol=SOCKET", "--batch", "--skip-column-names", "--unbuffered",
  ], { stdio: ["pipe", "pipe", "inherit"] });
  const closed = once(locking, "close");
  const output = createInterface({ input: locking.stdout });
  try {
    const marker = Promise.race([
      once(output, "line").then(([line]) => line),
      closed.then(() => { throw new Error("MySQL administrator connection closed before locking the fixture"); }),
      pause(5_000, "lock timeout", { ref: false }),
    ]);
    locking.stdin.write("SET SESSION lock_wait_timeout = 3; LOCK TABLES rowframe_fixture_cases.orderdetails WRITE; SELECT 'locked';\n");
    assert.equal(await marker, "locked");
    return await run();
  } finally {
    locking.stdin.end("UNLOCK TABLES;\n");
    await closed;
    output.close();
  }
}

async function verifyInterruption(owner, adminConfig, expected) {
  const { cancelled, elapsed } = await withFixtureLock(adminConfig, async () => {
    const began = performance.now();
    const id = await start(owner);
    const [thread] = await until(runningMySQL, 1_000, "Pivot work did not appear in the MySQL process list");
    assert.equal((await state(owner, id)).status, "running");
    const cancel = await owner.cancel(id);
    assert.equal(cancel.status, 204);
    const requestId = cancel.headers.get("X-Request-ID") ?? "";
    await until(() => !sql("SHOW FULL PROCESSLIST").some(([id]) => id === thread), 1_200,
      "Cancelled work remained active in MySQL");
    const elapsed = Math.round(performance.now() - began);
    assert.ok(elapsed < 1_800, "MySQL work stopped too late to distinguish cancellation from the two-second timeout");
    assert.deepEqual(await state(owner, id), { queryId: id, status: "cancelled" });
    assert.equal((await owner.cancel(id)).status, 204);
    if (diagnosticLog) {
      assert.match(requestId, serverID);
      const { scoped, outcome } = assertTerminal(pivotDiagnostics(), id, "cancelled", "requested");
      assert.deepEqual(scoped.find((event) => event.request_id === requestId), {
        event: "cancel", operation: "cancel", query_id: id, request_id: requestId,
      });
      assert.equal(outcome.counts, undefined);
    }
    return { cancelled: id, elapsed };
  });
  assertResult(await finalState(owner, await start(owner)), expected);
  assert.deepEqual(await state(owner, cancelled), { queryId: cancelled, status: "cancelled" });
  console.log(`Cancelled a blocked pivot. MySQL work stopped within ${elapsed} ms of submission while the lock was still held.`);

  await withFixtureLock(adminConfig, async () => {
    const started = performance.now();
    const id = await start(owner);
    await until(runningMySQL, 1_000, "Timeout probe did not appear in MySQL");
    const expired = await finalState(owner, id);
    assert.equal(expired.status, "failed");
    assert.equal(expired.error.code, "query_timeout");
    assert.ok(!Object.hasOwn(expired, "result"));
    const elapsed = performance.now() - started;
    assert.ok(elapsed >= 1_800 && elapsed < 6_000, `MySQL timeout took ${Math.round(elapsed)} ms`);
    if (diagnosticLog) {
      const { outcome } = assertTerminal(pivotDiagnostics(), id, "failed", "databaseTimeout");
      assert.equal(outcome.counts, undefined);
      assert.ok(outcome.execution_ms >= 1_800 && outcome.execution_ms < 6_000);
    }
  });
  assertResult(await finalState(owner, await start(owner)), expected);
  console.log("Verified the server-side metadata-lock timeout and successful recovery.");

  const fillSlots = () => Promise.all(Array.from({ length: 8 }, () => start(owner, definition, randomUUID())));
  await withFixtureLock(adminConfig, async () => {
    const ids = await fillSlots();
    assert.equal(new Set(ids).size, 8);
    const ninth = await owner.start(definition, randomUUID());
    assert.equal(ninth.status, 503);
    assert.equal((await ninth.json()).code, "query_busy");
    const members = await owner.browser.request(memberPath);
    assert.equal(members.status, 503);
    assert.equal((await members.json()).code, "query_busy");
    for (const query of await Promise.all(ids.map((id) => finalState(owner, id)))) {
      assert.equal(query.status, "failed");
      assert.equal(query.error.code, "query_timeout");
      assert.equal(query.result, undefined);
    }
  });
  const recovered = await withFixtureLock(adminConfig, fillSlots);
  for (const result of await Promise.all(recovered.map((id) => finalState(owner, id)))) assertResult(result, expected);
  console.log("Verified all eight timed-out reads release their slots and a new batch completes.");

  const { previous, next } = await withFixtureLock(adminConfig, async () => {
    const previous = await start(owner);
    await until(runningMySQL, 1_000, "Superseded query did not appear in MySQL");
    const next = await start(owner);
    assert.deepEqual(await state(owner, previous), { queryId: previous, status: "cancelled" });
    return { previous, next };
  });
  assertResult(await finalState(owner, next), expected);
  assert.deepEqual(await state(owner, previous), { queryId: previous, status: "cancelled" });
  if (diagnosticLog) assertTerminal(pivotDiagnostics(), previous, "cancelled", "superseded");
  console.log("Verified a superseded pivot never publishes a result and its replacement completes.");

  const scopeA = "1c8c98fe-ce82-44f8-9b16-718d7a664f28";
  const scopeB = "4690c57e-c322-4480-beb0-58120cf01197";
  const malformed = await owner.start(definition, "report-scope");
  assert.equal(malformed.status, 400);
  assert.equal((await malformed.json()).code, "invalid_report_scope");
  const scoped = (scope) => start(owner, definition, scope);
  const [replacement, latestUnscoped] = await withFixtureLock(adminConfig, async () => {
    const a = await scoped(scopeA);
    const b = await scoped(scopeB);
    const originalUnscoped = await start(owner);
    const replacement = await scoped(scopeA);
    const latestUnscoped = await start(owner);
    assert.equal((await state(owner, a)).status, "cancelled");
    assert.equal((await state(owner, originalUnscoped)).status, "cancelled");
    assert.ok(["queued", "running"].includes((await state(owner, b)).status));
    assert.equal((await owner.cancel(b)).status, 204);
    assert.ok(["queued", "running"].includes((await state(owner, replacement)).status));
    assert.ok(["queued", "running"].includes((await state(owner, latestUnscoped)).status));
    return [replacement, latestUnscoped];
  });
  assertResult(await finalState(owner, replacement), expected);
  assertResult(await finalState(owner, latestUnscoped), expected);
  console.log("Verified report-scoped supersession and cancellation alongside legacy unscoped pivots.");

  const leaving = await client("fixture-analyst");
  await withFixtureLock(adminConfig, async () => {
    const id = await start(leaving);
    const [thread] = await until(runningMySQL, 1_000, "Session-end probe did not start in MySQL");
    assert.equal((await leaving.signOut()).status, 204);
    await until(() => !sql("SHOW FULL PROCESSLIST").some(([id]) => id === thread), 1_200,
      "Signed-out work remained active in MySQL");
    assert.equal((await leaving.state(id)).status, 401);
    if (diagnosticLog) assertTerminal(pivotDiagnostics(), id, "cancelled", "sessionEnded");
  });
  console.log("Verified sign-out stops the session's blocked read.");
}

async function verifyResultProof(adminConfig) {
  const owner = await client("fixture-analyst");
  const anotherSession = await client("fixture-analyst");
  const peer = await client("fixture-peer");
  const anotherWorkspace = await client("fixture-analyst", "fixture-test");
  const id = await start(owner);
  const completed = await finalState(owner, id);
  assert.equal(completed.status, "completed");
  const proof = completed.resultProof;
  assert.ok(proof);
  assert.equal((await state(owner, id)).resultProof, proof);
  const verify = () => owner.verify(id, proof);
  const denied = async (response) => {
    assert.equal(response.status, 404);
    assert.equal((await response.json()).code, "result_proof_unavailable");
  };

  for (const caller of [anotherSession, peer, anotherWorkspace]) {
    await denied(await caller.verify(id, proof));
  }
  await denied(await owner.verify(randomUUID(), proof));
  await denied(await owner.verify(id, proof, { ...definition, measures: ["row-count"] }));
  await denied(await owner.verify(id, "invalid"));
  const csrfDenied = await owner.browser.request(`${queryPath}/${id}/verify-result`, {
    method: "POST", headers: { Origin: app, "Content-Type": "application/json" },
    body: JSON.stringify({ proof, definition }),
  });
  assert.equal(csrfDenied.status, 403);
  assert.equal((await csrfDenied.json()).code, "csrf_invalid");

  const filler = { ...definition, rows: [], columns: [], measures: ["row-count"] };
  for (let entry = 0; entry < 64; entry++) {
    const query = await start(owner, filler);
    assert.equal((await finalState(owner, query)).status, "completed");
  }
  assert.equal((await owner.state(id)).status, 404);
  const verified = await verify();
  assert.equal(verified.status, 204);
  assert.equal(verified.headers.get("cache-control"), "no-store");
  const remaining = Number(verified.headers.get("x-rowframe-result-proof-ttl-ms"));
  assert.ok(Number.isSafeInteger(remaining) && remaining > 0 && remaining <= 1_800_000);
  assert.equal(await verified.text(), "");

  const runAdmin = (statement) => execFileSync(mysql, [
    `--defaults-file=${adminConfig}`, "--protocol=SOCKET", "--execute", statement,
  ], { timeout: 5000 });
  const target = "ON rowframe_fixture.approved_order_details";
  const reader = "'rowframe_query'@'127.0.0.1'";
  const selection = "SELECT (customer_number, customer_name, product_line_id, product_line)";
  runAdmin(`REVOKE SELECT ${target} FROM ${reader}; GRANT ${selection} ${target} TO ${reader};`);
  try {
    await denied(await verify());
  } finally {
    runAdmin(`REVOKE ${selection} ${target} FROM ${reader}; GRANT SELECT ${target} TO ${reader};`);
  }

  const policyFile = process.env.ROWFRAME_FIXTURE_ROW_POLICY_FILE;
  const previous = readFileSync(policyFile);
  const writePolicy = (data) => {
    const temporary = policyFile + ".next";
    writeFileSync(temporary, data, { mode: 0o600 });
    renameSync(temporary, policyFile);
  };
  try {
    writePolicy(JSON.stringify({ fixture: { "fixture-analyst": ["124"] } }));
    await denied(await verify());
  } finally {
    writePolicy(previous);
  }
  assert.equal((await owner.signOut()).status, 204);
  assert.equal((await verify()).status, 401);
  console.log("Verified completed-result proof after live cache eviction and denial on scope, session, and SQL grant changes.");
}

try {
  const password = readFileSync(process.env.ROWFRAME_MYSQL_QUERY_PASSWORD_FILE ?? ".mysql/query-password", "utf8").trim();
  assert.ok(/^[a-f0-9]{64}$/.test(password), "Expected a generated local fixture password");
  writeFileSync(queryConfig, `[client]\nuser=rowframe_query\npassword=${password}\n`, { mode: 0o600 });
  const expected = sql(baselineSQL);
  assert.ok(expected.length);

  const signedOut = new FixtureBrowser();
  assert.equal((await signedOut.request(memberPath)).status, 401);
  const owner = await client("fixture-analyst");
  const other = await client("fixture-analyst");
  const viewer = await client("fixture-viewer");
  const restricted = await client("fixture-restricted");
  assert.equal((await viewer.start()).status, 403);
  assert.equal((await viewer.browser.request(memberPath)).status, 403);
  assert.equal((await owner.browser.request(queryPath, { method: "POST", headers: { Origin: app } })).status, 403);
  assert.equal((await owner.start({ ...definition, datasetId: "outside-catalog" })).status, 404);
  assert.equal((await owner.start({ ...definition, rows: ["outside-catalog"] })).status, 422);
  assert.equal((await owner.start({ ...definition, rows: ["line-amount"] })).status, 422);
  assert.equal((await owner.start({ ...definition, filters: [
    { fieldId: "customer", operator: "equals", value: { type: "member", value: "123 OR 1=1" } },
  ] })).status, 422);

  const id = await start(owner);
  assert.equal((await other.state(id)).status, 404);
  assert.equal((await other.cancel(id)).status, 404);
  assert.equal((await owner.browser.request(`${queryPath}/${id}`, { method: "DELETE", headers: { Origin: app } })).status, 403);
  assertResult(await finalState(owner, id), expected);
  assert.equal((await owner.cancel(id)).status, 409);

  const filtered = await start(owner, { ...definition, filters: [
    { fieldId: "customer", operator: "oneOf", values: [{ type: "member", value: "124" }] },
    { fieldId: "line-amount", operator: "equals", value: { type: "decimal", value: "12345678901234567890.0500" } },
  ] });
  assertResult(await finalState(owner, filtered), [[
    "124", "Twin Models", "13", "Motorcycles", "12345678901234567890.05", "1",
  ]]);

  const page = await (await owner.browser.request(memberPath + "?q=Twin%20Models&limit=1")).json();
  assert.deepEqual(page.members, [{ id: "124", label: "Twin Models" }]);
  const cursor = encodeURIComponent(page.nextCursor);
  const second = await (await owner.browser.request(memberPath + `?q=Twin%20Models&limit=1&cursor=${cursor}`)).json();
  assert.deepEqual(second, { members: [{ id: "141", label: "Twin Models" }] });
  assert.equal((await owner.browser.request(memberPath + `?q=Other%20Models&cursor=${cursor}`)).status, 400);
  assert.equal((await owner.browser.request(memberPath + "?limit=101")).status, 400);
  assert.deepEqual(await (await owner.browser.request(memberPath + "?q=141")).json(), second);

  const allowedQuery = await start(restricted, { ...definition, columns: [], measures: ["row-count"] });
  const allowedResult = await finalState(restricted, allowedQuery);
  assert.equal(allowedResult.status, "completed");
  assert.deepEqual(allowedResult.result.measures.map(({ id }) => id), ["row-count"]);
  assert.deepEqual(await (await restricted.browser.request(memberPath + "?q=141")).json(), second);
  assert.equal((await restricted.browser.request(memberPath.replace("customer", "product-line"))).status, 404);
  console.log(`Matched ${expected.length} GROUP BY cells and verified broad and restricted access, binding, CSRF, and member paging.`);

  const adminConfig = process.env.ROWFRAME_MYSQL_TEST_ADMIN_CNF;
  if (adminConfig) await verifyInterruption(owner, adminConfig, expected);
  if (adminConfig && process.env.ROWFRAME_FIXTURE_ROW_POLICY_FILE) await verifyResultProof(adminConfig);
} finally {
  rmSync(scratch, { recursive: true, force: true });
}
