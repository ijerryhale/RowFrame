//
//  check-connection-profiles.mjs
//  RowFrame
//
//  Copyright (c) 2026 Jerry Hale.
//
//  This file is part of RowFrame and is licensed under the GNU Affero
//  General Public License, version 3 only. See LICENSE for the full text.
//
//  SPDX-License-Identifier: AGPL-3.0-only
//

// Test whether connection profiles retain workspace routing and recover when a replacement profile fails.

import assert from "node:assert/strict";
import { savedDefinition } from "./report-fixture.mjs";
import { execFile, execFileSync } from "node:child_process";
import { existsSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { createServer } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { setTimeout as pause } from "node:timers/promises";
import { promisify } from "node:util";
import { app, FixtureBrowser, signIn } from "../Identity/fixture-browser.mjs";

const exec = promisify(execFile);
const workspace = "fixture-test";
const profileDir = process.env.ROWFRAME_MYSQL_PROFILE_DIR;
const networkFile = process.env.ROWFRAME_MYSQL_NETWORK_POLICY_FILE;
const admin = process.env.ROWFRAME_MYSQL_TEST_ADMIN_CNF;
assert.ok(profileDir && networkFile && admin, "Use a disposable fixture with a profile directory, network policy, and administrator option file.");
const savedProfile = join(profileDir, workspace + ".json");
assert.ok(!existsSync(savedProfile), "Use a fixture with an empty Test profile.");
const verifier = process.env.ROWFRAME_MYSQL_VERIFIER ?? "Service/.build/debug/RowFrameService";
const privateDir = mkdtempSync(join(tmpdir(), "rowframe-profile-check-"));
const candidateFile = join(privateDir, "candidate.json");
const members = "/api/v1/datasets/order-details/fields/customer/members";
const pivots = "/api/v1/pivots";
const reports = "/api/v1/reports";
const otherCustomer = "145";
const allCustomers = ["124", "141", otherCustomer];
const query = { datasetId: "order-details", rows: ["customer"], columns: [], measures: ["row-count"], filters: [], inputs: [] };
const approvedView = { schema: "rowframe_fixture_test", view: "approved_order_details" };
const candidate = {
  name: "Test workspace MySQL", host: "localhost", port: Number(process.env.ROWFRAME_MYSQL_PORT ?? 3306),
  database: approvedView.schema, tlsTrust: "rf13-trusted", secretRef: "rf13-reporting",
  allowedSchemas: [], allowedViews: [approvedView],
};
const passwordMarker = "profile-check-password-marker";
const privateValues = [passwordMarker, "rowframe_query", "rowframe_report_store",
  candidate.secretRef, candidate.tlsTrust, "rf13-untrusted"];
const savedReports = [];

function checkOutput(output) {
  for (const value of privateValues) assert.ok(!output.includes(value), "The response included private MySQL settings.");
}

async function configure(profile, { save = false, error, env = process.env } = {}) {
  writeFileSync(candidateFile, JSON.stringify(profile), { mode: 0o600 });
  let output;
  try {
    output = await exec(verifier, ["configure-mysql-profile", workspace, candidateFile, ...(save ? ["--save"] : []), "--log", "trace"], {
      encoding: "utf8", env, timeout: 7_000,
    });
  } catch (failure) {
    checkOutput(failure.stdout + failure.stderr);
    assert.equal(failure.code, 1, failure.stderr);
    assert.ok(error && failure.stderr.includes(error), failure.stderr);
    return;
  }
  checkOutput(output.stdout + output.stderr);
  assert.equal(error, undefined, `Expected ${error} but the profile test succeeded.`);
  const receipt = JSON.parse(output.stdout);
  assert.deepEqual(Object.keys(receipt).sort(), ["connection", "saved", "workspace"]);
  assert.equal(receipt.workspace, workspace);
  assert.equal(receipt.saved, save);
  assert.match(receipt.connection.tlsVersion, /^TLSv1\.[23]$/);
  assert.ok(receipt.connection.tlsCipher);
}

async function client(id) {
  const browser = new FixtureBrowser();
  await signIn(browser, "fixture-analyst", id);
  const { csrfToken } = await (await browser.request("/api/v1/session")).json();
  return {
    get: (path) => browser.request(path),
    post: (path, body) => browser.request(path, {
      method: "POST", headers: { Origin: app, "X-CSRF-Token": csrfToken, "Content-Type": "application/json" },
      body: body === undefined ? undefined : JSON.stringify(body),
    }),
  };
}

async function json(response, expected) {
  const body = await response.text();
  checkOutput(body);
  assert.equal(response.status, expected, body);
  return JSON.parse(body);
}

async function result(caller, id) {
  for (let attempt = 0; attempt < 60; attempt++) {
    const state = await json(await caller.get(`${pivots}/${id}`), 200);
    if (state.status === "completed") return state.result;
    assert.ok(["queued", "running"].includes(state.status), JSON.stringify(state));
    await pause(100);
  }
  assert.fail("The pivot did not complete.");
}

async function checkMembers(caller, expected) {
  const page = await json(await caller.get(members), 200);
  assert.deepEqual(page.members.map(({ id }) => id), expected);
}

async function checkHandshake(error, greeting) {
  const mockNetworkFile = join(privateDir, "mock-network.json");
  const sockets = new Set();
  let connections = 0;
  let bytesReceived = 0;
  const server = createServer((socket) => {
    connections++;
    sockets.add(socket);
    socket.once("close", () => sockets.delete(socket));
    socket.on("data", (data) => { bytesReceived += data.length; });
    if (greeting) socket.write(greeting);
  });
  await new Promise((resolve, reject) => server.once("error", reject).listen(0, "127.0.0.1", resolve));
  try {
    const port = server.address().port;
    writeFileSync(mockNetworkFile, JSON.stringify([{ host: candidate.host, port, address: "127.0.0.1" }]));
    await configure({ ...candidate, port }, {
      error,
      env: { ...process.env, ROWFRAME_MYSQL_NETWORK_POLICY_FILE: mockNetworkFile },
    });
    assert.equal(connections, 1);
    for (let attempt = 0; sockets.size && attempt < 20; attempt++) await pause(25);
    assert.equal(sockets.size, 0, "The failed handshake should close its socket.");
    assert.equal(bytesReceived, 0, "The client should close before sending authentication data.");
  } finally {
    for (const socket of sockets) socket.destroy();
    await new Promise((resolve) => server.close(resolve));
  }
}

function greetingWithoutTLS() {
  const payload = Buffer.concat([
    Buffer.from("\x0a" + "8.0.0\0"), Buffer.from([1, 0, 0, 0]),
    Buffer.from("12345678\0"), Buffer.from([0x01, 0x82, 45, 2, 0, 0x08, 0, 21]),
    Buffer.alloc(10), Buffer.from("123456789012\0caching_sha2_password\0"),
  ]);
  return Buffer.concat([Buffer.from([payload.length, 0, 0, 0]), payload]);
}

try {
  const development = await client("fixture");
  const test = await client(workspace);
  await checkMembers(development, allCustomers);
  await checkMembers(test, allCustomers);
  const { nextCursor } = await json(await test.get(members + "?limit=1"), 200);
  assert.ok(nextCursor);
  const oldQuery = await json(await test.post(pivots, query), 202);
  await result(test, oldQuery.queryId);

  await configure(candidate);
  await configure({ ...candidate, engine: "mysql" });
  await configure({ ...candidate, engine: "postgresql", schema: approvedView.schema }, { error: "invalid_profile" });
  await configure({ ...candidate, allowedViews: [{ ...approvedView, view: "approved_orders" }] });
  await configure({ ...candidate, allowedViews: [], allowedSchemas: [approvedView.schema] });
  await configure({ ...candidate, allowedViews: [] }, { error: "source_not_allowed" });
  await configure({ ...candidate, host: "outside-policy.example" }, { error: "target_not_allowed" });
  await configure({ ...candidate, host: "wrong-name.example" }, { error: "tls_verification_failed" });
  await configure({ ...candidate, tlsTrust: "rf13-untrusted" }, { error: "tls_verification_failed" });
  await checkHandshake("connection_timed_out");
  await checkHandshake("tls_verification_failed", greetingWithoutTLS());
  assert.ok(!existsSync(savedProfile), "A successful test should leave the profile inactive.");

  await configure({ ...candidate, password: passwordMarker }, { save: true });
  const stored = readFileSync(savedProfile, "utf8");
  const { activation, ...storedProfile } = JSON.parse(stored);
  assert.match(activation, /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/i);
  assert.deepEqual(storedProfile, { ...candidate, engine: "mysql" });
  await configure({ ...candidate, tlsTrust: "rf13-untrusted" }, { save: true, error: "tls_verification_failed" });
  assert.equal(readFileSync(savedProfile, "utf8"), stored);
  await checkMembers(development, allCustomers);
  await checkMembers(test, [otherCustomer]);
  const catalog = await json(await test.get("/api/v1/datasets"), 200);
  assert.deepEqual(catalog.datasets.map(({ id }) => id), ["order-details"]);
  await json(await test.get("/api/v1/datasets/orders"), 404);
  await json(await test.get(`${pivots}/${oldQuery.queryId}`), 404);
  await json(await test.get(members + "?limit=1&cursor=" + encodeURIComponent(nextCursor)), 400);

  const saved = await json(await test.post(reports, { name: "RF13 profile verification", definition: savedDefinition(query) }), 201);
  assert.match(saved.id, /^[a-f0-9-]{36}$/);
  savedReports.push(saved.id);
  const run = await json(await test.post(pivots, query), 202);
  const runResult = await result(test, run.queryId);
  const refresh = await json(await test.post(`${reports}/${saved.id}/refresh`), 202);
  for (const pivot of [runResult, await result(test, refresh.queryId)]) {
    assert.deepEqual(pivot.rows.flatMap(({ members: row }) => row.map(({ memberId }) => memberId)), [otherCustomer]);
  }
  console.log("Verified workspace profile isolation, trusted TLS, rejected candidates, rollback, and persisted routing for member search, pivots, and saved-report refresh.");
} finally {
  rmSync(savedProfile, { force: true });
  rmSync(privateDir, { force: true, recursive: true });
  for (const id of savedReports) {
    execFileSync(process.env.MYSQL_BIN ?? "mysql", [
      `--defaults-file=${admin}`, "--execute", `DELETE FROM rowframe_reports.saved_reports WHERE id = '${id}'`,
    ], { timeout: 5_000 });
  }
}
