//
//  check-mixed-workspaces.mjs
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
import { writeFileSync } from "node:fs";
import { app, issuer, testIssuer, FixtureBrowser, signIn } from "../Identity/fixture-browser.mjs";
import { until } from "./fixture-desktop.mjs";
import { savedDefinition } from "./report-fixture.mjs";

const env = process.env;
assert.equal(env.ROWFRAME_TEST_MIXED_ENGINES, "1", "Use the disposable --mixed-smoke workflow.");
const postgresDirectory = env.ROWFRAME_TEST_POSTGRES_FIXTURE;
const postgresPort = Number(env.ROWFRAME_TEST_POSTGRES_PORT);
const mysqlPort = Number(env.ROWFRAME_MYSQL_PORT);
const postgresWorkspace = "fixture-test";
const mysqlWorkspace = "fixture";
const refs = { tlsTrust: "smoke-postgres-ca", secretRef: "smoke-postgres-reader" };
const view = { schema: "rowframe_fixture", view: "approved_order_details" };
const postgresProfile = { engine: "postgresql", name: "Release PostgreSQL fixture", host: "localhost", port: postgresPort,
  database: "rowframe_fixture", schema: view.schema, ...refs, allowedSchemas: [], allowedViews: [view] };

writeFileSync(env.ROWFRAME_MYSQL_NETWORK_POLICY_FILE, JSON.stringify([
  { engine: "mysql", host: "127.0.0.1", address: "127.0.0.1", port: mysqlPort },
  { engine: "postgresql", host: "localhost", address: "127.0.0.1", port: postgresPort,
    workspaceProfiles: { [postgresWorkspace]: [refs] } },
]));
writeFileSync(env.ROWFRAME_MYSQL_PROFILE_RESOURCES_FILE, JSON.stringify({
  trust: { [refs.tlsTrust]: `${postgresDirectory}/tls/ca.pem` },
  secrets: { [refs.secretRef]: { username: "rowframe_query", passwordFile: `${postgresDirectory}/reporting-password` } },
}));

function mysqlSQL(statement) {
  return execFileSync(env.MYSQL_BIN, [`--defaults-file=${env.ROWFRAME_MYSQL_TEST_ADMIN_CNF}`,
    "--batch", "--skip-column-names", "--execute", statement], { encoding: "utf8", timeout: 5000 }).trim();
}

function postgresSQL(statement, database = "rowframe_fixture") {
  return execFileSync(env.ROWFRAME_TEST_POSTGRES_PSQL, ["-XAtw", "-v", "ON_ERROR_STOP=1", "-h", postgresDirectory,
    "-p", String(postgresPort), "-U", "rowframe_fixture_admin", "-d", database, "-c", statement],
  { encoding: "utf8", timeout: 5000 }).trim();
}

async function session(workspace, account = "fixture-analyst") {
  const browser = new FixtureBrowser();
  await signIn(browser, account, workspace);
  const status = await json(await browser.request("/api/v1/session"), 200);
  assert.equal(status.user.id, account);
  assert.equal(status.workspace.id, workspace);
  return {
    get: (path) => browser.request(path),
    write: (method, path, body) => browser.request(path, {
      method, headers: { Origin: app, "X-CSRF-Token": status.csrfToken, "Content-Type": "application/json" },
      body: JSON.stringify(body),
    }),
  };
}

async function json(response, status, code) {
  const body = await response.json();
  assert.equal(response.status, status, `${new URL(response.url).pathname}: ${JSON.stringify(body)}`);
  assert.equal(response.headers.get("cache-control"), "no-store");
  if (code) assert.equal(body.code, code);
  return body;
}

async function report(response, status) {
  const body = await json(response, status);
  assert.match(body.id, /^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/);
  assert.equal(response.headers.get("etag"), `"${body.updatedAt}"`);
  return body;
}

const reports = "/api/v1/reports";
const pivots = "/api/v1/pivots";
const customerNumber = "124";
const measures = ["row-count", "sum-line-amount"];
const aggregates = `SELECT COUNT(*), SUM(line_amount) FROM rowframe_fixture.approved_order_details WHERE customer_number = ${customerNumber}`;
const engines = [
  { name: "MySQL", workspace: mysqlWorkspace, dataset: ({ id }) => id === "order-details",
    reference: () => mysqlSQL(aggregates).split("\t"),
    insert: () => mysqlSQL(`INSERT INTO rowframe_fixture.sales_order_items
      (order_number, product_id, line_number, quantity_ordered, unit_price) VALUES (10001, 9, 4, 3, 0.35)`) },
  { name: "PostgreSQL", workspace: postgresWorkspace, dataset: ({ id }) => id.startsWith("postgres-published."),
    reference: () => postgresSQL(aggregates).split("|"),
    insert: () => postgresSQL(`INSERT INTO rowframe_fixture.sales_order_items VALUES
      (72001, 'RF72_REFRESH', 124, 'Cedar & Coast Outfitters', 'USA', 12, 'Camping & Shelter', '2024-02-12', 1, 12.35, 'store')`) },
];

async function assertPivot(caller, queryId, [count, amount]) {
  const state = await until(async () => {
    const job = await json(await caller.get(`${pivots}/${queryId}`), 200);
    return !["queued", "running"].includes(job.status) && job;
  }, `Waiting for the pivot ${queryId}`);
  assert.equal(state.status, "completed", JSON.stringify(state.error));
  assert.deepEqual(state.result.measures.map(({ id }) => id), measures);
  assert.deepEqual(state.result.cells, [{ row: 0, column: 0, values: [
    { type: "integer", value: count }, { type: "decimal", value: amount },
  ] }]);
}

async function runAndSave(engine) {
  const caller = await session(engine.workspace);
  const { datasets } = await json(await caller.get("/api/v1/datasets"), 200);
  const dataset = datasets.find(engine.dataset);
  assert.ok(dataset, `Expected the ${engine.name} fixture dataset.`);
  const pivot = { datasetId: dataset.id, rows: [], columns: [], measures, inputs: [],
    filters: [{ fieldId: "customer", operator: "equals", value: { type: "member", value: customerNumber } }] };
  const initial = engine.reference();
  const receipt = await json(await caller.write("POST", pivots, pivot), 202);
  await assertPivot(caller, receipt.queryId, initial);
  const definition = savedDefinition(pivot);
  const saved = await report(await caller.write("POST", reports, { name: `${engine.name} release smoke`, definition }), 201);
  assert.deepEqual(saved.definition, definition);
  return { ...engine, saved, initial };
}

async function reopenAndRefresh({ name, workspace, saved, reference, initial, insert }, other) {
  const caller = await session(workspace);
  const path = `${reports}/${saved.id}`;
  assert.deepEqual(await report(await caller.get(path), 200), saved);
  const list = await json(await caller.get(reports), 200);
  assert.deepEqual(list.reports.map(({ id }) => id), [saved.id]);
  await json(await caller.get(`${reports}/${other.saved.id}`), 404, "report_not_found");
  await json(await caller.write("POST", `${reports}/${other.saved.id}/refresh`), 404, "report_not_found");
  insert();
  const current = reference();
  assert.notDeepEqual(current, initial, `${name} SQL reference should change after the fixture insert.`);
  const receipt = await json(await caller.write("POST", `${path}/refresh`), 202);
  assert.deepEqual(receipt.report, saved);
  await assertPivot(caller, receipt.queryId, current);
  console.log(`${name} report reopened and refreshed against live SQL with workspace isolation.`);
}

function start(command, args) {
  const child = spawn(command, args, { stdio: ["ignore", "pipe", "pipe"] });
  let log = "";
  child.on("error", (error) => { log += error.message; });
  for (const stream of [child.stdout, child.stderr]) stream.on("data", (chunk) => { log = (log + chunk).slice(-8192); });
  const closed = new Promise((resolve) => child.once("close", resolve));
  return {
    log: () => log,
    async stop() {
      child.kill();
      const timeout = setTimeout(() => child.kill("SIGKILL"), 5000);
      try { await closed; } finally { clearTimeout(timeout); }
    },
  };
}

const provider = start(process.execPath, ["Identity/provider.mjs"]);
const service = start(env.ROWFRAME_MYSQL_VERIFIER, ["serve", "--env", "development"]);
try {
  for (const url of [app + "/api/v1/health", ...[issuer, testIssuer].map((origin) => origin + "/.well-known/openid-configuration")]) {
    await until(async () => (await fetch(url, { signal: AbortSignal.timeout(1000) })).ok, `Waiting for ${url}`);
  }
  const admin = await session(postgresWorkspace, "fixture-test-admin");
  const connection = `/api/v1/workspaces/${postgresWorkspace}/connection`;
  const tested = await json(await admin.write("POST", `${connection}/test`, postgresProfile), 200);
  assert.match(tested.tlsVersion, /^TLSv1\.[23]$/);
  const activated = await json(await admin.write("PUT", connection, postgresProfile), 200);
  assert.deepEqual(activated.profile, postgresProfile);

  const [mysql, postgres] = await Promise.all(engines.map(runAndSave));
  await reopenAndRefresh(mysql, postgres);
  await reopenAndRefresh(postgres, mysql);
  const stored = JSON.parse(postgresSQL(`SELECT json_agg(json_build_array(id, workspace_id, definition->'pivot'->>'datasetId')
    ORDER BY workspace_id) FROM rowframe_reports.saved_reports`, "rowframe_reports"));
  assert.deepEqual(stored, [mysql, postgres].map(({ saved, workspace }) => [saved.id, workspace, saved.definition.pivot.datasetId]));
  console.log("The running service saved both reports in the selected PostgreSQL report store.");
} catch (error) {
  console.error(service.log(), provider.log());
  throw error;
} finally {
  await Promise.all([service.stop(), provider.stop()]);
}
