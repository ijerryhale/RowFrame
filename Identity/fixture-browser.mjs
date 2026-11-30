//
//  fixture-browser.mjs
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

export const app = "https://127.0.0.1:8443";
export const issuer = "https://127.0.0.1:8444";
export const testIssuer = "https://127.0.0.1:8445";
const providers = new Map([
  ["fixture", { origin: issuer, clientId: "rowframe-local" }],
  ["fixture-test", { origin: testIssuer, clientId: "rowframe-test" }],
]);
const sessionCookie = "__Host-rowframe-session";

export class FixtureBrowser {
  #cookies = new Map();

  constructor({ origin = app, workspaces = providers } = {}) {
    this.origin = origin;
    this.workspaces = workspaces;
  }

  async request(target, init = {}) {
    const url = new URL(target, this.origin);
    assert.ok(url.origin === this.origin || [...this.workspaces.values()].some(({ origin }) => origin === url.origin),
      "Unexpected redirect origin");
    const headers = new Headers(init.headers);
    if (!headers.has("Cookie")) {
      const cookies = [...this.#cookies.values()].filter(({ host, path }) =>
        host === url.hostname && (url.pathname === path || url.pathname.startsWith(path.endsWith("/") ? path : path + "/")),
      );
      if (cookies.length) headers.set("Cookie", cookies.map(({ pair }) => pair).join("; "));
    }
    const response = await fetch(url, { ...init, headers, redirect: "manual", signal: AbortSignal.timeout(8000) });
    for (const cookie of response.headers.getSetCookie()) {
      const [pair, ...attributes] = cookie.split(";").map((part) => part.trim());
      const name = pair.slice(0, pair.indexOf("="));
      const path = attributes.find((attr) => attr.toLowerCase().startsWith("path="))?.slice(5) ?? "/";
      const key = `${url.hostname} ${name} ${path}`;
      if (attributes.some((attr) => attr.toLowerCase() === "max-age=0") || pair.endsWith("=")) {
        this.#cookies.delete(key);
      } else {
        this.#cookies.set(key, { pair, host: url.hostname, path });
      }
    }
    return response;
  }
}

export function redirectTarget(response) {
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

export async function authorize(browser, { account, workspace = "fixture" }) {
  const provider = browser.workspaces.get(workspace);
  assert.ok(provider, "Unknown fixture workspace");
  const start = await browser.request(`/auth/sign-in?${new URLSearchParams({ workspace })}`);
  let target = redirectTarget(start);
  assert.equal(target.origin, provider.origin);
  assert.equal(target.searchParams.get("client_id"), provider.clientId);
  assert.equal(target.searchParams.get("redirect_uri"), browser.origin + "/auth/callback");
  assert.equal(target.searchParams.get("response_type"), "code");
  assert.equal(target.searchParams.get("code_challenge_method"), "S256");
  for (const parameter of ["state", "nonce", "code_challenge"]) {
    assert.match(target.searchParams.get(parameter) ?? "", /^[A-Za-z0-9_-]{43}$/);
  }
  assert.ok(!target.searchParams.has("code_verifier"));

  for (let redirects = 0; redirects < 12; redirects++) {
    if (target.origin === browser.origin && target.pathname === "/auth/callback") {
      assert.equal(target.searchParams.get("iss"), provider.origin);
      return target;
    }

    assert.equal(target.origin, provider.origin);
    let response = await browser.request(target);
    if (response.status === 200 && target.pathname.startsWith("/interaction/")) {
      const form = await response.text();
      let selection = { action: "cancel" };
      if (account !== undefined) {
        selection = form.includes("Choose a fixture account") ? { account } : { action: "consent" };
      }
      const body = new URLSearchParams(selection);
      response = await browser.request(target, { method: "POST", headers: { Origin: provider.origin }, body });
    }
    target = redirectTarget(response);
  }
  assert.fail("Fixture sign-in did not return to RowFrame");
}

export async function finishSignIn(browser, target) {
  assert.ok(target.searchParams.has("code"), `Provider rejected the code flow: ${target.searchParams.get("error")}`);
  const callback = await browser.request(target);
  assert.equal(redirectTarget(callback).href, browser.origin + "/", "Sign-in callback failed");
  return assertSessionCookie(callback);
}

export async function signIn(browser, account, workspace = "fixture") {
  const target = await authorize(browser, { account, workspace });
  return finishSignIn(browser, target);
}
