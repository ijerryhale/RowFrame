import assert from "node:assert/strict";

const app = "https://127.0.0.1:8443";
const issuer = "https://127.0.0.1:8444";
const datasetsPath = "/api/v1/datasets";
const datasetPath = datasetsPath + "/order-lines";
const signOutPath = "/api/v1/session/sign-out";
const sessionCookie = "__Host-rowframe-session";

class FixtureBrowser {
  #cookies = new Map();

  async request(target, init = {}) {
    const url = new URL(target, app);
    assert.ok(url.origin === app || url.origin === issuer, "Unexpected redirect origin");
    const headers = new Headers(init.headers);
    if (!headers.has("Cookie")) {
      const cookies = [...this.#cookies.values()].filter(({ path }) =>
        url.pathname === path || url.pathname.startsWith(path.endsWith("/") ? path : path + "/"),
      );
      if (cookies.length) headers.set("Cookie", cookies.map(({ pair }) => pair).join("; "));
    }
    const response = await fetch(url, { ...init, headers, redirect: "manual", signal: AbortSignal.timeout(8000) });
    for (const cookie of response.headers.getSetCookie()) {
      const [pair, ...attributes] = cookie.split(";").map((part) => part.trim());
      const name = pair.slice(0, pair.indexOf("="));
      const path = attributes.find((attr) => attr.toLowerCase().startsWith("path="))?.slice(5) ?? "/";
      const key = `${name} ${path}`;
      if (attributes.some((attr) => attr.toLowerCase() === "max-age=0") || pair.endsWith("=")) {
        this.#cookies.delete(key);
      } else {
        this.#cookies.set(key, { pair, path });
      }
    }
    return response;
  }
}

function redirectTarget(response) {
  const value = response.headers.get("location");
  assert.ok(value, `Expected a redirect from ${new URL(response.url).pathname}, got HTTP ${response.status}`);
  return new URL(value, response.url);
}

function assertSessionCookie(response) {
  const cookie = response.headers.getSetCookie().find((header) => header.startsWith(sessionCookie + "="));
  assert.ok(cookie, "Expected an opaque RowFrame session cookie");
  assert.match(cookie, /^__Host-rowframe-session=[A-Za-z0-9_-]{43};/);
  assert.match(cookie, /;\s*Secure(?:;|$)/i);
  assert.match(cookie, /;\s*HttpOnly(?:;|$)/i);
  assert.match(cookie, /;\s*SameSite=Lax(?:;|$)/i);
  assert.match(cookie, /;\s*Path=\/(?:;|$)/i);
  assert.doesNotMatch(cookie, /;\s*Domain=/i);
  return cookie.split(";")[0];
}

async function signIn(browser, account, checkInvalidState = false) {
  const start = await browser.request("/auth/sign-in");
  let target = redirectTarget(start);
  assert.equal(target.origin, issuer);
  assert.equal(target.searchParams.get("response_type"), "code");
  assert.equal(target.searchParams.get("code_challenge_method"), "S256");
  for (const parameter of ["state", "nonce", "code_challenge"]) {
    assert.match(target.searchParams.get(parameter) ?? "", /^[A-Za-z0-9_-]{43}$/);
  }
  assert.ok(!target.searchParams.has("code_verifier"));

  for (let redirects = 0; redirects < 12; redirects++) {
    if (target.origin === app && target.pathname === "/auth/callback") {
      assert.ok(target.searchParams.has("code"), `Provider rejected the code flow: ${target.searchParams.get("error")}`);
      if (checkInvalidState) {
        const invalid = new URL(target);
        invalid.searchParams.set("state", "0".repeat(43));
        assert.equal(redirectTarget(await browser.request(invalid)).search, "?signIn=failed");
        assert.equal((await browser.request(datasetPath)).status, 401);
      }
      const callback = await browser.request(target);
      assert.equal(redirectTarget(callback).href, app + "/", "Sign-in callback failed");
      return assertSessionCookie(callback);
    }

    let response = await browser.request(target);
    if (response.status === 200 && target.pathname.startsWith("/interaction/")) {
      const form = await response.text();
      const body = form.includes("Choose a fixture account")
        ? new URLSearchParams({ account })
        : new URLSearchParams({ action: "consent" });
      response = await browser.request(target, { method: "POST", headers: { Origin: issuer }, body });
    }
    target = redirectTarget(response);
  }
  assert.fail("Fixture sign-in did not return to RowFrame");
}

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
