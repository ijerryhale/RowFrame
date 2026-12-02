//
//  check-query-diagnostics.mjs
//  RowFrame
//
//  Copyright (c) 2026 Jerry Hale.
//
//  This file is part of RowFrame and is licensed under the GNU Affero
//  General Public License, version 3 only. See LICENSE for the full text.
//
//  SPDX-License-Identifier: AGPL-3.0-only
//

// Correlate Run and Refresh requests with server diagnostics and check that trace output redacts sensitive data.

import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { existsSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { setTimeout as pause } from "node:timers/promises";
import { app, FixtureBrowser, signIn } from "../Identity/fixture-browser.mjs";
import { assertTerminal, diagnosticLog, pivotDiagnostics, serverID } from "./pivot-diagnostic-fixture.mjs";
import { savedDefinition } from "./report-fixture.mjs";

const workspace = "fixture-test";
const directory = process.env.ROWFRAME_MYSQL_PROFILE_DIR;
const adminCnf = process.env.ROWFRAME_MYSQL_TEST_ADMIN_CNF;
assert.ok(directory && adminCnf && diagnosticLog, "Use the disposable workspace fixture.");
const profilePath = join(directory, workspace + ".json");
const previousProfile = existsSync(profilePath) ? readFileSync(profilePath) : undefined;
const definitions = join(directory, "datasets", workspace);
assert.ok(!existsSync(definitions), "The disposable workspace should have no saved dataset definitions.");

const requestMarker = "rf42-client-id-7a8489";
const inputMarker = "rf42-input-marker-08d2f2";
const filterMarker = "rf42-filter-marker-280cf3";
const rowMarker = "rf42-result-member-6deb2a";
const resultValue = "9876543210987654321.27";
const encode = (value) => Buffer.from(value).toString("base64url");
const field = (name) => "field." + encode(name);
const source = `source.${encode("rowframe_catalog")}.${encode("rf42_diagnostics")}`;
const dataset = source.replace(/^source\./, "curated.");
const config = `/api/v1/workspaces/${workspace}`;
const pivots = "/api/v1/pivots";
const reports = "/api/v1/reports";
const table = "rowframe_catalog.rf42_diagnostics";
let savedId;

function sql(statement) {
  execFileSync(process.env.MYSQL_BIN ?? "mysql", [`--defaults-file=${adminCnf}`, "--execute", statement], { timeout: 5000 });
}

async function client(account) {
  const browser = new FixtureBrowser();
  const cookie = await signIn(browser, account, workspace);
  const { csrfToken } = await (await browser.request("/api/v1/session")).json();
  assert.ok(csrfToken);
  return {
    cookie, csrfToken,
    request: (path, method = "GET", body) => browser.request(path, {
      method, headers: { Origin: app, "X-CSRF-Token": csrfToken, "Content-Type": "application/json", "X-Request-ID": requestMarker },
      body: body === undefined ? undefined : JSON.stringify(body),
    }),
  };
}

async function body(response, status) {
  assert.equal(response.status, status);
  return response.json();
}

async function completed(client, queryId) {
  for (let attempt = 0; attempt < 60; attempt++) {
    const query = await body(await client.request(`${pivots}/${queryId}`), 200);
    if (query.status === "completed") return query.result;
    assert.ok(["queued", "running"].includes(query.status), "Diagnostic fixture pivot failed.");
    await pause(75);
  }
  assert.fail("Diagnostic fixture pivot did not complete.");
}

try {
  sql(`CREATE TABLE ${table} (id INT PRIMARY KEY, region VARCHAR(12), label VARCHAR(64), channel VARCHAR(12),
    input_key VARCHAR(64), filter_key VARCHAR(64), reading DECIMAL(24, 2));
    INSERT INTO ${table} VALUES
    (1, 'North', '${rowMarker}', 'Web', '${inputMarker}', '${filterMarker}', ${resultValue}),
    (2, 'South', 'Second', 'Store', '${inputMarker}', '${filterMarker}', 1.58),
    (3, 'North', 'Excluded', 'Store', '${inputMarker}', 'filtered-out', 2.50),
    (4, 'South', 'Excluded', 'Web', 'wrong-input', '${filterMarker}', 3.50);
    GRANT SELECT ON ${table} TO 'rowframe_query'@'127.0.0.1'`);
  const operator = await client("fixture-test-admin");
  const analyst = await client("fixture-analyst");
  const { profile } = await body(await operator.request(`${config}/connection`), 200);
  await body(await operator.request(`${config}/connection`, "PUT", { ...profile, allowedSchemas: ["rowframe_catalog"] }), 200);
  const sum = "sum." + encode("reading");
  await body(await operator.request(`${config}/dataset-definitions/${source}`, "PUT", { definition: {
    label: "Diagnostics fixture", grain: "One row per reading", fields: [],
    measures: [{ measureId: sum, label: "Reading", unit: "units" }, { measureId: "row-count", label: "Rows", unit: "rows" }],
    inputs: [{ fieldId: field("input_key"), label: "Scope", required: true }],
  } }), 200);
  const definition = { datasetId: dataset, rows: [field("region"), field("label")], columns: [field("channel")],
    measures: [sum, "row-count"], filters: [{ fieldId: field("filter_key"), operator: "equals", value: { type: "text", value: filterMarker } }],
    inputs: [{ inputId: "input." + encode("input_key"), value: { type: "text", value: inputMarker } }] };
  const report = await body(await analyst.request(reports, "POST", { name: "Query diagnostics", definition: savedDefinition(definition) }), 201);
  savedId = report.id;

  const requestIDs = [];
  for (const [operation, path, input] of [["run", pivots, definition], ["refresh", `${reports}/${savedId}/refresh`, undefined]]) {
    const response = await analyst.request(path, "POST", input);
    const requestId = response.headers.get("X-Request-ID") ?? "";
    assert.match(requestId, serverID);
    requestIDs.push(requestId);
    const { queryId } = await body(response, 202);
    const result = await completed(analyst, queryId);
    assert.ok(result.rows.some(({ members }) => members.some(({ label }) => label === rowMarker)));
    assert.ok(result.cells.some(({ values }) => values[0]?.value === resultValue));
    const { accepted, outcome } = assertTerminal(pivotDiagnostics(), queryId, "completed");
    assert.equal(accepted.request_id, requestId);
    assert.equal(accepted.operation, operation);
    assert.deepEqual(outcome.counts, { groups: 11, row_paths: 5, column_paths: 3, logical_cells: 30 });
  }
  assert.equal(new Set(requestIDs).size, 2);

  const log = readFileSync(diagnosticLog, "utf8");
  const allowed = new Set(["event", "request_id", "query_id", "operation", "status", "reason", "counts", "planning_ms", "execution_ms"]);
  for (const event of pivotDiagnostics(log)) {
    assert.ok(Object.keys(event).every((key) => allowed.has(key)), "Diagnostics included a field outside the allowlist.");
    assert.match(event.request_id, serverID);
    assert.match(event.query_id, serverID);
  }
  const secretFiles = ["ROWFRAME_OIDC_SECRET_FILE", "ROWFRAME_MYSQL_QUERY_PASSWORD_FILE", "ROWFRAME_MYSQL_REPORT_PASSWORD_FILE"];
  const privateValues = secretFiles.map((key) => readFileSync(process.env[key], "utf8").trim());
  privateValues.push(operator.cookie.split("=")[1], analyst.cookie.split("=")[1], operator.csrfToken, analyst.csrfToken,
    requestMarker, inputMarker, filterMarker, rowMarker, resultValue);
  const lower = log.toLowerCase();
  for (const value of privateValues) {
    assert.ok(value && !log.includes(value) && !lower.includes(Buffer.from(value).toString("hex")),
      "The trace included a request, session, fixture secret, or result value.");
  }
  assert.ok(!log.includes("Decoded HTTP part:"), "Raw HTTP trace output was enabled.");
  console.log("Correlated Run and Refresh with their server IDs and exact query counts. Verified redaction with trace logging requested.");
} finally {
  if (savedId) sql(`DELETE FROM rowframe_reports.saved_reports WHERE id = '${savedId}'`);
  sql(`DROP TABLE IF EXISTS ${table}`);
  if (previousProfile) writeFileSync(profilePath, previousProfile, { mode: 0o600 });
  else rmSync(profilePath, { force: true });
  rmSync(definitions, { recursive: true, force: true });
}
