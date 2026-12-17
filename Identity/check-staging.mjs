//
//  check-staging.mjs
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
import { execFileSync, spawn } from "node:child_process";
import { randomBytes } from "node:crypto";
import { once } from "node:events";
import { mkdirSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { setTimeout as pause } from "node:timers/promises";
import { configureWorkspaceDatabases } from "../Database/check-configured-workspaces.mjs";
import { until, withDesktop } from "../Database/fixture-desktop.mjs";
import { checkPilotSQL, pilotOperators, pilotRestriction } from "../Database/check-pilot-sql.mjs";
import { qualifyBrowsers } from "../Database/check-staging-browsers.mjs";
import { benchmarkPostgresGrouping, postgresBenchmarkSQL } from "../Database/postgres-grouping-benchmark.mjs";
import { savedDefinition } from "../Database/report-fixture.mjs";
import { FixtureBrowser, signIn } from "./fixture-browser.mjs";
import { startProvider } from "./provider.mjs";

const [, , work, mode] = process.argv;
const pilot = mode === "--pilot-sql";
const mixed = mode === "--qualify-mixed";
const qualification = mode === "--qualify" || mixed;
const { ROWFRAME_MYSQL_TEST_ADMIN_CNF: adminConfig, ROWFRAME_TLS_CERT: certificate } = process.env;
assert.ok(work && adminConfig && certificate, "Run the disposable staging rehearsal through Database/check-release.sh.");
const workspace = "sales-staging";
const review = "sales-review";
const app = "https://127.0.0.1:8447";
const providerPort = 8446;
const issuer = `https://127.0.0.1:${providerPort}`;
const clientId = "rowframe-staging-rehearsal";
const roster = [
  [workspace, "sales-analyst", "Staging analyst", "broadAnalyst"],
  [workspace, "sales-peer", "Staging peer", "broadAnalyst"],
  [review, "sales-peer", "Staging peer", "broadAnalyst"],
].map(([workspace, subject, displayName, role]) => ({ workspace, issuer, subject, displayName, role }));
const operators = pilot ? pilotOperators : qualification ? pilotOperators.filter(({ role }) => role === "administrator") : [];
roster.push(...operators.map((member) => ({ ...member, workspace, issuer })));
if (mixed) {
  roster.push(...roster.filter(({ subject }) => ["sales-analyst", "sales-operator"].includes(subject))
    .map((member) => ({ ...member, workspace: review })));
}
const workspaces = [{ id: workspace, label: "Sales staging", environment: "test",
  ...(pilot ? { restrictedSources: [pilotRestriction] } : {}) },
  { id: review, label: "Sales review", environment: "test" }];
const name = "RF51 saved sales report";
const input = {
  name, definition: savedDefinition({
    datasetId: `source.${Buffer.from("rowframe_fixture").toString("base64url")}.${Buffer.from("approved_order_details").toString("base64url")}`,
    rows: [], columns: [], measures: ["row-count"], filters: [], inputs: [],
  }),
};
const sessionPath = "/api/v1/session";
const reports = "/api/v1/reports";
const mysqlArgs = [`--defaults-file=${adminConfig}`];
const mysql = process.env.MYSQL_BIN ?? "mysql";
const expectedCount = execFileSync(mysql, [...mysqlArgs, "--batch", "--skip-column-names", "--execute",
  "SELECT COUNT(*) FROM rowframe_fixture.approved_order_details"], { encoding: "utf8", timeout: 5_000 }).trim();

const state = join(work, "staging");
mkdirSync(state, { mode: 0o700 });
const clientSecret = randomBytes(32).toString("hex");
const clientSecretFile = join(state, "client-secret");
const membershipsFile = join(state, "memberships.json");
const config = join(state, "oidc.json");
const write = (path, value) => writeFileSync(path, value, { mode: 0o600 });
function setMembers(members) {
  const next = membershipsFile + ".next";
  write(next, JSON.stringify(members));
  renameSync(next, membershipsFile);
}
setMembers(roster);
write(clientSecretFile, clientSecret + "\n");
write(config, JSON.stringify({ appOrigin: app, clientSecretFile, membershipsFile, workspaces,
  trustFile: process.env.ROWFRAME_OIDC_TRUST_FILE,
  provider: { issuer, clientID: clientId, authorizationEndpoint: issuer + "/auth",
    tokenEndpoint: issuer + "/token", jwksURI: issuer + "/jwks" },
}));
const schemas = qualification ? ["rowframe_catalog", "rowframe_grouping"] : undefined;
const env = { ...process.env, ...configureWorkspaceDatabases(state, workspaces.map(({ id }) => id), schemas),
  ROWFRAME_OIDC_CONFIG_FILE: config };
delete env.ROWFRAME_FIXTURE_ROW_POLICY_FILE;
const postgresReferences = { tlsTrust: "pg-staging-ca", secretRef: "pg-staging-reader" };
const postgresProfile = { engine: "postgresql", name: "Staging PostgreSQL", host: "localhost",
  port: Number(env.ROWFRAME_TEST_POSTGRES_PORT), database: "rowframe_fixture", schema: "rowframe_fixture", ...postgresReferences,
  allowedSchemas: ["rowframe_catalog", "rowframe_grouping"],
  allowedViews: [{ schema: "rowframe_fixture", view: "approved_order_details" }] };
if (mixed) {
  env.ROWFRAME_POSTGRES_ACTIVATION_ENABLED = "1";
  const resources = JSON.parse(readFileSync(env.ROWFRAME_MYSQL_PROFILE_RESOURCES_FILE));
  resources.trust[postgresReferences.tlsTrust] = join(env.ROWFRAME_TEST_POSTGRES_FIXTURE, "tls", "ca.pem");
  resources.secrets[postgresReferences.secretRef] = { username: "rowframe_query",
    passwordFile: join(env.ROWFRAME_TEST_POSTGRES_FIXTURE, "reporting-password") };
  write(env.ROWFRAME_MYSQL_PROFILE_RESOURCES_FILE, JSON.stringify(resources));
  const network = JSON.parse(readFileSync(env.ROWFRAME_MYSQL_NETWORK_POLICY_FILE));
  network.push({ engine: "postgresql", host: postgresProfile.host, port: postgresProfile.port, address: "127.0.0.1",
    workspaceProfiles: { [workspace]: [postgresReferences], [review]: [postgresReferences] } });
  write(env.ROWFRAME_MYSQL_NETWORK_POLICY_FILE, JSON.stringify(network));
}
const release = (name) => join(work, "releases", name);
const executable = (name) => join(release(name), "RowFrameService");
for (const { id } of workspaces) {
  const receipt = JSON.parse(execFileSync(executable("initial"), ["configure-mysql-profile", id,
    join(env.ROWFRAME_MYSQL_PROFILE_DIR, id + ".json"), "--save"], { env, encoding: "utf8", timeout: 15_000 }));
  assert.equal(receipt.workspace, id);
  assert.equal(receipt.saved, true);
  assert.match(receipt.connection.tlsVersion, /^TLSv1\.[23]$/);
}
console.log("Activated both workspace profiles through MySQL connections with verified TLS.");

function browser() {
  return new FixtureBrowser({ origin: app, workspaces: new Map(workspaces.map(({ id }) => [id, { origin: issuer, clientId }])) });
}

let service, provider;
async function startRelease(slot, seconds = "3600", overrides = {}) {
  const directory = release(slot);
  const child = spawn(executable(slot), ["serve", "--env", "production", "--hostname", "127.0.0.1", "--port", "8447"], {
    cwd: directory, env: { ...env, ...overrides, ROWFRAME_WEB_ROOT: join(directory, "web"), ROWFRAME_SESSION_LIFETIME_SECONDS: seconds },
    stdio: ["ignore", "pipe", "pipe"],
  });
  service = { child, closed: once(child, "close") };
  let log = "";
  for (const stream of [child.stdout, child.stderr]) stream.on("data", (chunk) => { log = (log + chunk).slice(-4096); });
  try {
    await until(async () => {
      if (child.exitCode !== null || child.signalCode !== null) return false;
      return (await browser().request("/api/v1/health")).ok;
    }, `Staged service ${slot} did not become ready`);
  } catch (error) {
    throw new Error(log || error.message, { cause: error });
  }
  const client = browser();
  const shell = await client.request("/");
  assert.equal(shell.status, 200);
  const html = await shell.text();
  for (const extension of ["js", "css"]) {
    const asset = new RegExp(`/assets/[^" ]+\\.${extension}`).exec(html)?.[0];
    assert.ok(asset, `Missing ${extension} asset in ${slot}`);
    assert.equal((await client.request(asset)).status, 200);
  }
  assert.match(await (await client.request("/api/v1/openapi.yaml")).text(), /^openapi: /m);
}

async function stopRelease() {
  if (!service) return;
  const { child, closed } = service;
  if (child.exitCode === null && child.signalCode === null) child.kill();
  await closed;
  service = undefined;
}

async function json(response, status) {
  const data = await response.json();
  assert.equal(response.status, status, JSON.stringify(data));
  return data;
}

async function analyst(client = browser()) {
  return signedIn(workspace, "sales-analyst", client);
}

async function signedIn(id, account, client = browser()) {
  await signIn(client, account, id);
  const session = await json(await client.request(sessionPath), 200);
  assert.equal(session.status, "signedIn");
  assert.equal(session.user.issuer, issuer);
  assert.equal(session.user.id, account);
  assert.equal(session.workspace.id, id);
  return {
    get: (path) => client.request(path),
    write: (method, path, body, revision) => client.request(path, { method,
      headers: { Origin: app, "X-CSRF-Token": session.csrfToken,
        ...(revision ? { "If-Match": `"${revision}"` } : {}),
        ...(body ? { "Content-Type": "application/json" } : {}),
      }, body: body && JSON.stringify(body),
    }),
  };
}

async function refresh(owner, path, report) {
  const { queryId, report: received } = await json(await owner.write("POST", path + "/refresh"), 202);
  assert.deepEqual(received, report);
  await assertCount(owner, queryId, expectedCount);
}

async function assertCount(owner, queryId, count) {
  const result = await until(async () => {
    const query = await json(await owner.get(`/api/v1/pivots/${queryId}`), 200);
    return query.status === "completed" && query.result;
  }, "Staged pivot did not complete");
  assert.deepEqual(result.cells, [{ row: 0, column: 0, values: [{ type: "integer", value: count }] }]);
}

async function rehearseActivationPause() {
  const connection = (id) => `/api/v1/workspaces/${id}/connection`;
  const admin = await signedIn(review, "sales-operator");
  const active = await json(await admin.write("PUT", connection(review), postgresProfile), 200);
  assert.deepEqual(active.profile, postgresProfile);
  const original = await json(await (await analyst()).write("POST", reports, input), 201);
  const path = `${reports}/${original.id}`;
  await stopRelease();
  await startRelease("initial", "3600", { ROWFRAME_POSTGRES_ACTIVATION_ENABLED: "0" });

  for (const id of [workspace, review]) {
    const operator = await signedIn(id, "sales-operator");
    const settings = await json(await operator.get(connection(id)), 200);
    assert.equal(settings.profile.engine, id === review ? "postgresql" : "mysql");
    assert.ok(settings.selections.every(({ engine }) => engine !== "postgresql"));
    for (const [method, suffix] of [["POST", "/test"], ["PUT", ""]]) {
      const outcome = await json(await operator.write(method, connection(id) + suffix, postgresProfile), 422);
      assert.equal(outcome.code, "connection_engine_unavailable");
    }
  }
  const mysqlAnalyst = await analyst();
  const run = await json(await mysqlAnalyst.write("POST", "/api/v1/pivots", input.definition.pivot), 202);
  await assertCount(mysqlAnalyst, run.queryId, expectedCount);
  assert.deepEqual(await json(await mysqlAnalyst.get(path), 200), original);
  await refresh(mysqlAnalyst, path, original);

  const pgAnalyst = await signedIn(review, "sales-analyst");
  const { datasets } = await json(await pgAnalyst.get("/api/v1/datasets"), 200);
  const approved = datasets.find(({ label }) => label === "rowframe_fixture.approved_order_details");
  assert.ok(approved);
  const pgRun = await json(await pgAnalyst.write("POST", "/api/v1/pivots", { ...input.definition.pivot, datasetId: approved.id }), 202);
  await assertCount(pgAnalyst, pgRun.queryId, postgresBenchmarkSQL("SELECT COUNT(*) FROM rowframe_fixture.approved_order_details")[0]);
  await stopRelease();
  await startRelease("initial");
  const resumed = await signedIn(review, "sales-operator");
  const tested = await json(await resumed.write("POST", connection(review) + "/test", postgresProfile), 200);
  assert.match(tested.tlsVersion, /^TLSv1\.[23]$/);
  console.log("RF73 staging recovery passed. Pausing PostgreSQL activation preserved the active PostgreSQL profile and MySQL sign-in, Run, and saved Refresh.");
}

async function checkBrowser(report, lifetime) {
  await withDesktop("edge", certificate, async ({ evaluate, navigate }) => {
    const wait = (fn, ...args) => until(() => evaluate(fn, ...args), "Waiting for " + fn.toString());
    const click = (selector) => wait((selector) => {
      const button = document.querySelector(selector);
      if (!button || button.disabled) return false;
      button.click();
      return true;
    }, selector);
    const button = (label) => wait((label) => {
      const target = [...document.querySelectorAll("button")].find((button) => button.textContent === label && !button.disabled);
      if (!target) return false;
      target.click();
      return true;
    }, label);
    const select = (selector, value) => wait((selector, value) => {
      const control = document.querySelector(selector);
      if (!control || control.disabled || ![...control.options].some((option) => option.value === value)) return false;
      control.value = value;
      control.dispatchEvent(new Event("change", { bubbles: true }));
      return true;
    }, selector, value);
    const visible = (label) => wait((label) => document.body?.innerText.includes(label), label);
    const signInUI = async (id, message) => {
      await click(`button[name=account][value='${id}']`);
      await wait((message) => {
        const consent = document.querySelector('button[value="consent"]');
        if (consent) { consent.click(); return false; }
        return document.body?.innerText.includes(message);
      }, message);
    };
    const reportName = ".save-report input";
    const draft = "RF51 unsaved after expiry";
    const renameDraft = (value) => wait((selector, value) => {
      const input = document.querySelector(selector);
      if (!input || input.disabled) return false;
      Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, "value").set.call(input, value);
      input.dispatchEvent(new Event("input", { bubbles: true }));
      return true;
    }, reportName, value);
    const openDataset = () => wait(() => {
      const source = [...document.querySelectorAll(".dataset-link")]
        .find(({ textContent }) => textContent.includes("approved_order_details"));
      if (!source || source.disabled) return false;
      source.click();
      return true;
    });
    const chooseWorkspace = (id) => select("#sign-in-workspace", id);
    const emptyWorkspace = async (label) => {
      await wait((label) => document.querySelector("#workspace-heading")?.textContent === label &&
        !!document.querySelector(".dataset-link") && !document.querySelector(".report-editor, .pivot-results table"), label);
      await wait(() => document.querySelector(".report-pickers select")?.disabled === false);
      assert.deepEqual(await evaluate(() => [...document.querySelector(".report-pickers select").options].map(({ value }) => value)), [""]);
    };

    await navigate(app + "/");
    await chooseWorkspace(workspace);
    await button("Sign in");
    await signInUI("sales-analyst", "Signed in as Staging analyst");
    await select(".report-pickers select", report.id);
    await button("Refresh saved report");
    await wait(() => !!document.querySelector(".pivot-results table"));
    await renameDraft(draft);
    await visible("Unsaved changes");
    await pause(lifetime * 1_000);
    await button("Run pivot");
    await visible("Your session ended. Sign in again to continue.");
    await button("Sign in");
    await signInUI("sales-analyst", "Signed in as Staging analyst");
    await visible("Unsaved draft restored.");
    assert.equal(await evaluate((selector) => document.querySelector(selector)?.value, reportName), draft);
    assert.equal(await evaluate(() => !!document.querySelector(".pivot-results table")), false);

    setMembers(roster.filter(({ subject }) => subject !== "sales-analyst"));
    try {
      await button("Run pivot");
      await visible("Your session ended. Sign in again to continue.");
      await button("Sign in");
      await signInUI("sales-analyst", "This account doesn’t have access to the selected workspace.");
      await button("Sign in");
      await signInUI("sales-peer", "Signed in as Staging peer");
      await emptyWorkspace("Sales staging");
    } finally {
      setMembers(roster);
    }

    await openDataset();
    await renameDraft("RF51 draft in primary workspace");
    await visible("Unsaved changes");
    await button("Switch workspace");
    await chooseWorkspace(review);
    await button("Continue to sign in");
    await signInUI("sales-peer", "Signed in as Staging peer");
    await emptyWorkspace("Sales review");
    await button("Sign out");
    await wait(() => !!document.querySelector(".sign-in-form") && !document.querySelector(".dataset-browser"));
  });
  console.log("Verified browser expiry, same-account draft recovery, membership revocation, account and workspace isolation, and sign-out.");
}

async function checkDeployment() {
  const lifetime = 15;
  await startRelease("initial", String(lifetime));
  const first = await analyst();
  const original = await json(await first.write("POST", reports, input), 201);
  assert.deepEqual(original.definition, input.definition);
  const path = reports + "/" + original.id;
  await refresh(first, path, original);
  await checkBrowser(original, lifetime);
  assert.equal((await first.get(path)).status, 401, "The server must reject the expired session cookie.");

  const backup = execFileSync(process.env.MYSQLDUMP_BIN, [...mysqlArgs, "--single-transaction", "--no-tablespaces",
    "--set-gtid-purged=OFF", "--databases", "rowframe_reports"], { timeout: 10_000 });
  const old = browser();
  const beforeRestart = await analyst(old);
  assert.equal((await beforeRestart.get(path)).status, 200);
  await stopRelease();
  await startRelease("candidate");
  assert.deepEqual(await json(await old.request(sessionPath), 200), { status: "signedOut" });
  assert.equal((await old.request(path)).status, 401);
  const deployed = await analyst(old);
  assert.deepEqual(await json(await deployed.get(path), 200), original);
  await refresh(deployed, path, original);
  const edit = await json(await deployed.write("PUT", path, { ...input, name: "RF51 edited on candidate" }, original.updatedAt), 200);
  assert.notEqual(edit.updatedAt, original.updatedAt);
  await stopRelease();
  await startRelease("initial");
  const rolledBack = await analyst();
  assert.deepEqual(await json(await rolledBack.get(path), 200), edit);
  await stopRelease();
  execFileSync(mysql, mysqlArgs, { input: backup, timeout: 10_000 });
  await startRelease("initial");
  const restored = await analyst();
  assert.deepEqual(await json(await restored.get(path), 200), original);
  await refresh(restored, path, original);
  assert.equal((await restored.write("POST", sessionPath + "/sign-out")).status, 204);
  assert.equal((await restored.get(path)).status, 401);
  console.log("Verified a saved report across release replacement, application rollback, and MySQL backup restore.");
}

try {
  provider = startProvider({ port: providerPort, clientId, appOrigin: app, clientSecret, environment: "Staging rehearsal",
    tls: { cert: readFileSync(certificate), key: readFileSync(process.env.ROWFRAME_TLS_KEY) },
    accounts: new Map(roster.map(({ subject, displayName }) => [subject, displayName])),
  });
  await once(provider, "listening");
  if (pilot) {
    await startRelease("initial");
    await checkPilotSQL({ browser, workspace });
  } else if (qualification) {
    await startRelease("initial");
    if (mixed) {
      await rehearseActivationPause();
      benchmarkPostgresGrouping(postgresBenchmarkSQL);
    }
    const plans = [{ workspace }, ...(mixed ? [{ workspace: review, engine: "postgresql", referenceSQL: postgresBenchmarkSQL }] : [])];
    const failures = [];
    for (const plan of plans) {
      try {
        await qualifyBrowsers({ browser, app, certificate, ...plan });
      } catch (error) {
        failures.push(error);
      }
    }
    if (failures.length) throw new AggregateError(failures, "Browser qualification failed");
  } else {
    await checkDeployment();
  }
} finally {
  await stopRelease();
  if (provider) await new Promise((done, reject) => provider.close((error) => error ? reject(error) : done()));
}
