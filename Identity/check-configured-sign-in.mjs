//
//  check-configured-sign-in.mjs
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
import { spawn } from "node:child_process";
import { randomBytes, sign } from "node:crypto";
import { once } from "node:events";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { setTimeout as pause } from "node:timers/promises";
import { FixtureBrowser, authorize, finishSignIn, redirectTarget } from "./fixture-browser.mjs";
import { startProvider } from "./provider.mjs";

const port = 8447;
const providerPort = 8446;
const origin = `https://localhost:${port}`;
const issuer = `https://127.0.0.1:${providerPort}`;
const clientId = "rowframe+rf46";
const workspace = "fixture-test";
const subject = "rehearsal-viewer";
const sessionPath = "/api/v1/session";
const certificate = resolve(process.env.ROWFRAME_TLS_CERT ?? ".tls/localhost.pem");
const key = resolve(process.env.ROWFRAME_TLS_KEY ?? ".tls/localhost-key.pem");
const trustFile = resolve(process.env.ROWFRAME_OIDC_TRUST_FILE ?? certificate);
const tls = { cert: readFileSync(certificate), key: readFileSync(key) };
const servicePath = resolve(process.env.ROWFRAME_MYSQL_VERIFIER ?? "Service/.build/debug/RowFrameService");
const env = { ...process.env, ROWFRAME_TLS_CERT: certificate, ROWFRAME_TLS_KEY: key };
delete env.ROWFRAME_OIDC_CONFIG_FILE;

function startService(configPath) {
  const child = spawn(servicePath, ["serve", "--env", "production", "--hostname", "127.0.0.1", "--port", String(port)], {
    env: configPath ? { ...env, ROWFRAME_OIDC_CONFIG_FILE: configPath } : env,
    stdio: ["ignore", "pipe", "pipe"],
  });
  let log = "";
  for (const stream of [child.stdout, child.stderr]) {
    stream.on("data", (data) => { log = (log + data).slice(-8192); });
  }
  return {
    child,
    log: () => log,
    exited: once(child, "close"),
  };
}

async function stop(service) {
  if (service.child.exitCode === null && service.child.signalCode === null) service.child.kill();
  await service.exited;
}

async function expectStartupFailure(configPath, message) {
  const service = startService(configPath);
  try {
    const [status] = await once(service.child, "close", { signal: AbortSignal.timeout(10_000) });
    assert.notEqual(status, 0);
    assert.match(service.log(), message);
  } finally {
    await stop(service);
  }
}

function browser() {
  return new FixtureBrowser({ origin, workspaces: new Map([[workspace, { origin: issuer, clientId }]]) });
}

async function waitForService(service) {
  const probe = browser();
  for (let attempt = 0; attempt < 40; attempt++) {
    if (service.child.exitCode !== null || service.child.signalCode !== null) break;
    const health = await probe.request("/api/v1/health").catch(() => null);
    if (health?.ok) return probe;
    await pause(250);
  }
  assert.fail(service.log() || "Configured service did not become ready");
}

async function expectFailure(client, target, error, expectedWorkspace) {
  const response = await client.request(target);
  const destination = redirectTarget(response);
  assert.equal(destination.origin, origin);
  assert.equal(destination.pathname, "/");
  assert.equal(destination.searchParams.get("signIn"), error);
  assert.equal(destination.searchParams.get("workspace"), expectedWorkspace);
  assert.ok(response.headers.getSetCookie().every((cookie) => !cookie.startsWith("__Host-rowframe-session=")));
  assert.deepEqual(await (await client.request(sessionPath)).json(), { status: "signedOut" });
}

const work = mkdtempSync(join(tmpdir(), "rowframe-rf46-"));
let providerServer, service;
try {
  const clientSecret = randomBytes(32).toString("hex") + ":/%";
  const secretFile = join(work, "client-secret");
  const configPath = join(work, "oidc.json");
  writeFileSync(secretFile, clientSecret + "\n", { mode: 0o600 });
  const configuration = {
    appOrigin: origin,
    provider: { issuer, clientID: clientId, authorizationEndpoint: issuer + "/auth",
      tokenEndpoint: issuer + "/token", jwksURI: issuer + "/jwks" },
    clientSecretFile: secretFile,
    trustFile,
    rehearsalSubject: subject,
  };
  const writeSettings = (settings) => writeFileSync(configPath, JSON.stringify(settings), { mode: 0o600 });

  await expectStartupFailure(undefined, /Set ROWFRAME_OIDC_CONFIG_FILE/);
  writeSettings({ ...configuration, appOrigin: origin + "/untrusted-path" });
  await expectStartupFailure(configPath, /Invalid configured OIDC settings/);
  writeSettings({ ...configuration, clientSecretFile: join(work, "missing") });
  await expectStartupFailure(configPath, /Could not read the OIDC client secret file/);
  writeSettings(configuration);

  let claimOverride, metadataOverride;
  providerServer = startProvider({
    port: providerPort, clientId, appOrigin: origin, clientSecret, tls, environment: "RF46 rehearsal",
    accounts: new Map([[subject, "Rehearsal viewer"], ["fixture-admin", "Unassigned account"]]),
    configure(provider, signingKey) {
      provider.use(async (context, next) => {
        await next();
        if (context.path === "/.well-known/openid-configuration" && metadataOverride) {
          Object.assign(context.body, metadataOverride);
        }
        if (context.path === "/token" && context.body?.id_token && claimOverride) {
          const [header, payload] = context.body.id_token.split(".");
          const claims = JSON.parse(Buffer.from(payload, "base64url"));
          const data = header + "." + Buffer.from(JSON.stringify({ ...claims, ...claimOverride })).toString("base64url");
          context.body.id_token = data + "." + sign("RSA-SHA256", Buffer.from(data), signingKey).toString("base64url");
        }
      });
    },
  });
  await once(providerServer, "listening");
  service = startService(configPath);
  const probe = await waitForService(service);

  assert.deepEqual(await (await probe.request("/api/v1/workspaces")).json(), {
    workspaces: [{ id: workspace, label: "OIDC rehearsal workspace", environment: "test" }],
  });
  await expectFailure(probe, "/auth/sign-in?workspace=fixture", "unavailable", "fixture");
  metadataOverride = { token_endpoint: issuer + "/unexpected" };
  await expectFailure(probe, `/auth/sign-in?workspace=${workspace}`, "unavailable", workspace);
  metadataOverride = undefined;

  const cancelled = browser();
  await expectFailure(cancelled, await authorize(cancelled, { workspace }), "cancelled", workspace);
  for (const [name, value, expectedWorkspace] of [
    ["state", "0".repeat(43), null], ["iss", origin, workspace], ["iss", null, workspace],
  ]) {
    const client = browser();
    const callback = await authorize(client, { account: subject, workspace });
    if (value === null) callback.searchParams.delete(name);
    else callback.searchParams.set(name, value);
    await expectFailure(client, callback, "failed", expectedWorkspace);
  }

  for (const claims of [{ iss: origin }, { aud: "another-client" }, { nonce: "unexpected" }]) {
    claimOverride = claims;
    const client = browser();
    await expectFailure(client, await authorize(client, { account: subject, workspace }), "failed", workspace);
  }
  claimOverride = undefined;
  const unassigned = browser();
  await expectFailure(unassigned, await authorize(unassigned, { account: "fixture-admin", workspace }), "denied", workspace);

  const viewer = browser();
  await finishSignIn(viewer, await authorize(viewer, { account: subject, workspace }));
  const session = await (await viewer.request(sessionPath)).json();
  assert.equal(session.status, "signedIn");
  assert.deepEqual(session.user, { id: subject, displayName: "Rehearsal viewer", issuer });
  assert.equal(session.workspace.id, workspace);
  assert.equal(session.canManageConnection, false);
  assert.deepEqual(await (await viewer.request("/api/v1/datasets")).json(), { datasets: [] });

  const write = (path, requestOrigin) => viewer.request(path, {
    method: "POST",
    headers: { Origin: requestOrigin, "X-CSRF-Token": session.csrfToken, "Content-Type": "application/json" },
    body: JSON.stringify({ datasetId: "order-details", rows: [], columns: [], measures: ["row-count"], filters: [], inputs: [] }),
  });
  for (const path of ["/api/v1/pivots", sessionPath + "/sign-out"]) {
    const denied = await write(path, issuer);
    assert.equal(denied.status, 403);
    assert.equal((await denied.json()).code, "csrf_invalid");
  }
  const deniedPivot = await write("/api/v1/pivots", origin);
  assert.equal(deniedPivot.status, 403);
  assert.equal((await deniedPivot.json()).code, "dataset_forbidden");
  assert.equal((await write(sessionPath + "/sign-out", origin)).status, 204);
  assert.deepEqual(await (await viewer.request(sessionPath)).json(), { status: "signedOut" });

  await stop(service);
  writeSettings({ ...configuration, provider: { ...configuration.provider, requireCallbackIssuer: false } });
  service = startService(configPath);
  const compatible = await waitForService(service);
  const withoutIssuer = await authorize(compatible, { account: subject, workspace });
  withoutIssuer.searchParams.delete("iss");
  await finishSignIn(compatible, withoutIssuer);
  const incompatible = browser();
  const wrongIssuer = await authorize(incompatible, { account: subject, workspace });
  wrongIssuer.searchParams.set("iss", origin);
  await expectFailure(incompatible, wrongIssuer, "failed", workspace);

  console.log("Verified configured HTTPS OIDC, pinned discovery, callback and token validation, viewer isolation, and CSRF outside development.");
} finally {
  if (service) await stop(service);
  if (providerServer) await new Promise((done, reject) => providerServer.close((error) => error ? reject(error) : done()));
  rmSync(work, { recursive: true, force: true });
}
