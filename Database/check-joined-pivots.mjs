//
//  check-joined-pivots.mjs
//  RowFrame
//
//  Copyright (c) 2026 Jerry Hale.
//
//  This file is part of RowFrame and is licensed under the GNU Affero
//  General Public License, version 3 only. See LICENSE for the full text.
//
//  SPDX-License-Identifier: AGPL-3.0-only
//

// Compare joined pivots and refreshed reports with SQL, including unmatched rows and changes to access.

import assert from "node:assert/strict";
import { savedDefinition } from "./report-fixture.mjs";
import { execFileSync } from "node:child_process";
import { existsSync, rmSync } from "node:fs";
import { join } from "node:path";
import { setTimeout as pause } from "node:timers/promises";
import { app, FixtureBrowser, signIn } from "../Identity/fixture-browser.mjs";
import { compareHierarchy } from "./check-pivot-hierarchy.mjs";

const workspace = "fixture-test";
const directory = process.env.ROWFRAME_MYSQL_PROFILE_DIR;
const cnf = process.env.ROWFRAME_MYSQL_TEST_ADMIN_CNF;
assert.ok(directory && cnf, "Use the disposable workspace fixture.");
const files = [join(directory, workspace + ".json"), join(directory, "datasets"), join(directory, "joins")];
assert.ok(files.every((file) => !existsSync(file)));
const datasets = "/api/v1/datasets", pivots = "/api/v1/pivots", reports = "/api/v1/reports";
const encode = (value) => Buffer.from(value).toString("base64url");
const field = (column) => "field." + encode(column);
const sourceSuffix = "." + encode("rowframe_join_base") + "." + encode("order_lines");
const source = "source" + sourceSuffix, curated = "curated" + sourceSuffix;
const parent = "source." + encode("rowframe_join_target") + "." + encode("orders");
const connection = "/api/v1/workspaces/" + workspace + "/connection";
const publication = "/api/v1/workspaces/" + workspace + "/dataset-definitions/" + source;
const review = publication + "/join-paths";
const grain = "One row per order line";
const sum = "sum." + encode("line_amount");
const parentSum = "sum." + encode("parent_amount");
const savedIds = [];
const batch = { inputId: "input." + encode("batch"), value: { type: "text", value: "A" } };
const mapping = (name) => ({ target: { schema: "rowframe_join_target", name },
  pairs: ["site_id", "order_id"].map((column) => ({ baseColumn: column, targetColumn: column })) });
const joinedField = (approval, column) => "join." + approval.candidate.id + "." + encode(column);
const members = (id) => datasets + "/" + curated + "/fields/" + id + "/members";

function sql(statement) {
  return execFileSync(process.env.MYSQL_BIN ?? "mysql", ["--defaults-file=" + cnf, "--batch", "--skip-column-names",
    "--execute", statement], { encoding: "utf8", timeout: 5000 }).trimEnd();
}

async function client(account, scope = workspace) {
  const browser = new FixtureBrowser();
  await signIn(browser, account, scope);
  const { csrfToken } = await (await browser.request("/api/v1/session")).json();
  return { get: (path) => browser.request(path), write: (method, path, body) => browser.request(path, {
    method, headers: { Origin: app, "X-CSRF-Token": csrfToken, "Content-Type": "application/json" },
    body: body === undefined ? undefined : JSON.stringify(body),
  }) };
}

async function json(response, status, code) {
  const body = await response.json();
  assert.equal(response.status, status, JSON.stringify(body));
  if (code) assert.equal(body.code, code, JSON.stringify(body));
  return body;
}

async function run(analyst, definition, path = pivots, failure) {
  const { queryId } = await json(await analyst.write("POST", path, definition), 202);
  for (let attempt = 0; attempt < 60; attempt++) {
    const state = await json(await analyst.get(pivots + "/" + queryId), 200);
    if (failure && state.status === "failed") {
      assert.equal(state.error?.code, failure);
      assert.equal(state.result, undefined);
      return state;
    }
    if (state.status === "completed") return { id: queryId, result: state.result };
    assert.notEqual(state.status, "failed", JSON.stringify(state));
    await pause(75);
  }
  assert.fail("Pivot did not finish.");
}

function assertMySQL(result, kind, predicate = "") {
  const scope = "WITH data AS (SELECT CASE WHEN o.site_id IS NULL THEN 'Unmatched' " +
    "WHEN o.customer_label IS NULL THEN 'NULL' ELSE o.customer_label END AS r, l.channel AS c, l.line_amount AS amount " +
    "FROM rowframe_join_base.order_lines l " + kind + " JOIN rowframe_join_target.orders o " +
    "ON l.site_id=o.site_id AND l.order_id=o.order_id WHERE l.batch='A' " + predicate + ") ";
  const expected = [["r", "c"], ["r", null], [null, "c"], [null, null]].flatMap(([row, col]) => {
    const keys = [row, col].filter(Boolean).join(", ");
    const output = sql(scope + "SELECT " + [row ?? "'(total)'", col ?? "'(total)'", "SUM(amount)", "COUNT(*)"].join(", ") +
      " FROM data" + (keys ? " GROUP BY " + keys : ""));
    return output ? output.split("\n") : [];
  });
  const observed = [...result.cells, ...result.totals].map(({ row, column, values }) => [
    row === undefined ? "(total)" : result.rows[row].members[0].label,
    column === undefined ? "(total)" : result.columns[column].members[0].label,
    ...values.map((value) => value?.value ?? "NULL"),
  ].join("\t"));
  assert.deepEqual(observed.sort(), expected.sort());
}

async function checkNested(analyst, definition, customer) {
  const pivot = { ...definition, rows: [customer, field("site_id")], columns: [field("channel"), field("order_id")],
    filters: [
      { fieldId: field("line_id"), operator: "greaterThanOrEqual", value: { type: "integer", value: "2" } },
      { fieldId: field("order`group"), operator: "equals", value: { type: "text", value: "Owner's group" } },
    ] };
  const reference = {
    rows: ["CASE WHEN o.site_id IS NULL THEN 'unmatched' ELSE CONCAT('value.', o.customer_label) END", "l.site_id"],
    columns: ["BINARY l.channel", "l.order_id"], measures: ["SUM(l.line_amount)", "COUNT(*)"],
    source: "rowframe_join_base.order_lines l LEFT JOIN rowframe_join_target.orders o " +
      "ON l.site_id=o.site_id AND l.order_id=o.order_id WHERE l.batch='A' AND l.line_id >= 2 " +
      "AND BINARY l.`order``group` = BINARY 'Owner''s group'",
    sql: (statement) => sql(statement).split("\n").filter(Boolean),
  };
  sql("UPDATE rowframe_join_target.orders SET customer_label = 'NULL' WHERE site_id=2 AND order_id=42; " +
    "UPDATE rowframe_join_target.orders SET customer_label = 'Unmatched' WHERE site_id=2 AND order_id=45");
  try {
    const initial = await run(analyst, pivot);
    compareHierarchy(initial.result, reference);
    const paths = initial.result.hierarchy.rowPaths;
    const prefixes = (label) => paths.filter(({ level, members }) => level === 1 && members[0].label === label);
    const nullPaths = prefixes("NULL");
    const unmatchedPaths = prefixes("Unmatched");
    assert.deepEqual(nullPaths.map(({ members }) => members[0].memberId), [null, "value.NULL"]);
    assert.deepEqual(unmatchedPaths.map(({ members }) => members[0].memberId), ["unmatched", "value.Unmatched"]);
    const root = paths.find(({ level }) => level === 0);
    assert.equal(new Set([root, ...nullPaths, ...unmatchedPaths].map(({ key }) => key)).size, 5);
    assert.ok(paths.some(({ level, members }) => level === 2 && members[0].memberId === "unmatched" && members[1].memberId === null));

    const saved = await json(await analyst.write("POST", reports, { name: "Nested joined order lines", definition: savedDefinition(pivot) }), 201);
    savedIds.push(saved.id);
    const refresh = `${reports}/${saved.id}/refresh`;
    sql("UPDATE rowframe_join_base.order_lines SET line_amount = 11.05 WHERE line_id = 3");
    const updated = await run(analyst, undefined, refresh);
    compareHierarchy(updated.result, reference);
    assert.deepEqual(updated.result.hierarchy.rowPaths, paths);
    assert.deepEqual(updated.result.hierarchy.columnPaths, initial.result.hierarchy.columnPaths);
    assert.notDeepEqual(updated.result.cells, initial.result.cells);
    return { refresh, queryIds: [initial.id, updated.id] };
  } finally {
    sql("UPDATE rowframe_join_base.order_lines SET line_amount = 10.05 WHERE line_id = 3; " +
      "UPDATE rowframe_join_target.orders SET customer_label = 'Business' WHERE site_id=2 AND order_id=42; " +
      "UPDATE rowframe_join_target.orders SET customer_label = 'Retail' WHERE site_id=2 AND order_id=45");
  }
}

try {
  const admin = await client("fixture-test-admin");
  const analyst = await client("fixture-analyst");
  const restricted = await client("fixture-restricted", "fixture");
  const { profile } = await json(await admin.get(connection), 200);
  await json(await admin.write("PUT", connection, { ...profile, allowedSchemas: ["rowframe_join_base", "rowframe_join_target"] }), 200);
  const verify = async (name) => json(await admin.write("POST", review + "/verify", mapping(name)), 200);
  async function approve(candidate, joinType = "left", expectedRevision) {
    return json(await admin.write("PUT", review, { path: candidate.path, direction: candidate.direction,
      relationship: candidate.relationship, baseGrain: grain, evidenceRevision: candidate.evidenceRevision,
      joinType, expectedRevision }), 200);
  }
  const approved = await approve(await verify("orders"));
  const customer = joinedField(approved, "customer_label");
  const parentAmount = joinedField(approved, "parent_amount");
  const hidden = joinedField(approved, "internal_label");
  const draft = {
    label: "Order lines with customers", grain, fields: [],
    measures: [{ measureId: sum, label: "Line amount", unit: "currency" }, { measureId: "row-count", label: "Lines", unit: "rows" }],
    inputs: [{ fieldId: field("batch"), label: "Batch", required: true }],
    joinPaths: [{ pathId: approved.candidate.id, joinType: "left", fields: [
      { column: "customer_label", label: "Customer" }, { column: "parent_amount", label: "Parent amount" },
    ] }],
  };
  const raw = await json(await analyst.get(datasets + "/" + source), 200);
  assert.ok(!raw.fields.some(({ id }) => id === customer));
  const parentDataset = await json(await analyst.get(datasets + "/" + parent), 200);
  assert.ok(parentDataset.measures.some(({ id }) => id === parentSum));
  await json(await admin.write("PUT", publication, { definition: { ...draft,
    joinPaths: [{ ...draft.joinPaths[0], pathId: "0".repeat(64) }] } }), 422, "join_approval_required");
  await json(await admin.write("PUT", publication, { definition: { ...draft, grain: "One row per customer" } }), 422, "join_approval_required");
  await json(await admin.write("PUT", publication, { definition: { ...draft,
    measures: [{ measureId: parentSum, label: "Parent amount", unit: "USD" }] } }), 422, "invalid_dataset_definition");
  const published = await json(await admin.write("PUT", publication, { definition: draft }), 200);
  const metadata = await json(await analyst.get(datasets + "/" + curated), 200);
  assert.deepEqual(metadata.fields.find(({ id }) => id === customer).joined, {
    pathId: approved.candidate.id, source: mapping("orders").target, column: "customer_label",
  });
  assert.ok(metadata.fields.some(({ id }) => id === parentAmount));
  assert.ok(!metadata.fields.some(({ id }) => id === hidden));
  assert.deepEqual(metadata.measures.map(({ sourceGrain, allowedJoinPathIds }) => [sourceGrain, allowedJoinPathIds]),
    [[grain, [approved.candidate.id]], [grain, [approved.candidate.id]]]);
  assert.ok(!metadata.measures.some(({ id }) => id === parentSum));
  await json(await restricted.get(datasets + "/" + curated), 404, "dataset_source_unavailable");
  const definition = { datasetId: curated, rows: [customer], columns: [field("channel")], measures: [sum, "row-count"],
    inputs: [batch], filters: [] };
  for (const invalid of [{ ...definition, rows: [hidden] }, { ...definition, measures: [parentSum] }]) {
    await json(await analyst.write("POST", pivots, invalid), 422, "invalid_pivot");
  }
  await json(await analyst.write("POST", members(hidden), { inputs: [batch] }), 404, "field_not_found");
  const scored = await run(analyst, definition);
  assertMySQL(scored.result, "LEFT");
  assert.deepEqual(scored.result.rows.find(({ members }) => members[0].label === "NULL").members[0].memberId, null);
  const unmatchedRow = scored.result.rows.findIndex(({ members }) => members[0].memberId === "unmatched");
  assert.ok(unmatchedRow >= 0);
  assert.equal(scored.result.totals.find(({ row, columnLevel }) => row === unmatchedRow && columnLevel === 0).values[1].value, "2");
  const nested = await checkNested(analyst, definition, customer);
  const sample = await json(await analyst.write("POST", datasets + "/" + curated + "/field-profile", { fieldIds: [customer], inputs: [batch] }), 200);
  assert.equal(sample.sampleSize, 7);
  assert.equal(sample.fields[0].sampledDistinctCount, 4);
  let cursor;
  const choices = [];
  do {
    const page = await json(await analyst.write("POST", members(customer), { inputs: [batch], limit: 2, cursor }), 200);
    choices.push(...page.members);
    cursor = page.nextCursor;
  } while (cursor);
  assert.deepEqual(choices.map(({ id }) => id), ["null", "unmatched", "value.Business", "value.Retail"]);
  const filter = choices.find(({ id }) => id === "unmatched").value;
  const filtered = await run(analyst, { ...definition, filters: [{ fieldId: customer, operator: "equals", value: filter }] });
  assertMySQL(filtered.result, "LEFT", "AND o.site_id IS NULL");
  const nullPivot = { ...definition, filters: [{ fieldId: customer, operator: "isNull" }] };
  const nullOnly = await run(analyst, nullPivot);
  assertMySQL(nullOnly.result, "LEFT", "AND o.site_id IS NOT NULL AND o.customer_label IS NULL");
  assert.equal(nullOnly.result.rows[0].members[0].memberId, null);
  assert.equal(nullOnly.result.totals.at(-1).values[1].value, "1");
  const savedNulls = await json(await analyst.write("POST", reports, { name: "Matched NULL customers", definition: savedDefinition(nullPivot, { memberLabels: "label" }) }), 201);
  savedIds.push(savedNulls.id);
  assert.deepEqual((await json(await analyst.get(`${reports}/${savedNulls.id}`), 200)).definition.pivot, nullPivot);
  assert.deepEqual((await run(analyst, undefined, `${reports}/${savedNulls.id}/refresh`)).result, nullOnly.result);
  assert.ok(metadata.fields.find(({ id }) => id === customer).filterOperators.includes("isBlank"));
  assert.ok(!metadata.fields.find(({ id }) => id === parentAmount).filterOperators.includes("isBlank"));

  sql("UPDATE rowframe_join_target.orders SET customer_label = '' WHERE site_id=2 AND order_id=45; " +
    "UPDATE rowframe_join_target.orders SET customer_label = ' ' WHERE site_id=2 AND order_id=42; " +
    "UPDATE rowframe_join_base.order_lines SET channel = '' WHERE line_id=7; " +
    "UPDATE rowframe_join_base.order_lines SET channel = ' ' WHERE line_id=3");
  try {
    for (const [fieldId, predicate] of [[customer, "o.site_id IS NOT NULL AND OCTET_LENGTH(o.customer_label)=0"],
      [field("channel"), "OCTET_LENGTH(l.channel)=0"]]) {
      const blankOnly = await run(analyst, { ...definition, filters: [{ fieldId, operator: "isBlank" }] });
      assertMySQL(blankOnly.result, "LEFT", "AND " + predicate);
      assert.equal(blankOnly.result.rows[0].members[0].memberId, "value.");
      assert.equal(blankOnly.result.columns[0].members[0].memberId, "text.");
      assert.equal(blankOnly.result.totals.at(-1).values[1].value, "1");
    }
  } finally {
    sql("UPDATE rowframe_join_target.orders SET customer_label = 'Retail' WHERE site_id=2 AND order_id=45; " +
      "UPDATE rowframe_join_target.orders SET customer_label = 'Business' WHERE site_id=2 AND order_id=42; " +
      "UPDATE rowframe_join_base.order_lines SET channel = 'Store' WHERE line_id=7; " +
      "UPDATE rowframe_join_base.order_lines SET channel = 'Web' WHERE line_id=3");
  }
  const baseAlias = await run(analyst, { ...definition, rows: [field("rf_join_column_0")], columns: [] });
  assert.equal(baseAlias.result.rows[0].members[0].label, "base field");
  const saved = await json(await analyst.write("POST", reports, { name: "Joined order lines", definition: savedDefinition(definition, { memberLabels: "label" }) }), 201);
  savedIds.push(saved.id);
  const refresh = reports + "/" + saved.id + "/refresh";
  assert.deepEqual((await run(analyst, undefined, refresh)).result, scored.result);

  sql("REVOKE SELECT ON rowframe_join_target.orders FROM 'rowframe_query'@'127.0.0.1'; " +
    "GRANT SELECT (site_id, order_id, parent_amount, currency_code) ON rowframe_join_target.orders TO 'rowframe_query'@'127.0.0.1'");
  try {
    const restrictedFields = await json(await analyst.get(datasets + "/" + curated), 200);
    assert.ok(!restrictedFields.fields.some(({ id }) => id === customer));
    await json(await analyst.write("POST", refresh), 422, "invalid_pivot");
    const baseOnly = await run(analyst, { ...definition, rows: [], columns: [] });
    assert.equal(baseOnly.result.cells[0].values[1].value, "7");
  } finally {
    sql("REVOKE SELECT (site_id, order_id, parent_amount, currency_code) ON rowframe_join_target.orders FROM 'rowframe_query'@'127.0.0.1'; " +
      "GRANT SELECT ON rowframe_join_target.orders TO 'rowframe_query'@'127.0.0.1'");
  }

  sql("ALTER TABLE rowframe_join_target.orders DROP PRIMARY KEY, ADD UNIQUE KEY reviewed_key (site_id, order_id)");
  await json(await analyst.write("POST", pivots, definition), 422, "join_approval_required");
  await json(await analyst.write("POST", refresh), 422, "join_approval_required");
  await json(await analyst.write("POST", nested.refresh), 422, "join_approval_required");
  for (const id of nested.queryIds) await json(await analyst.get(`${pivots}/${id}`), 404, "query_not_found");
  await json(await analyst.get(pivots + "/" + scored.id), 404, "query_not_found");
  const needsReview = await json(await admin.get(review), 200);
  assert.equal(needsReview.approvals[0].status, "needsReview");
  const reapproved = await approve(await verify("orders"), "left", needsReview.approvals[0].revision);
  assertMySQL((await run(analyst, undefined, refresh)).result, "LEFT");
  await approve(await verify("orders"), "inner", reapproved.revision);
  await json(await analyst.write("POST", refresh), 422, "join_approval_required");
  const innerDraft = { ...draft, joinPaths: [{ ...draft.joinPaths[0], joinType: "inner" }] };
  const inner = await json(await admin.write("PUT", publication, { definition: innerDraft, expectedRevision: published.revision }), 200);
  assertMySQL((await run(analyst, undefined, refresh)).result, "INNER");

  const view = await approve(await verify("order_directory"));
  const viewCustomer = joinedField(view, "customer_label");
  const viewPublished = await json(await admin.write("PUT", publication, { expectedRevision: inner.revision,
    definition: { ...draft, joinPaths: [{ pathId: view.candidate.id, joinType: "left", fields: [{ column: "customer_label", label: "Customer" }] }] },
  }), 200);
  const viewDefinition = { ...definition, rows: [viewCustomer] };
  assertMySQL((await run(analyst, viewDefinition)).result, "LEFT");
  sql("CREATE OR REPLACE SQL SECURITY DEFINER VIEW rowframe_join_target.order_directory AS " +
    "SELECT site_id, order_id, customer_label FROM rowframe_join_target.orders UNION ALL " +
    "SELECT site_id, order_id, customer_label FROM rowframe_join_target.orders WHERE site_id=1 AND order_id=42");
  try {
    await json(await analyst.write("POST", pivots, viewDefinition), 422, "join_approval_required");
  } finally {
    sql("CREATE OR REPLACE SQL SECURITY DEFINER VIEW rowframe_join_target.order_directory AS " +
      "SELECT site_id, order_id, customer_label FROM rowframe_join_target.orders");
  }
  // Metadata connections inherit zero, but data reads explicitly set four decimal places.
  // Prove that the actual read detects new duplicates even when review and revalidation pass.
  sql("SET GLOBAL div_precision_increment=0");
  try {
    const session = await approve(await verify("session_directory"));
    const sessionCustomer = joinedField(session, "customer_label");
    await json(await admin.write("PUT", publication, { expectedRevision: viewPublished.revision, definition: {
      ...draft, joinPaths: [{ pathId: session.candidate.id, joinType: "left", fields: [{ column: "customer_label", label: "Customer" }] }],
    } }), 200);
    assert.equal((await run(analyst, { ...definition, rows: [sessionCustomer] }, pivots, "join_fanout")).status, "failed");
    await json(await analyst.write("POST", members(sessionCustomer), { inputs: [batch] }), 422, "join_fanout");
    const unsafeSample = await json(await analyst.write("POST", datasets + "/" + curated + "/field-profile",
      { fieldIds: [sessionCustomer], inputs: [batch] }), 200);
    assert.equal(unsafeSample.status, "unavailable");
  } finally {
    sql("SET GLOBAL div_precision_increment=4");
  }
  console.log("Matched joined Run and refresh at all grouping levels to MySQL. Verified quoted bindings, NULL and unmatched identities, base measures, grants, and approval rechecks.");
} finally {
  if (savedIds.length) sql("DELETE FROM rowframe_reports.saved_reports WHERE id IN (" + savedIds.map((id) => "'" + id + "'").join(", ") + ")");
  for (const file of files) rmSync(file, { recursive: true, force: true });
}
