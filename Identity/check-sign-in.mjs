//
//  check-sign-in.mjs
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
import { setTimeout as pause } from "node:timers/promises";
import { app, issuer, testIssuer, FixtureBrowser, authorize, finishSignIn, redirectTarget, signIn } from "./fixture-browser.mjs";

const datasetsPath = "/api/v1/datasets";
const datasetPath = datasetsPath + "/order-details";
const signOutPath = "/api/v1/session/sign-out";
const sessionPath = "/api/v1/session";
const development = { id: "fixture", label: "Fixture workspace", environment: "development" };
const test = { id: "fixture-test", label: "Fixture verification workspace", environment: "test" };

async function expectFailure(browser, target, error, workspace) {
  const response = await browser.request(target);
  const destination = new URL("/", app);
  destination.searchParams.set("signIn", error);
  if (workspace) destination.searchParams.set("workspace", workspace);
  assert.equal(redirectTarget(response).href, destination.href);
  assert.ok(!response.headers.getSetCookie().some((cookie) => cookie.startsWith("__Host-rowframe-session=")));
  assert.deepEqual(await (await browser.request(sessionPath)).json(), { status: "signedOut" });
}

const signedOut = new FixtureBrowser();
assert.deepEqual(await (await signedOut.request(sessionPath)).json(), { status: "signedOut" });
const workspaceList = await signedOut.request("/api/v1/workspaces");
assert.equal(workspaceList.status, 200);
assert.deepEqual(await workspaceList.json(), { workspaces: [development, test] });
await expectFailure(signedOut, "/auth/sign-in", "workspaceRequired");
await expectFailure(signedOut, "/auth/sign-in?workspace=unknown", "workspaceRequired");
assert.equal((await signedOut.request(datasetsPath)).status, 401);
assert.equal((await signedOut.request(datasetPath)).status, 401);
const publicContract = await signedOut.request("/api/v1/openapi.yaml");
assert.equal(publicContract.status, 200);
assert.doesNotMatch(await publicContract.text(), /order-details|One row per order and product|sum-line-amount/);

const analyst = new FixtureBrowser();
const authorization = await authorize(analyst, { account: "fixture-analyst" });
const invalidState = new URL(authorization);
invalidState.searchParams.set("state", "0".repeat(43));
await expectFailure(analyst, invalidState, "failed");
assert.equal((await analyst.request(datasetPath)).status, 401);
const oldCookie = await finishSignIn(analyst, authorization);
const session = await (await analyst.request(sessionPath)).json();
assert.equal(session.status, "signedIn");
assert.equal(session.user.id, "fixture-analyst");
assert.equal(session.user.issuer, issuer);
assert.deepEqual(session.workspace, development);
assert.deepEqual(Object.keys(session).sort(), ["canManageConnection", "csrfToken", "status", "user", "workspace"]);
assert.equal(session.canManageConnection, false);
assert.match(session.csrfToken, /^[A-Za-z0-9_-]{43}$/);

const catalog = await analyst.request(datasetsPath);
assert.equal(catalog.status, 200);
const fixtureDatasets = (await catalog.json()).datasets;
assert.deepEqual(fixtureDatasets.map(({ id }) => id), ["order-details", "orders"]);
assert.deepEqual(fixtureDatasets[0].source, { schema: "rowframe_fixture", name: "approved_order_details" });
assert.equal(fixtureDatasets[0].sourceType, "view");
const details = await analyst.request(datasetPath);
assert.equal(details.status, 200);
const dataset = await details.json();
assert.equal(dataset.grain, "One row per order and product");
assert.deepEqual(dataset.fields.map(({ id }) => id), ["customer", "product-line", "line-amount", "quantity-ordered", "customer-country", "order-date"]);
assert.deepEqual(dataset.measures.map(({ aggregation }) => aggregation),
  ["sum", "rowCount", "percentOfTotal", "min", "max", "average", "distinctCount", "distinctCount", "sum"]);
assert.equal((await analyst.request(datasetsPath + "/outside-catalog")).status, 404);

for (const headers of [
  { Origin: app },
  { Origin: app, "X-CSRF-Token": "0".repeat(43) },
  { Origin: issuer, "X-CSRF-Token": session.csrfToken },
]) {
  const denied = await analyst.request(signOutPath, { method: "POST", headers });
  assert.equal(denied.status, 403);
  assert.equal((await denied.json()).code, "csrf_invalid");
}
assert.equal((await analyst.request(datasetPath)).status, 200);
const logout = await analyst.request(signOutPath, {
  method: "POST",
  headers: { Origin: app, "X-CSRF-Token": session.csrfToken },
});
assert.equal(logout.status, 204);
assert.match(logout.headers.getSetCookie().join(";"), /Max-Age=0/i);
assert.equal((await signedOut.request(datasetPath, { headers: { Cookie: oldCookie } })).status, 401);

const viewer = new FixtureBrowser();
await signIn(viewer, "fixture-viewer");
assert.deepEqual(await (await viewer.request(datasetsPath)).json(), { datasets: [] });
const forbiddenDataset = await viewer.request(datasetPath);
assert.equal(forbiddenDataset.status, 403);
assert.equal((await forbiddenDataset.json()).code, "dataset_forbidden");

const restricted = new FixtureBrowser();
await signIn(restricted, "fixture-restricted");
const restrictedSession = await (await restricted.request(sessionPath)).json();
const restrictedMetadata = await restricted.request(datasetPath);
assert.equal(restrictedMetadata.status, 200);
const restrictedDataset = await restrictedMetadata.json();
assert.deepEqual(restrictedDataset.fields.map(({ id }) => id), ["customer"]);
assert.deepEqual(restrictedDataset.measures.map(({ id }) => id), ["row-count", "percent.row-count", "distinct-count-customer"]);
assert.deepEqual(restrictedDataset.measures[1].percentOfTotal, { baseMeasureId: "row-count", denominator: "grandTotal" });
assert.equal((await restricted.request(datasetPath + "/fields/product-line/members")).status, 404);
const permittedPivot = { datasetId: "order-details", rows: ["customer"], columns: [], measures: ["row-count"], filters: [], inputs: [] };
for (const denied of [
  { columns: ["product-line"] },
  { filters: [{ fieldId: "line-amount", operator: "equals", value: { type: "decimal", value: "0.10" } }] },
  { measures: ["sum-line-amount"] },
  { inputs: [{ inputId: "outside-catalog", value: { type: "text", value: "ignored" } }] },
]) {
  const response = await restricted.request("/api/v1/pivots", {
    method: "POST",
    headers: { Origin: app, "X-CSRF-Token": restrictedSession.csrfToken, "Content-Type": "application/json" },
    body: JSON.stringify({ ...permittedPivot, ...denied }),
  });
  assert.equal(response.status, 422);
  assert.equal((await response.json()).code, "invalid_pivot");
}

for (const [account, workspace] of [
  ["fixture-outsider", development.id], ["fixture-peer", test.id],
  ["fixture-admin", test.id], ["fixture-test-admin", development.id],
]) {
  const outsider = new FixtureBrowser();
  const callback = await authorize(outsider, { account, workspace });
  assert.ok(callback.searchParams.has("code"));
  await expectFailure(outsider, callback, "denied", workspace);
  assert.equal((await outsider.request(datasetsPath)).status, 401);
}

const retry = new FixtureBrowser();
const cancelled = await authorize(retry, { workspace: test.id });
assert.equal(cancelled.searchParams.get("error"), "access_denied");
await expectFailure(retry, cancelled, "cancelled", test.id);

for (const callbackIssuer of [issuer, null]) {
  const callback = await authorize(retry, { account: "fixture-analyst", workspace: test.id });
  assert.equal(callback.searchParams.get("iss"), testIssuer);
  const invalidIssuer = new URL(callback);
  if (callbackIssuer) invalidIssuer.searchParams.set("iss", callbackIssuer);
  else invalidIssuer.searchParams.delete("iss");
  await expectFailure(retry, invalidIssuer, "failed", test.id);
  await expectFailure(retry, callback, "failed");
}

const testCookie = await signIn(retry, "fixture-analyst", test.id);
const testSession = await (await retry.request(sessionPath)).json();
assert.equal(testSession.status, "signedIn");
assert.equal(testSession.user.id, "fixture-analyst");
assert.equal(testSession.user.issuer, testIssuer);
assert.deepEqual(testSession.workspace, test);
assert.deepEqual((await (await retry.request(datasetsPath)).json()).datasets.map(({ id }) => id), ["order-details", "orders"]);
assert.equal((await retry.request(datasetPath)).status, 200);

const replacement = await signIn(retry, "fixture-analyst", development.id);
assert.notEqual(replacement, testCookie);
assert.equal((await signedOut.request(sessionPath, { headers: { Cookie: testCookie } })).status, 200);
assert.deepEqual(await (await signedOut.request(sessionPath, { headers: { Cookie: testCookie } })).json(), { status: "signedOut" });
const expiredRead = await retry.request(datasetPath, { headers: { "X-CSRF-Token": testSession.csrfToken } });
assert.equal(expiredRead.status, 401);
assert.equal((await expiredRead.json()).code, "authentication_required");
assert.equal((await retry.request(datasetPath)).status, 200);

for (const [account, home, other] of [
  ["fixture-admin", development, test],
  ["fixture-test-admin", test, development],
]) {
  const browser = new FixtureBrowser();
  await signIn(browser, account, home.id);
  const session = await (await browser.request(sessionPath)).json();
  assert.equal(session.canManageConnection, true);
  assert.equal(session.user.issuer, home === development ? issuer : testIssuer);
  const connection = (workspace) => `/api/v1/workspaces/${workspace.id}/connection`;
  const settings = await browser.request(connection(home));
  assert.equal(settings.status, 200);
  assert.equal(settings.headers.get("cache-control"), "no-store");
  const denied = await browser.request(connection(other));
  assert.equal(denied.status, 403);
  assert.equal((await denied.json()).code, "connection_setup_forbidden");
  const testDenied = await browser.request(connection(home) + "/test", {
    method: "POST", headers: { Origin: app },
  });
  assert.equal(testDenied.status, 403);
  assert.equal((await testDenied.json()).code, "csrf_invalid");
}

const lifetime = Number(process.env.ROWFRAME_SESSION_LIFETIME_SECONDS);
if (Number.isInteger(lifetime) && lifetime >= 1 && lifetime <= 30) {
  await pause(lifetime * 1000 + 150);
  const expired = await signedOut.request(datasetPath, { headers: { Cookie: replacement } });
  assert.equal(expired.status, 401);
  assert.equal((await expired.json()).code, "authentication_required");
  const canceledReauth = await authorize(retry, { workspace: development.id });
  await expectFailure(retry, canceledReauth, "cancelled", development.id);
  await signIn(retry, "fixture-analyst", development.id);
  assert.equal((await retry.request(datasetPath)).status, 200);
  console.log("Verified forced session expiry, rejection of the old cookie, and reauthentication retry.");
}

console.log("Verified both OIDC issuers, cancellation and retry, invalid callbacks, membership, administrator scope, cookie protection, dataset access, CSRF, and sign-out.");
