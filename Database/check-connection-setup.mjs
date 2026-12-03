//
//  check-connection-setup.mjs
//  RowFrame
//
//  Copyright (c) 2026 Jerry Hale.
//
//  This file is part of RowFrame and is licensed under the GNU Affero
//  General Public License, version 3 only. See LICENSE for the full text.
//
//  SPDX-License-Identifier: AGPL-3.0-only
//

// Exercise the administrator setup flow from testing a candidate connection through saving it and running a pivot.

import assert from "node:assert/strict";
import { chmodSync, existsSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { setTimeout as pause } from "node:timers/promises";
import { app, FixtureBrowser, signIn } from "../Identity/fixture-browser.mjs";

const directory = process.env.ROWFRAME_MYSQL_PROFILE_DIR;
assert.ok(directory, "Use a disposable profile directory shared with the running service.");
const workspace = "fixture-test";
const profileFile = join(directory, workspace + ".json");
assert.ok(!existsSync(profileFile), "Use a Test workspace with no saved profile.");
const connection = (id) => `/api/v1/workspaces/${id}/connection`;
const testPath = (id) => connection(id) + "/test";
const pivots = "/api/v1/pivots";
const body = {
  name: "Test workspace analytics",
  host: "localhost",
  port: Number(process.env.ROWFRAME_MYSQL_PORT ?? 3306),
  database: "rowframe_fixture_test",
  tlsTrust: "rf13-trusted",
  secretRef: "rf13-reporting",
  allowedSchemas: ["rowframe_fixture_test"],
  allowedViews: [],
};
const explicitMySQL = { ...body, engine: "mysql" };
const devOnly = "rf14-development-only";
const membersPath = "/api/v1/datasets/order-details/fields/customer/members";
const otherCustomer = "145";
const customers = ["124", "141", otherCustomer];

async function client(account, id, expectedAdmin) {
  const browser = new FixtureBrowser();
  await signIn(browser, account, id);
  const session = await (await browser.request("/api/v1/session")).json();
  assert.equal(session.workspace.id, id);
  assert.equal(session.canManageConnection, expectedAdmin);
  const tokenHeader = { "X-CSRF-Token": session.csrfToken };
  return {
    get: (path) => browser.request(path, { headers: tokenHeader }),
    write: (method, path, payload, overrides = {}) => browser.request(path, {
      method, headers: { Origin: app, ...tokenHeader, "Content-Type": "application/json", ...overrides },
      body: JSON.stringify(payload),
    }),
  };
}

async function json(response, status, code) {
  assert.equal(response.headers.get("cache-control"), "no-store");
  const result = await response.json();
  assert.equal(response.status, status, JSON.stringify(result));
  if (code) assert.equal(result.code, code);
  return result;
}

async function assertNoAccess(caller, id) {
  const code = "connection_setup_forbidden";
  await json(await caller.get(connection(id)), 403, code);
  await json(await caller.write("POST", testPath(id), body), 403, code);
  await json(await caller.write("PUT", connection(id), body), 403, code);
}

async function checkMembers(caller, expected) {
  const page = await json(await caller.get(membersPath), 200);
  assert.deepEqual(page.members.map(({ id }) => id), expected);
}

async function checkPivot(caller) {
  const { queryId } = await json(await caller.write("POST", pivots, {
    datasetId: "order-details", rows: ["customer"], columns: [], measures: ["row-count"], filters: [], inputs: [],
  }), 202);
  for (let i = 0; i < 60; i++) {
    const state = await json(await caller.get(`${pivots}/${queryId}`), 200);
    if (state.status === "completed") {
      assert.deepEqual(state.result.rows.map(({ members }) => members[0].memberId), [otherCustomer]);
      return;
    }
    assert.ok(["queued", "running"].includes(state.status), JSON.stringify(state));
    await pause(100);
  }
  assert.fail("The pivot did not complete.");
}

try {
  const signedOut = new FixtureBrowser();
  await json(await signedOut.request(connection(workspace)), 401, "authentication_required");
  await json(await signedOut.request(testPath(workspace), { method: "POST" }), 401, "authentication_required");
  await json(await signedOut.request(connection(workspace), { method: "PUT" }), 401, "authentication_required");
  const development = await client("fixture-admin", "fixture", true);
  const admin = await client("fixture-test-admin", workspace, true);
  const analyst = await client("fixture-analyst", workspace, false);
  await assertNoAccess(development, workspace);
  await assertNoAccess(admin, "fixture");
  await assertNoAccess(analyst, workspace);

  const before = await json(await admin.get(connection(workspace)), 200);
  assert.equal(before.profile.engine, "mysql");
  assert.equal(before.profile.database, "rowframe_fixture");
  assert.deepEqual(Object.keys(before).sort(), ["profile", "selections"]);
  assert.ok(before.selections.some(({ engine, host, tlsTrust, secretRef }) =>
    engine === "mysql" && host === body.host && tlsTrust === body.tlsTrust && secretRef === body.secretRef));
  assert.ok(!before.selections.some(({ secretRef }) => secretRef === devOnly));
  const devProfile = await json(await development.get(connection("fixture")), 200);
  assert.ok(devProfile.selections.some(({ secretRef }) => secretRef === devOnly));
  assert.ok(!JSON.stringify(before).match(/passwordFile|username|address|BEGIN CERTIFICATE/));

  for (const [method, path] of [["POST", testPath(workspace)], ["PUT", connection(workspace)]]) {
    for (const headers of [{ "X-CSRF-Token": "" }, { "X-CSRF-Token": "0".repeat(43) }, { Origin: "https://other.example" }]) {
      await json(await admin.write(method, path, body, headers), 403, "csrf_invalid");
    }
  }
  await json(await admin.write("POST", testPath(workspace), { ...body, host: "unapproved.example" }), 422, "target_not_allowed");
  await json(await admin.write("POST", testPath(workspace), { ...body, secretRef: devOnly }), 422, "profile_selection_not_allowed");
  const badTrust = { ...body, tlsTrust: "rf13-untrusted" };
  await json(await admin.write("POST", testPath(workspace), badTrust), 422, "tls_verification_failed");
  const test = await json(await admin.write("POST", testPath(workspace), body), 200);
  assert.match(test.tlsVersion, /^TLSv1\.[23]$/);
  assert.ok(test.tlsCipher);
  assert.deepEqual(Object.keys(test).sort(), ["tlsCipher", "tlsVersion"]);
  await json(await admin.write("POST", testPath(workspace), explicitMySQL), 200);
  assert.deepEqual(await json(await admin.get(connection(workspace)), 200), before);
  assert.ok(!existsSync(profileFile));
  await checkMembers(analyst, customers);

  const saved = await json(await admin.write("PUT", connection(workspace), body), 200);
  assert.deepEqual(saved.profile, explicitMySQL);
  const { activation, ...storedProfile } = JSON.parse(readFileSync(profileFile, "utf8"));
  assert.match(activation, /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/i);
  assert.deepEqual(storedProfile, explicitMySQL);
  const reload = await client("fixture-test-admin", workspace, true);
  writeFileSync(profileFile, JSON.stringify(body), { mode: 0o600 });
  assert.deepEqual(await json(await reload.get(connection(workspace)), 200), saved);
  assert.deepEqual(await json(await reload.write("PUT", connection(workspace), explicitMySQL), 200), saved);
  await json(await reload.write("PUT", connection(workspace), { ...badTrust, name: "Failed update" }), 422, "tls_verification_failed");
  if (process.geteuid() !== 0) {
    const mode = statSync(directory).mode & 0o777;
    chmodSync(directory, mode & ~0o222);
    try {
      await json(await reload.write("PUT", connection(workspace), { ...body, name: "Failed write" }), 503, "profile_storage_unavailable");
    } finally {
      chmodSync(directory, mode);
    }
  }
  assert.deepEqual(await json(await reload.get(connection(workspace)), 200), saved);
  await checkMembers(development, customers);
  await checkMembers(analyst, [otherCustomer]);
  await checkPivot(reload);
  console.log("Verified administrator-only setup, workspace isolation, CSRF, test-only behavior, persisted activation, failed-save recovery, and a pivot through the saved source.");
} finally {
  rmSync(profileFile, { force: true });
}
