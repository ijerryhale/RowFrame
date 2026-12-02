//
//  check-row-permissions.mjs
//  RowFrame
//
//  Copyright (c) 2026 Jerry Hale.
//
//  This file is part of RowFrame and is licensed under the GNU Affero
//  General Public License, version 3 only. See LICENSE for the full text.
//
//  SPDX-License-Identifier: AGPL-3.0-only
//

// Compare visible members and totals with SQL filtered to the rows each role can access.

import assert from "node:assert/strict";
import { savedDefinition } from "./report-fixture.mjs";
import { execFileSync } from "node:child_process";
import { randomUUID } from "node:crypto";
import { existsSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { setTimeout as pause } from "node:timers/promises";
import { app, FixtureBrowser, signIn } from "../Identity/fixture-browser.mjs";
import { compareHierarchy } from "./check-pivot-hierarchy.mjs";
import { restrictedOrders, restrictedOrdersReference } from "./query-calculation-fixture.mjs";

const admin = process.env.ROWFRAME_MYSQL_TEST_ADMIN_CNF;
assert.ok(admin, "Set ROWFRAME_MYSQL_TEST_ADMIN_CNF to a private fixture administrator option file.");
const policyFile = process.env.ROWFRAME_RF12_TEST_POLICY_FILE;
const originalPolicy = policyFile && readFileSync(policyFile, "utf8");
if (policyFile) assert.deepEqual(JSON.parse(originalPolicy), {}, "Use a disposable policy file initialized to {}.");
const useSavedProfile = process.argv.includes("--saved-profile");
const profileDir = process.env.ROWFRAME_MYSQL_PROFILE_DIR;
const profileFile = profileDir && join(profileDir, "fixture.json");
if (useSavedProfile) {
  assert.ok(profileFile && !existsSync(profileFile), "Use a disposable Development workspace with an empty profile directory.");
}
const schema = useSavedProfile ? "rowframe_fixture_rf15" : "rowframe_fixture";
const source = `${schema}.approved_order_details`;

const queries = "/api/v1/pivots";
const reports = "/api/v1/reports";
const membersPath = "/api/v1/datasets/order-details/fields/customer/members";
const allowedCustomers = ["124", "141"];
const otherCustomer = "145";
const assigned = `customer_number IN (${allowedCustomers.join(", ")})`;
const amounts = ["0.20", "12345678901234567890.05", "1.25", "2.50"];
if (useSavedProfile) amounts.push("0.10", "0.05");
const amountFilter = `line_amount IN (${amounts.join(", ")})`;
const broadPivot = {
  datasetId: "order-details", rows: ["customer"], columns: ["product-line"], measures: ["sum-line-amount", "row-count"],
  filters: [{ fieldId: "line-amount", operator: "oneOf", values: amounts.map((value) => ({ type: "decimal", value })) }], inputs: [],
};
const restrictedPivot = { ...broadPivot, columns: [], measures: ["row-count"], filters: [] };
const temporaryReports = [];

function sql(statement) {
  return execFileSync(process.env.MYSQL_BIN ?? "mysql", [
    `--defaults-file=${admin}`, "--batch", "--skip-column-names", "--connect-timeout=3", "--execute", statement,
  ], { encoding: "utf8", timeout: 5_000 }).trimEnd().split("\n").filter(Boolean).map((row) => row.split("\t"));
}

async function client(account, workspace) {
  const browser = new FixtureBrowser();
  await signIn(browser, account, workspace);
  const { csrfToken } = await (await browser.request("/api/v1/session")).json();
  assert.ok(csrfToken);
  const write = (method, path, body) => browser.request(path, {
    method, headers: { Origin: app, "X-CSRF-Token": csrfToken, "Content-Type": "application/json" },
    body: body === undefined ? undefined : JSON.stringify(body),
  });
  return {
    get: (path) => browser.request(path),
    post: (path, body) => write("POST", path, body),
    put: (path, body) => write("PUT", path, body),
  };
}

async function json(response, status) {
  const body = await response.json();
  assert.equal(response.status, status, JSON.stringify(body));
  return body;
}

async function result(caller, queryId) {
  for (let attempt = 0; attempt < 80; attempt++) {
    const query = await json(await caller.get(`${queries}/${queryId}`), 200);
    if (query.status === "completed") return query.result;
    assert.ok(["queued", "running"].includes(query.status), JSON.stringify(query));
    await pause(100);
  }
  assert.fail("The query did not finish.");
}

function checkGroups(actual, pivot, predicate) {
  assert.deepEqual(actual.measures.map(({ id }) => id), pivot.measures);
  const amount = pivot.measures.includes("sum-line-amount");
  const levels = pivot.columns.length ? [[1, 1], [1, 0], [0, 1], [0, 0]] : [[1, 0], [0, 0]];
  const expected = levels.flatMap(([r, c]) => {
    const dimensions = [...(r ? ["customer_number", "customer_name"] : []), ...(c ? ["product_line_id", "product_line"] : [])];
    const rows = sql(`SELECT ${r ? "customer_number, customer_name" : "NULL, NULL"}, ${c ? "product_line_id, product_line" : "NULL, NULL"},
      ${amount ? "SUM(line_amount)," : ""} COUNT(*) FROM ${source}
      WHERE ${predicate} ${dimensions.length ? `GROUP BY ${dimensions.join(", ")}` : ""}`);
    return rows.map(([rowId, rowLabel, columnId, columnLabel, ...values]) => [
      r, c, r ? [rowId, rowLabel] : null, c ? [columnId, columnLabel] : null,
      values.map((value, index) => value === "NULL" ? null : [amount && index === 0 ? "decimal" : "integer", value]),
    ]);
  });
  function group(r, c, row, column, values) {
    const member = (axis, index) => axis[index].members.map(({ memberId, label }) => [memberId, label])[0];
    if (r === 0) assert.equal(row, undefined);
    if (c === 0) assert.equal(column, undefined);
    return [r, c, r ? member(actual.rows, row) : null, c ? member(actual.columns, column) : null,
      values.map((value) => value === null ? null : [value.type, value.value])];
  }
  const observed = [
    ...actual.cells.map(({ row, column, values }) => group(1, pivot.columns.length, row, pivot.columns.length ? column : undefined, values)),
    ...actual.totals.map(({ rowLevel, columnLevel, row, column, values }) => group(rowLevel, columnLevel, row, column, values)),
  ];
  assert.deepEqual(observed.map((entry) => JSON.stringify(entry)).sort(), expected.map((entry) => JSON.stringify(entry)).sort());
}

async function checkRun(caller, pivot, predicate) {
  const { queryId } = await json(await caller.post(queries, pivot), 202);
  checkGroups(await result(caller, queryId), pivot, predicate);
  return queryId;
}

async function saveReport(caller, pivot) {
  const saved = await json(await caller.post(reports, { name: "Row scope verification", definition: savedDefinition(pivot) }), 201);
  assert.match(saved.id, /^[a-f0-9-]{36}$/);
  temporaryReports.push(saved.id);
  assert.deepEqual(await json(await caller.get(`${reports}/${saved.id}`), 200), saved);
  return saved;
}

async function checkRefresh(caller, pivot, predicate) {
  const saved = await saveReport(caller, pivot);
  return { saved, queryId: await refresh(caller, saved, predicate) };
}

async function refresh(caller, saved, predicate) {
  const { queryId, report } = await json(await caller.post(`${reports}/${saved.id}/refresh`), 202);
  assert.deepEqual(report, saved);
  checkGroups(await result(caller, queryId), saved.definition.pivot, predicate);
  return queryId;
}

async function checkMemberPages(caller, predicate) {
  const expected = sql(`SELECT DISTINCT customer_number, customer_name FROM ${source}
    WHERE ${predicate} ORDER BY customer_number`).map(([id, label]) => ({ id, label }));
  const found = [];
  let cursor;
  let firstCursor;
  do {
    const parameters = new URLSearchParams({ limit: "1" });
    if (cursor) parameters.set("cursor", cursor);
    const page = await json(await caller.get(`${membersPath}?${parameters}`), 200);
    found.push(...page.members);
    assert.ok(found.length <= expected.length);
    cursor = page.nextCursor;
    firstCursor ??= cursor;
  } while (cursor);
  assert.deepEqual(found, expected);
  return firstCursor;
}

function replacePolicy(content) {
  const temporary = `${policyFile}.${randomUUID()}`;
  writeFileSync(temporary, content, { mode: 0o600, flag: "wx" });
  renameSync(temporary, policyFile);
}

let policyChanged = false;
let profileActivated = false;
let addedLine = false;
const lineId = "18446744073709551515";
try {
  if (useSavedProfile) {
    const path = "/api/v1/workspaces/fixture/connection";
    const operator = await client("fixture-admin");
    const { profile } = await json(await operator.get(path), 200);
    const proposal = {
      ...profile, name: "RF15 SQL verification", database: schema,
      allowedSchemas: [], allowedViews: ["approved_order_details", "approved_orders"].map((view) => ({ schema, view })),
    };
    // The alternate view drops the 0.10 Twin Models / Classic Cars line and retains every grouping and region ID.
    const customerProductLine = `customer_number = ${allowedCustomers[0]} AND product_line_id = 12`;
    assert.deepEqual(sql(`SELECT SUM(line_amount), COUNT(*) FROM ${source} WHERE ${customerProductLine}`), [["0.20", "1"]]);
    assert.deepEqual(sql(`SELECT SUM(line_amount), COUNT(*) FROM rowframe_fixture.approved_order_details WHERE ${customerProductLine}`), [["0.30", "2"]]);
    const reading = await json(await operator.post(path + "/test", proposal), 200);
    assert.match(reading.tlsVersion, /^TLSv1\.[23]$/);
    const activation = await operator.put(path, proposal);
    profileActivated = activation.ok;
    assert.deepEqual((await json(activation, 200)).profile, proposal);
    assert.deepEqual((await json(await (await client("fixture-admin")).get(path), 200)).profile, proposal);
  }
  const broad = await client("fixture-analyst");
  const restricted = await client("fixture-restricted");
  await checkMemberPages(broad, "TRUE");
  const restrictedCursor = await checkMemberPages(restricted, assigned);
  assert.ok(restrictedCursor, "Both Twin Models IDs must be present as distinct members.");
  const cursorURL = `${membersPath}?limit=1&cursor=${encodeURIComponent(restrictedCursor)}`;
  assert.equal((await (await client("fixture-restricted")).get(cursorURL)).status, 400);
  assert.equal((await (await client("fixture-analyst", "fixture-test")).get(cursorURL)).status, 400);
  const invalidCursor = Buffer.from(restrictedCursor, "base64");
  invalidCursor[invalidCursor.length - 1] ^= 1;
  assert.equal((await restricted.get(`${membersPath}?limit=1&cursor=${encodeURIComponent(invalidCursor.toString("base64"))}`)).status, 400);
  for (const term of [otherCustomer, "Other Models"]) assert.deepEqual(await json(await restricted.get(`${membersPath}?q=${encodeURIComponent(term)}`), 200), { members: [] });

  await checkRun(broad, broadPivot, amountFilter);
  const broadReport = await checkRefresh(broad, broadPivot, amountFilter);
  await checkRun(restricted, restrictedPivot, assigned);
  const restrictedReport = await checkRefresh(restricted, restrictedPivot, assigned);
  const nestedOrdersReport = await saveReport(restricted, restrictedOrders);
  const nestedOrdersRefresh = `${reports}/${nestedOrdersReport.id}/refresh`;
  const nestedOrdersReference = restrictedOrdersReference((statement) => sql(statement).map(([line]) => line), schema);
  const restrictedNestedRun = await json(await restricted.post(queries, restrictedOrders), 202);
  compareHierarchy(await result(restricted, restrictedNestedRun.queryId), nestedOrdersReference);
  const restrictedNestedRefresh = await json(await restricted.post(nestedOrdersRefresh), 202);
  compareHierarchy(await result(restricted, restrictedNestedRefresh.queryId), nestedOrdersReference);
  const member = (value) => ({ type: "member", value });
  for (const condition of [{ operator: "equals", value: member(otherCustomer) }, { operator: "oneOf", values: [member(allowedCustomers[0]), member(otherCustomer)] }]) {
    const denied = { ...restrictedPivot, filters: [{ fieldId: "customer", ...condition }] };
    assert.equal((await json(await restricted.post(queries, denied), 403)).code, "filter_forbidden");
  }
  const decimal = (value) => ({ type: "decimal", value });
  const endpoints = ["0.20", "12345678901234567890.05"];
  await checkRun(broad, { ...broadPivot, filters: [
    { fieldId: "customer", operator: "oneOf", values: allowedCustomers.map(member) },
    { fieldId: "line-amount", operator: "between", lower: decimal(endpoints[0]), upper: decimal(endpoints[1]) },
  ] }, `${assigned} AND line_amount BETWEEN ${endpoints.join(" AND ")}`);
  for (const [operator, symbol] of [["lessThan", "<"], ["lessThanOrEqual", "<="], ["greaterThan", ">"],
    ["greaterThanOrEqual", ">="], ["notEquals", "<>"]]) {
    await checkRun(broad, { ...broadPivot, filters: [{ fieldId: "line-amount", operator, value: decimal(endpoints[0]) }] },
      `line_amount ${symbol} ${endpoints[0]}`);
  }
  for (const condition of [
    { operator: "between", lower: decimal(endpoints[1]), upper: decimal(endpoints[0]) },
    { operator: "between", lower: decimal("0.201"), upper: decimal(endpoints[1]) },
    { operator: "greaterThan", value: decimal("1e2") },
    { operator: "isBlank" },
    { operator: "isNull", value: null },
  ]) {
    const rejected = { ...broadPivot, filters: [{ fieldId: "line-amount", ...condition }] };
    assert.equal((await json(await broad.post(queries, rejected), 422)).code, "invalid_pivot");
  }

  if (useSavedProfile) {
    const path = `${reports}/${broadReport.saved.id}`;
    for (const other of [await client("fixture-peer"), await client("fixture-analyst", "fixture-test")]) {
      assert.equal((await other.get(path)).status, 404);
      assert.equal((await other.post(path + "/refresh")).status, 404);
    }
    sql(`INSERT INTO rowframe_fixture_cases.orderdetails (order_number, customer_number, product_line_id, line_amount)
         VALUES (${lineId}, ${allowedCustomers[0]}, 12, 0.05)`);
    addedLine = true;
    await refresh(broad, broadReport.saved, amountFilter);
    await refresh(restricted, restrictedReport.saved, assigned);
    console.log("Verified saved-profile routing and report isolation, then matched fresh SQL totals after a fixture row changed.");
  }

  if (policyFile) {
    const share = "percent.row-count";
    const shareSQL = (predicate) => `ROUND(CAST(COUNT(*) AS DECIMAL(65,20)) / NULLIF((SELECT COUNT(*) FROM ${source} WHERE ${predicate}), 0), 4)`;
    const nestedPivot = { ...broadPivot, rows: ["customer-country", "customer"], columns: ["product-line", "order-date"],
      measures: [...broadPivot.measures, share] };
    const checkNested = async (queryId, predicate) => compareHierarchy(await result(broad, queryId), {
      rows: ["BINARY customer_country", "customer_number"], columns: ["product_line_id", "order_date"],
      measures: ["SUM(line_amount)", "COUNT(*)", shareSQL(predicate)], source: `${source} WHERE ${predicate}`,
      sql: (statement) => sql(statement).map(([line]) => line),
    });
    const nestedSaved = await saveReport(broad, nestedPivot);
    const initialNested = await json(await broad.post(queries, nestedPivot), 202);
    await checkNested(initialNested.queryId, amountFilter);
    const checkRestrictedShare = async (queryId, predicate) => compareHierarchy(await result(restricted, queryId), {
      rows: ["customer_number"], columns: [], measures: [shareSQL(predicate)], source: `${source} WHERE ${predicate}`,
      sql: (statement) => sql(statement).map(([line]) => line),
    });
    const sharedPivot = { ...restrictedPivot, measures: [share] };
    const restrictedShare = await saveReport(restricted, sharedPivot);
    const sharedRun = await json(await restricted.post(queries, sharedPivot), 202);
    await checkRestrictedShare(sharedRun.queryId, assigned);

    replacePolicy(JSON.stringify({ fixture: { "fixture-restricted": [allowedCustomers[0], otherCustomer], "fixture-analyst": allowedCustomers } }));
    policyChanged = true;
    const previousQuery = `${queries}/${restrictedReport.queryId}`;
    assert.equal((await json(await restricted.get(previousQuery), 404)).code, "query_not_found");
    assert.equal((await restricted.get(cursorURL)).status, 400);
    assert.equal((await json(await restricted.get(`${queries}/${restrictedNestedRefresh.queryId}`), 404)).code, "query_not_found");
    assert.equal((await json(await restricted.post(nestedOrdersRefresh), 403)).code, "report_forbidden");
    const narrowed = `customer_number = ${allowedCustomers[0]}`;
    assert.equal((await json(await restricted.get(`${queries}/${sharedRun.queryId}`), 404)).code, "query_not_found");
    const narrowedShare = await json(await restricted.post(`${reports}/${restrictedShare.id}/refresh`), 202);
    await checkRestrictedShare(narrowedShare.queryId, narrowed);
    await checkMemberPages(restricted, narrowed);
    await checkRun(restricted, restrictedPivot, narrowed);
    await refresh(restricted, restrictedReport.saved, narrowed);
    await checkMemberPages(broad, assigned);
    await checkRun(broad, broadPivot, `${assigned} AND ${amountFilter}`);
    await refresh(broad, broadReport.saved, `${assigned} AND ${amountFilter}`);
    assert.equal((await json(await broad.get(`${queries}/${initialNested.queryId}`), 404)).code, "query_not_found");
    const refreshedNested = await json(await broad.post(`${reports}/${nestedSaved.id}/refresh`), 202);
    await checkNested(refreshedNested.queryId, `${assigned} AND ${amountFilter}`);
    replacePolicy(originalPolicy);
    policyChanged = false;
    assert.equal((await restricted.get(previousQuery)).status, 404);
    assert.equal((await restricted.get(cursorURL)).status, 400);
    console.log("Verified live scope changes invalidate completed results and signed cursors, and matched all nested groups after a row grant was narrowed.");
  }
  console.log("Matched all nine restricted Orders grouping levels on Run and Refresh with a typed filter and required input.");
  console.log(`Matched row-scoped member pages, detail, axis totals, and grand totals on Run and refresh through ${source}.`);
} finally {
  if (policyChanged) replacePolicy(originalPolicy);
  if (profileActivated) rmSync(profileFile);
  if (addedLine) sql(`DELETE FROM rowframe_fixture_cases.orderdetails WHERE order_number = ${lineId}`);
  if (temporaryReports.length) sql(`DELETE FROM rowframe_reports.saved_reports WHERE id IN (${temporaryReports.map((id) => `'${id}'`).join(", ")})`);
}
