import assert from "node:assert/strict";
import { app, issuer, FixtureBrowser, signIn } from "./fixture-browser.mjs";

const datasetsPath = "/api/v1/datasets";
const datasetPath = datasetsPath + "/order-lines";
const signOutPath = "/api/v1/session/sign-out";

const signedOut = new FixtureBrowser();
assert.deepEqual(await (await signedOut.request("/api/v1/session")).json(), { status: "signedOut" });
assert.equal((await signedOut.request(datasetsPath)).status, 401);
assert.equal((await signedOut.request(datasetPath)).status, 401);
const publicContract = await signedOut.request("/api/v1/openapi.yaml");
assert.equal(publicContract.status, 200);
assert.doesNotMatch(await publicContract.text(), /order-lines|One row per order line|sum-line-amount/);

const analyst = new FixtureBrowser();
const oldCookie = await signIn(analyst, "fixture-analyst", true);
const session = await (await analyst.request("/api/v1/session")).json();
assert.equal(session.status, "signedIn");
assert.equal(session.user.id, "fixture-analyst");
assert.equal(session.workspace.id, "fixture");
assert.deepEqual(Object.keys(session).sort(), ["csrfToken", "status", "user", "workspace"]);
assert.match(session.csrfToken, /^[A-Za-z0-9_-]{43}$/);

const catalog = await analyst.request(datasetsPath);
assert.equal(catalog.status, 200);
assert.deepEqual((await catalog.json()).datasets.map(({ id }) => id), ["order-lines"]);
const details = await analyst.request(datasetPath);
assert.equal(details.status, 200);
const dataset = await details.json();
assert.equal(dataset.grain, "One row per order line");
assert.deepEqual(dataset.fields.map(({ id }) => id), ["region", "channel", "line-amount"]);
assert.deepEqual(dataset.measures.map(({ aggregation }) => aggregation), ["sum", "rowCount"]);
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

const outsider = new FixtureBrowser();
await signIn(outsider, "fixture-outsider");
assert.equal((await outsider.request(datasetsPath)).status, 403);
const forbiddenWorkspace = await outsider.request(datasetPath);
assert.equal(forbiddenWorkspace.status, 403);
assert.equal((await forbiddenWorkspace.json()).code, "workspace_forbidden");

console.log("Verified OIDC sign-in, cookie protection, workspace and dataset authorization, CSRF, and sign-out.");
