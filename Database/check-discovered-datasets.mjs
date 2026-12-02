//
//  check-discovered-datasets.mjs
//  RowFrame
//
//  Copyright (c) 2026 Jerry Hale.
//
//  This file is part of RowFrame and is licensed under the GNU Affero
//  General Public License, version 3 only. See LICENSE for the full text.
//
//  SPDX-License-Identifier: AGPL-3.0-only
//

// Exercise reports built from discovered tables as their metadata, labels, or access grants change.

import assert from "node:assert/strict";
import { savedDefinition } from "./report-fixture.mjs";
import { execFileSync } from "node:child_process";
import { existsSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { setTimeout as pause } from "node:timers/promises";
import { app, FixtureBrowser, signIn } from "../Identity/fixture-browser.mjs";

const directory = process.env.ROWFRAME_MYSQL_PROFILE_DIR;
const cnf = process.env.ROWFRAME_MYSQL_TEST_ADMIN_CNF;
const policy = process.env.ROWFRAME_RF12_TEST_POLICY_FILE;
assert.ok(directory && cnf && policy, "Use the disposable workspace fixture.");
const workspace = "fixture-test";
const connection = (id = workspace) => `/api/v1/workspaces/${id}/connection`;
const profiles = [workspace, "fixture"].map((id) => join(directory, id + ".json"));
assert.ok(profiles.every((file) => !existsSync(file)));
const datasets = "/api/v1/datasets";
const reports = "/api/v1/reports";
const pivots = "/api/v1/pivots";
const sourceId = (schema, name, kind = "source") => [kind, schema, name].map((part, index) =>
  index === 0 ? part : Buffer.from(part).toString("base64url")).join(".");
const source = sourceId("rowframe_catalog", "inspections");
const curated = sourceId("rowframe_catalog", "inspections", "curated");
const view = sourceId("rowframe_catalog_views", "inspection_summary");
const fieldId = (column) => "field." + Buffer.from(column).toString("base64url");
const field = fieldId("inspection_id");
const reference = fieldId("reference");
const amount = "sum." + Buffer.from("reading").toString("base64url");
const members = (id, field) => `${datasets}/${id}/fields/${field}/members`;
const publication = (id = workspace) => `/api/v1/workspaces/${id}/dataset-definitions/${source}`;
const savedIds = [];
let granted = true;
let extraColumn = false;
const added = "9007199254740996";

function sql(statement) {
  return execFileSync(process.env.MYSQL_BIN ?? "mysql", [
    `--defaults-file=${cnf}`, "--batch", "--skip-column-names", "--execute", statement,
  ], { encoding: "utf8", timeout: 5_000 }).trim();
}

async function client(account, scope = workspace) {
  const browser = new FixtureBrowser();
  await signIn(browser, account, scope);
  const { csrfToken } = await (await browser.request("/api/v1/session")).json();
  return {
    csrfToken,
    get: (path) => browser.request(path),
    write: (method, path, body, headers = { "X-CSRF-Token": csrfToken }) => browser.request(path, {
      method, headers: { Origin: app, "Content-Type": "application/json", ...headers },
      body: body === undefined ? undefined : JSON.stringify(body),
    }),
  };
}

async function json(response, status, code) {
  const value = await response.json();
  assert.equal(response.status, status, JSON.stringify(value));
  if (code) assert.equal(value.code, code, JSON.stringify(value));
  return value;
}

async function run(caller, pivot, path = pivots) {
  const { queryId } = await json(await caller.write("POST", path, pivot), 202);
  for (let attempt = 0; attempt < 45; attempt++) {
    const state = await json(await caller.get(`${pivots}/${queryId}`), 200);
    if (state.status === "completed") return { ...state.result, queryId, resultProof: state.resultProof };
    assert.ok(["queued", "running"].includes(state.status), JSON.stringify(state));
    await pause(75);
  }
  assert.fail("Pivot did not complete.");
}

const pivot = { datasetId: source, rows: [field], columns: [], measures: ["row-count", amount], filters: [], inputs: [] };
const body = (name, pivot) => ({
  name, definition: savedDefinition(pivot),
});
async function save(caller, name, pivot) {
  const report = await json(await caller.write("POST", reports, body(name, pivot)), 201);
  savedIds.push(report.id);
  return report;
}

function compareSQL(result) {
  const expected = sql("SELECT inspection_id, COUNT(*), SUM(reading) FROM rowframe_catalog.inspections GROUP BY inspection_id ORDER BY inspection_id")
    .split("\n").map((row) => row.split("\t"));
  const observed = result.cells.map(({ row, values }) => [result.rows[row].members[0].memberId, ...values.map((value) => value?.value ?? "NULL")]);
  assert.deepEqual(observed, expected);
  assert.deepEqual(result.totals.at(-1).values.map((value) => value.value),
    sql("SELECT COUNT(*), SUM(reading) FROM rowframe_catalog.inspections").split("\t"));
}

function compareViewSQL(result) {
  const expected = sql("SELECT site_id, COUNT(*), SUM(reading) FROM rowframe_catalog_views.inspection_summary " +
    "WHERE site_id = 7 GROUP BY site_id").split("\n");
  const observed = result.cells.map(({ row, values }) =>
    [result.rows[row].members[0].memberId, ...values.map((value) => value?.value ?? "NULL")].join("\t"));
  assert.deepEqual(observed, expected);
  assert.deepEqual(result.totals.at(-1).values.map(({ value }) => value),
    sql("SELECT COUNT(*), SUM(reading) FROM rowframe_catalog_views.inspection_summary WHERE site_id = 7").split("\t"));
}

try {
  const operator = await client("fixture-test-admin");
  const analyst = await client("fixture-analyst");
  const development = await client("fixture-admin", "fixture");
  const restricted = await client("fixture-restricted", "fixture");
  const developmentAnalyst = await client("fixture-analyst", "fixture");
  for (const [admin, id] of [[operator, workspace], [development, "fixture"]]) {
    const { profile } = await json(await admin.get(connection(id)), 200);
    await json(await admin.write("PUT", connection(id), {
      ...profile, database: "rowframe_catalog",
      allowedSchemas: ["rowframe_catalog"],
      allowedViews: [{ schema: "rowframe_catalog_views", view: "inspection_summary" }],
    }), 200);
  }

  const available = (await json(await analyst.get(datasets), 200)).datasets;
  assert.deepEqual(available.map(({ id, kind }) => [id, kind]), [
    [sourceId("rowframe_catalog", "column_scope"), "discovered"],
    [source, "discovered"],
    [view, "discovered"],
  ]);
  assert.deepEqual(available[1], {
    id: source, label: "rowframe_catalog.inspections", kind: "discovered", grain: "One row per source row",
    source: { schema: "rowframe_catalog", name: "inspections" }, sourceType: "table",
    description: "Recorded site inspections and readings.",
  });
  assert.deepEqual(available[2], {
    id: view, label: "rowframe_catalog_views.inspection_summary", kind: "discovered", grain: "One row per source row",
    source: { schema: "rowframe_catalog_views", name: "inspection_summary" }, sourceType: "view",
  });
  assert.deepEqual(await json(await restricted.get(datasets), 200), { datasets: [] });
  await json(await restricted.get(`${datasets}/${source}`), 404, "dataset_source_unavailable");
  writeFileSync(policy, JSON.stringify({ fixture: { "fixture-analyst": [] } }), { mode: 0o600 });
  assert.deepEqual(await json(await developmentAnalyst.get(datasets), 200), { datasets: [] });
  await json(await developmentAnalyst.write("POST", pivots, pivot), 404, "dataset_source_unavailable");
  writeFileSync(policy, "{}\n", { mode: 0o600 });

  const denied = sourceId("rowframe_catalog_outside", "outside_location");
  await json(await analyst.get(`${datasets}/${denied}`), 404, "dataset_source_unavailable");
  await json(await analyst.write("POST", pivots, { ...pivot, datasetId: denied }), 404, "dataset_source_unavailable");
  const metadata = await json(await analyst.get(`${datasets}/${source}`), 200);
  assert.equal(metadata.grain, "One row per source row");
  assert.ok(metadata.fields.find(({ id, valueType, allowedPlacements }) => id === field &&
    valueType === "integer" && allowedPlacements.includes("rows")));
  assert.equal(metadata.measures.find(({ id }) => id === amount).suggested, true);
  assert.equal(metadata.measures.find(({ id }) => id === "sum." + Buffer.from("inspection_id").toString("base64url")).suggested, false);

  const initial = await run(analyst, pivot);
  compareSQL(initial);
  const numericPage = await json(await analyst.get(members(source, field) + "?limit=1"), 200);
  assert.equal(numericPage.members[0].id, "9007199254740993");
  const second = await json(await analyst.get(members(source, field) + "?limit=1&cursor=" + encodeURIComponent(numericPage.nextCursor)), 200);
  assert.equal(second.members[0].id, "9007199254740994");
  assert.deepEqual((await json(await analyst.get(members(source, reference) + "?q=West"), 200)).members,
    [{ id: "text.V2VzdA", label: "West" }]);
  const before = await run(analyst, { ...pivot, rows: [reference], measures: ["row-count"] });
  assert.deepEqual(before.rows.map(({ members }) => members[0].memberId), [null, "text.V2VzdA"]);
  const countOnly = { ...pivot, rows: [], measures: ["row-count"] };
  const fromView = await run(analyst, { ...countOnly, datasetId: view });
  assert.equal(fromView.cells[0].values[0].value, "3");
  const site = fieldId("site_id");
  const choices = await json(await developmentAnalyst.write("POST", members(view, site), { inputs: [], q: "7" }), 200);
  assert.deepEqual(choices.members, [{ id: "7", label: "7", value: { type: "integer", value: "7" } }]);
  const viewPivot = { ...pivot, datasetId: view, rows: [site], filters: [{ fieldId: site, operator: "oneOf",
    values: choices.members.map(({ value }) => value) }] };
  compareViewSQL(await run(developmentAnalyst, viewPivot));
  const viewReport = await save(developmentAnalyst, "RF25 discovered view", viewPivot);
  const limited = sourceId("rowframe_catalog", "column_scope");
  const limitedMetadata = await json(await analyst.get(`${datasets}/${limited}`), 200);
  assert.deepEqual(limitedMetadata.fields.map(({ label }) => label), ["visible_id"]);
  assert.equal((await run(analyst, { ...countOnly, datasetId: limited })).cells[0].values[0].value, "1");

  const saved = await save(analyst, "RF18 discovered", pivot);
  assert.deepEqual(await json(await analyst.get(`${reports}/${saved.id}`), 200), saved);
  await json(await developmentAnalyst.get(`${reports}/${saved.id}`), 404, "report_not_found");
  await json(await analyst.get(`${reports}/${viewReport.id}`), 404, "report_not_found");
  sql(`INSERT INTO rowframe_catalog.inspections (inspection_id, location_id, site_id, reading, reference)
    VALUES (${added}, 11, 7, 4.375, 'west')`);
  const refreshed = await run(analyst, undefined, `${reports}/${saved.id}/refresh`);
  compareSQL(refreshed);
  assert.deepEqual(refreshed.totals.at(-1).values.map(({ value }) => value), ["4", "10.000"]);
  const returning = await client("fixture-analyst", "fixture");
  assert.deepEqual(await json(await returning.get(`${reports}/${viewReport.id}`), 200), viewReport);
  const refreshedView = await run(returning, undefined, `${reports}/${viewReport.id}/refresh`);
  compareViewSQL(refreshedView);
  assert.deepEqual(refreshedView.totals.at(-1).values.map(({ value }) => value), ["3", "6.500"]);
  const textPage = await json(await analyst.get(members(source, reference) + "?limit=1"), 200);
  assert.deepEqual(textPage.members.map(({ label }) => label), ["West"]);
  const textNext = await json(await analyst.get(members(source, reference) + "?limit=1&cursor=" + encodeURIComponent(textPage.nextCursor)), 200);
  assert.deepEqual(textNext.members.map(({ label }) => label), ["west"]);

  const draft = {
    label: "Inspection readings", grain: "One row per inspection",
    fields: [{ fieldId: field, label: "Inspection identifier" }],
    measures: [{ measureId: amount, label: "Reading total", unit: "readings" }],
    inputs: [{ fieldId: fieldId("site_id"), label: "Site", required: true }],
  };
  const proposal = { definition: draft };
  await json(await analyst.get(publication()), 403, "dataset_publication_forbidden");
  await json(await analyst.write("PUT", publication(), proposal), 403, "dataset_publication_forbidden");
  await json(await development.write("PUT", publication(), proposal), 403, "dataset_publication_forbidden");
  await json(await operator.write("PUT", publication(), proposal, {}), 403, "csrf_invalid");
  assert.deepEqual(await json(await operator.get(publication()), 200), {});
  const record = await json(await operator.write("PUT", publication(), proposal), 200);
  const freshOperator = await client("fixture-test-admin");
  assert.deepEqual(await json(await freshOperator.get(publication()), 200), { published: record });
  assert.deepEqual(await json(await development.get(publication("fixture")), 200), {});
  assert.deepEqual((await json(await analyst.get(datasets), 200)).datasets.find(({ id }) => id === curated), {
    ...available[1], id: curated, label: draft.label, grain: draft.grain, kind: "curated",
  });
  assert.ok((await json(await analyst.get(datasets), 200)).datasets.some(({ id }) => id === source));
  const shared = await json(await analyst.get(`${datasets}/${curated}`), 200);
  assert.equal(shared.fields.find(({ id }) => id === field).label, "Inspection identifier");
  assert.equal(shared.measures[0].id, amount);
  assert.equal(shared.measures[0].unit, "readings");
  assert.equal(shared.inputs[0].valueType, "integer");
  const sharedPivot = { ...pivot, datasetId: curated, measures: [amount] };
  await json(await analyst.write("POST", pivots, sharedPivot), 422, "invalid_pivot");
  sharedPivot.inputs = [{ inputId: shared.inputs[0].id, value: { type: "integer", value: "7" } }];
  const sharedRun = await run(analyst, sharedPivot);
  assert.equal(sharedRun.totals.at(-1).values[0].value, "6.500");
  const sharedReport = await save(analyst, "RF18 shared", sharedPivot);
  await json(await operator.write("PUT", publication(), {
    expectedRevision: record.revision,
    definition: { ...draft, fields: [{ fieldId: "removed-field", label: "Invalid" }] },
  }), 422, "invalid_dataset_definition");
  assert.deepEqual(await json(await operator.get(publication()), 200), { published: record });
  const renamed = await json(await operator.write("PUT", publication(), {
    expectedRevision: record.revision, definition: { ...draft, label: "Renamed inspection readings",
      fields: [{ fieldId: field, label: "Inspection number" }] },
  }), 200);
  assert.notEqual(renamed.revision, record.revision);
  await json(await operator.write("PUT", publication(), { ...proposal, expectedRevision: record.revision }), 409, "dataset_revision_changed");
  assert.deepEqual(await json(await analyst.get(`${reports}/${sharedReport.id}`), 200), sharedReport);
  const currentLabels = await json(await analyst.get(`${datasets}/${curated}`), 200);
  assert.equal(currentLabels.fields.find(({ id }) => id === field).label, "Inspection number");
  assert.equal((await run(analyst, undefined, `${reports}/${sharedReport.id}/refresh`)).totals.at(-1).values[0].value, "6.500");
  await json(await operator.write("PUT", publication(), {
    expectedRevision: renamed.revision, definition: { ...renamed.definition, inputs: [] },
  }), 200);
  const sharedPath = `${reports}/${sharedReport.id}`;
  const oldInputResponse = await analyst.get(sharedPath);
  const oldInputTag = oldInputResponse.headers.get("etag");
  assert.deepEqual((await json(oldInputResponse, 200)).repairIssues.map(({ path }) => path), ["/inputs"]);
  const repairedInput = await json(await analyst.write("PUT", sharedPath, body(sharedReport.name, { ...sharedPivot, inputs: [] }),
    { "X-CSRF-Token": analyst.csrfToken, "If-Match": oldInputTag }), 200);
  assert.equal(repairedInput.id, sharedReport.id);
  assert.deepEqual(repairedInput.definition.pivot.inputs, []);
  assert.equal((await run(analyst, undefined, sharedPath + "/refresh")).totals.at(-1).values[0].value,
    sql("SELECT SUM(reading) FROM rowframe_catalog.inspections"));

  const verifyRefresh = () => analyst.write("POST", `${pivots}/${refreshed.queryId}/verify-result`, {
    proof: refreshed.resultProof, definition: saved.definition.pivot,
  });
  assert.equal((await verifyRefresh()).status, 204);
  sql("ALTER TABLE rowframe_catalog.inspections ADD COLUMN rf18_group INT");
  extraColumn = true;
  await json(await analyst.get(`${pivots}/${refreshed.queryId}`), 404, "query_not_found");
  await json(await verifyRefresh(), 404, "result_proof_unavailable");
  console.log("Verified a saved-refresh result proof is denied after its source metadata changes.");
  await json(await analyst.get(members(source, field) + "?limit=1&cursor=" + encodeURIComponent(numericPage.nextCursor)),
    400, "invalid_member_search");
  assert.deepEqual(await json(await analyst.get(`${reports}/${saved.id}`), 200), saved);
  const refreshedAfterSchema = await run(analyst, undefined, `${reports}/${saved.id}/refresh`);
  compareSQL(refreshedAfterSchema);
  const stale = await save(analyst, "RF18 removable field", { ...pivot, rows: [fieldId("rf18_group")] });
  const stalePath = `${reports}/${stale.id}`;
  sql("ALTER TABLE rowframe_catalog.inspections DROP COLUMN rf18_group");
  extraColumn = false;
  assert.ok((await json(await analyst.get(reports), 200)).reports.some(({ id }) => id === stale.id));
  const opening = await analyst.get(stalePath);
  const tag = opening.headers.get("etag");
  const repair = await json(opening, 200);
  assert.equal(tag, `"${stale.updatedAt}"`);
  assert.deepEqual(repair.definition, stale.definition);
  assert.deepEqual(repair.repairIssues.map(({ path }) => path), ["/rows/0"]);
  assert.match(repair.repairIssues[0].message, /selected field is unavailable/);
  const staleError = await json(await analyst.write("POST", stalePath + "/refresh"), 422, "invalid_pivot");
  assert.match(staleError.message, /selected field is unavailable/);
  const headers = { "X-CSRF-Token": analyst.csrfToken, "If-Match": tag };
  await json(await analyst.write("PUT", stalePath, body(stale.name, stale.definition.pivot), headers), 422, "invalid_pivot");
  await json(await analyst.write("PUT", stalePath, body(stale.name, { ...pivot, datasetId: view }), headers), 422, "invalid_report");
  await json(await developmentAnalyst.write("PUT", stalePath, body(stale.name, pivot),
    { ...headers, "X-CSRF-Token": developmentAnalyst.csrfToken }), 404, "report_not_found");
  const repaired = await json(await analyst.write("PUT", stalePath, body(stale.name, pivot), headers), 200);
  assert.equal(repaired.id, stale.id);
  assert.ok(repaired.updatedAt > stale.updatedAt);
  assert.deepEqual(repaired.definition.pivot, pivot);
  assert.equal(repaired.repairIssues, undefined);
  await json(await analyst.write("PUT", stalePath, body(stale.name, pivot), headers), 412, "report_changed");
  compareSQL(await run(analyst, undefined, stalePath + "/refresh"));

  sql("REVOKE SELECT ON rowframe_catalog.inspections FROM 'rowframe_query'@'127.0.0.1'");
  granted = false;
  assert.ok(!(await json(await analyst.get(datasets), 200)).datasets.some(({ id }) => id === source || id === curated));
  await json(await analyst.get(members(source, field)), 404, "dataset_source_unavailable");
  await json(await analyst.get(`${datasets}/${source}`), 404, "dataset_source_unavailable");
  const revoked = await json(await analyst.get(stalePath), 404, "dataset_source_unavailable");
  assert.equal(revoked.definition, undefined);
  assert.equal(revoked.repairIssues, undefined);
  await json(await analyst.write("PUT", stalePath, body(stale.name, { ...pivot, datasetId: view }),
    { ...headers, "If-Match": `"${repaired.updatedAt}"` }), 404, "dataset_source_unavailable");
  await json(await analyst.get(`${pivots}/${refreshed.queryId}`), 404, "query_not_found");
  await json(await analyst.write("POST", `${reports}/${saved.id}/refresh`), 404, "dataset_source_unavailable");

  console.log("Verified analyst-first reports, label edits, same-ID repair and SQL refresh, and report access after source revocation.");
} finally {
  writeFileSync(policy, "{}\n", { mode: 0o600 });
  if (!granted) sql("GRANT SELECT ON rowframe_catalog.inspections TO 'rowframe_query'@'127.0.0.1'");
  if (extraColumn) sql("ALTER TABLE rowframe_catalog.inspections DROP COLUMN rf18_group");
  sql(`DELETE FROM rowframe_catalog.inspections WHERE inspection_id = ${added}`);
  if (savedIds.length) sql(`DELETE FROM rowframe_reports.saved_reports WHERE id IN (${savedIds.map((id) => `'${id}'`).join(", ")})`);
  for (const file of profiles) rmSync(file, { force: true });
  rmSync(join(directory, "datasets"), { force: true, recursive: true });
}
