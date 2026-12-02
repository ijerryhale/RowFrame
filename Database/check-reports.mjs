//
//  check-reports.mjs
//  RowFrame
//
//  Copyright (c) 2026 Jerry Hale.
//
//  This file is part of RowFrame and is licensed under the GNU Affero
//  General Public License, version 3 only. See LICENSE for the full text.
//
//  SPDX-License-Identifier: AGPL-3.0-only
//

// Exercise report creation, revisions, reopening, and live refresh across workspace and owner boundaries.

import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { randomBytes, randomUUID } from "node:crypto";
import { readdirSync, readFileSync } from "node:fs";
import { setTimeout } from "node:timers/promises";
import { app, FixtureBrowser, signIn } from "../Identity/fixture-browser.mjs";
import { defaultReportLayout } from "./report-fixture.mjs";

const adminConfig = process.env.ROWFRAME_MYSQL_TEST_ADMIN_CNF;
assert.ok(adminConfig, "Set ROWFRAME_MYSQL_TEST_ADMIN_CNF to a private administrator option file.");
const mysql = process.env.MYSQL_BIN ?? "mysql";
const mysqlArgs = [`--defaults-file=${adminConfig}`, "--batch", "--skip-column-names", "--connect-timeout=3"];
const reports = "/api/v1/reports";
const dataset = "/api/v1/datasets/order-details";
const customerNumber = "124";
const productLine = "12";
const testLine = BigInt(`0x${randomBytes(8).toString("hex")}`) | (1n << 63n);
const temporaryReports = [];
let insertedLine = false;

function sql(statement) {
  return execFileSync(mysql, [...mysqlArgs, "--execute", statement], { encoding: "utf8", timeout: 5_000 }).trim();
}

async function session(account, workspace) {
  const browser = new FixtureBrowser();
  await signIn(browser, account, workspace);
  const { csrfToken } = await (await browser.request("/api/v1/session")).json();
  assert.ok(csrfToken);
  return {
    read: (path) => browser.request(path),
    write: (method, path, body, token = csrfToken, revision) => browser.request(path, {
      method,
      headers: {
        Origin: app,
        "X-CSRF-Token": token,
        ...(revision ? { "If-Match": `"${revision}"` } : {}),
        ...(body === undefined ? {} : { "Content-Type": "application/json" }),
      },
      body: body === undefined ? undefined : JSON.stringify(body),
    }),
  };
}

async function savedBody(response, status) {
  const report = await responseBody(response, status);
  assert.equal(response.headers.get("etag"), `"${report.updatedAt}"`);
  return report;
}

async function responseBody(response, status) {
  const body = await response.json();
  assert.equal(response.status, status, `${new URL(response.url).pathname} returned ${JSON.stringify(body)}`);
  assert.equal(response.headers.get("cache-control"), "no-store");
  return body;
}

async function refresh(owner, path, expectedReport) {
  const receipt = await responseBody(await owner.write("POST", path + "/refresh"), 202);
  assert.equal(receipt.status, "queued");
  assert.deepEqual(receipt.report, expectedReport);
  for (let attempt = 0; attempt < 80; attempt++) {
    const query = await responseBody(await owner.read(`/api/v1/pivots/${receipt.queryId}`), 200);
    switch (query.status) {
      case "completed": return query.result;
      case "failed": assert.fail(JSON.stringify(query.error));
      case "cancelled": assert.fail("The refreshed query was unexpectedly cancelled.");
    }
    await setTimeout(100);
  }
  assert.fail("The refreshed query did not finish.");
}

function checkResult(result, amount, count) {
  const { rows, columns, measures, cells } = result;
  const row = rows.findIndex(({ members }) => members[0].memberId === customerNumber);
  const column = columns.findIndex(({ members }) => members[0].memberId === productLine);
  assert.ok(row >= 0 && column >= 0, "Expected the exact fixture member IDs in the result");
  assert.deepEqual(measures.map(({ id }) => id), ["row-count", "sum-line-amount"]);
  assert.deepEqual(cells.find((cell) => cell.row === row && cell.column === column)?.values, [
    { type: "integer", value: count },
    { type: "decimal", value: amount },
  ]);
  assert.equal(sql(`
    SELECT SUM(line_amount), COUNT(*)
    FROM rowframe_fixture.approved_order_details
    WHERE customer_number = ${customerNumber} AND product_line_id = ${productLine}
  `), `${amount}\t${count}`);
}

const draft = {
  name: "RF33 check – Twin Models orders",
  definition: {
    formatVersion: 2,
    pivot: {
      datasetId: "order-details",
      rows: ["customer"],
      columns: ["product-line"],
      measures: ["sum-line-amount", "row-count"],
      filters: [
        { fieldId: "customer", operator: "equals", value: { type: "member", value: customerNumber } },
        { fieldId: "line-amount", operator: "oneOf", values: ["0.10", "0.20", "0.05", "12345678901234567890.05"]
          .map((value) => ({ type: "decimal", value })) },
      ],
      inputs: [],
    },
    display: { memberLabels: "both", measureAxis: "rows", excludeZeros: true },
    layout: defaultReportLayout,
  },
};

const currentDraft = {
  name: "RF33 event summary",
  definition: {
    formatVersion: 2,
    pivot: {
      datasetId: "orders", rows: ["customer", "customer-name"], columns: ["status", "order-number"],
      measures: ["row-count"],
      filters: [{ fieldId: "order-number", operator: "between", lower: { type: "integer", value: "1" },
        upper: { type: "integer", value: "9007199254740993" } }],
      inputs: [{ inputId: "selected-customer", values: [customerNumber, "141"].map((value) => ({ type: "member", value })) }],
    },
    display: { memberLabels: "id", measureAxis: "rows", excludeZeros: true },
    layout: {
      levels: [
        { fieldId: "customer", direction: "desc", measureId: "row-count", subtotal: false },
        { fieldId: "status", direction: "asc", subtotal: false },
      ],
      showRowTotals: false, showColumnTotals: true, showGrandTotal: false,
    },
  },
};

async function checkActions(owner, returning, peer, otherWorkspace) {
  const definition = currentDraft.definition;
  for (const change of [
    { formatVersion: 3 },
    { layout: undefined },
    { layout: { ...definition.layout, levels: Array(2).fill(definition.layout.levels[0]) } },
    { layout: { ...definition.layout, levels: [{ fieldId: "order-number-other", direction: "asc", subtotal: true }] } },
    { layout: { ...definition.layout, levels: [{ ...definition.layout.levels[0], measureId: "sum-line-amount" }] } },
  ]) {
    const response = await owner.write("POST", reports, { ...currentDraft, definition: { ...definition, ...change } });
    assert.equal((await responseBody(response, 422)).code, "invalid_report");
  }

  const original = await savedBody(await owner.write("POST", reports, currentDraft), 201);
  temporaryReports.push(original.id);
  const path = reports + "/" + original.id;
  assert.deepEqual(original.definition, definition);
  assert.deepEqual(await savedBody(await returning.read(path), 200), original);
  const version = (id) => sql(`SELECT JSON_UNQUOTE(JSON_EXTRACT(definition, '$.formatVersion')) FROM rowframe_reports.saved_reports WHERE id = '${id}'`);
  const storedDefinition = (id) => sql(`SELECT CAST(definition AS CHAR) FROM rowframe_reports.saved_reports WHERE id = '${id}'`);
  assert.equal(version(original.id), "2");
  const stored = storedDefinition(original.id);
  assert.deepEqual(JSON.parse(stored), definition);
  const expected = sql(`SELECT COUNT(*) FROM rowframe_fixture.approved_orders WHERE customer_number IN (${customerNumber}, 141)`);
  assert.equal((await refresh(returning, path, original)).totals.find(({ rowLevel, columnLevel }) => rowLevel === 0 && columnLevel === 0)
    ?.values[0].value, expected);

  const name = { name: "RF33 renamed events" };
  for (const [method, url, body] of [
    ["PUT", path, currentDraft], ["PATCH", path, name], ["POST", path + "/duplicate", name], ["DELETE", path, undefined],
  ]) {
    assert.equal((await responseBody(await owner.write(method, url, body), 428)).code, "report_revision_required");
    assert.equal((await owner.write(method, url, body, "", original.updatedAt)).status, 403);
    for (const caller of [peer, otherWorkspace]) {
      assert.equal((await caller.write(method, url, body, undefined, original.updatedAt)).status, 404);
    }
  }
  assert.equal((await owner.write("PATCH", path, { name: "  " }, undefined, original.updatedAt)).status, 422);

  const edits = await Promise.all([
    owner.write("PATCH", path, name, undefined, original.updatedAt),
    returning.write("PUT", path, { ...currentDraft, name: "RF33 concurrently saved events" }, undefined, original.updatedAt),
  ]);
  assert.deepEqual(edits.map(({ status }) => status).sort(), [200, 412]);
  const winner = await savedBody(edits.find(({ status }) => status === 200), 200);
  assert.equal((await responseBody(edits.find(({ status }) => status === 412), 412)).code, "report_changed");
  assert.ok(winner.updatedAt > original.updatedAt);
  for (const [method, url, body] of [
    ["PUT", path, currentDraft], ["PATCH", path, name], ["POST", path + "/duplicate", name], ["DELETE", path, undefined],
  ]) {
    const stale = await owner.write(method, url, body, undefined, original.updatedAt);
    assert.equal((await responseBody(stale, 412)).code, "report_changed");
  }

  const renamed = await savedBody(await owner.write("PATCH", path, name, undefined, winner.updatedAt), 200);
  assert.equal(renamed.name, name.name);
  assert.deepEqual(renamed.definition, definition);
  assert.equal(storedDefinition(original.id), stored);
  const copy = await savedBody(await owner.write("POST", path + "/duplicate", { name: "RF33 event copy" }, undefined, renamed.updatedAt), 201);
  temporaryReports.push(copy.id);
  assert.notEqual(copy.id, original.id);
  assert.equal(storedDefinition(copy.id), stored);
  assert.deepEqual(copy.definition, definition);
  assert.deepEqual(await savedBody(await owner.read(path), 200), renamed);
  const copyPath = reports + "/" + copy.id;
  const deleted = await owner.write("DELETE", copyPath, undefined, undefined, copy.updatedAt);
  assert.equal(deleted.status, 204);
  assert.equal(await deleted.text(), "");
  assert.equal((await owner.read(copyPath)).status, 404);
  assert.equal((await owner.write("POST", copyPath + "/refresh")).status, 404);
  assert.ok(!(await responseBody(await owner.read(reports), 200)).reports.some(({ id }) => id === copy.id));
  assert.deepEqual(await savedBody(await owner.read(path), 200), renamed);
}

function reportKeyWidths() {
  return sql(`SELECT COLUMN_NAME, CHARACTER_MAXIMUM_LENGTH FROM information_schema.COLUMNS
    WHERE TABLE_SCHEMA = 'rowframe_reports' AND TABLE_NAME = 'saved_reports'
      AND COLUMN_NAME IN ('dataset_id', 'owner_id') ORDER BY COLUMN_NAME`);
}

async function checkReportMigrations() {
  assert.equal(reportKeyWidths(), "dataset_id\t64\nowner_id\t64");
  const owner = await session("fixture-analyst");
  const testOwner = await session("fixture-analyst", "fixture-test");
  const create = async (caller) => {
    const report = await savedBody(await caller.write("POST", reports, currentDraft), 201);
    assert.match(report.id, /^[a-f0-9-]{36}$/);
    temporaryReports.push(report.id);
    assert.deepEqual(report.definition, currentDraft.definition);
    return report;
  };
  const original = await create(owner);
  const testReport = await create(testOwner);
  const path = reports + "/" + original.id;
  const testPath = reports + "/" + testReport.id;
  const storedRows = () => sql(`SELECT id, workspace_id, owner_issuer, owner_id, dataset_id, HEX(name),
    CAST(definition AS CHAR), updated_at FROM rowframe_reports.saved_reports ORDER BY id`);
  const before = storedRows();
  assert.equal(before.split("\n").length, 2);
  assert.ok(before.includes(`${original.id}\tfixture\thttps://127.0.0.1:8444\tfixture-analyst\torders\t`));
  assert.ok(before.includes(`${testReport.id}\tfixture-test\thttps://127.0.0.1:8445\tfixture-analyst\torders\t`));

  const directory = new URL("./migrations/", import.meta.url);
  const migrations = readdirSync(directory).filter((name) => name.endsWith(".sql")).sort();
  for (let pass = 0; pass < 2; pass++) {
    for (const name of migrations) {
      execFileSync(mysql, mysqlArgs, { input: readFileSync(new URL(name, directory)), timeout: 5_000 });
    }
    assert.equal(reportKeyWidths(), "dataset_id\t720\nowner_id\t255");
    assert.equal(storedRows(), before);
  }

  const returning = await session("fixture-analyst");
  const peer = await session("fixture-peer");
  assert.deepEqual(await savedBody(await returning.read(path), 200), original);
  assert.deepEqual(await savedBody(await testOwner.read(testPath), 200), testReport);
  assert.equal((await returning.read(testPath)).status, 404);
  for (const caller of [peer, testOwner]) {
    const list = await responseBody(await caller.read(reports), 200);
    assert.ok(!list.reports.some(({ id }) => id === original.id));
    assert.equal((await caller.read(path)).status, 404);
    assert.equal((await caller.write("PUT", path, currentDraft, undefined, original.updatedAt)).status, 404);
    assert.equal((await caller.write("POST", path + "/refresh")).status, 404);
  }

  const edited = {
    name: "RF50 migrated report",
    definition: { ...currentDraft.definition, display: { ...currentDraft.definition.display, measureAxis: "columns" } },
  };
  assert.equal((await responseBody(await returning.write("PUT", path, edited), 428)).code, "report_revision_required");
  const updated = await savedBody(await returning.write("PUT", path, edited, undefined, original.updatedAt), 200);
  assert.equal(updated.id, original.id);
  assert.equal(updated.name, edited.name);
  assert.deepEqual(updated.definition, edited.definition);
  assert.ok(updated.updatedAt > original.updatedAt);
  const stale = await returning.write("PUT", path, currentDraft, undefined, original.updatedAt);
  assert.equal((await responseBody(stale, 412)).code, "report_changed");
  const expected = sql(`SELECT COUNT(*) FROM rowframe_fixture.approved_orders WHERE customer_number IN (${customerNumber}, 141)
    AND order_number BETWEEN 1 AND 9007199254740993`);
  const result = await refresh(returning, path, updated);
  const total = result.totals.find(({ rowLevel, columnLevel }) => rowLevel === 0 && columnLevel === 0);
  assert.deepEqual(total?.values, [{ type: "integer", value: expected }]);
  assert.deepEqual(await savedBody(await owner.read(path), 200), updated);
  console.log("Verified migrated and reapplied report-store schema, current-format data, owner and workspace isolation, revision checks, reopen, edit, and SQL refresh.");
}

async function checkFreshReports() {
  assert.equal(reportKeyWidths(), "dataset_id\t720\nowner_id\t255");
  const signedOut = new FixtureBrowser();
  assert.equal((await signedOut.request(reports)).status, 401);
  const owner = await session("fixture-analyst");
  assert.equal((await owner.write("POST", reports, draft, "")).status, 403);
  const invalidPivot = { ...draft.definition.pivot, rows: ["line-amount"] };
  assert.equal((await owner.write("POST", reports, { ...draft, definition: { ...draft.definition, pivot: invalidPivot } })).status, 422);

  const created = await savedBody(await owner.write("POST", reports, draft), 201);
  assert.match(created.id, /^[a-f0-9-]{36}$/);
  const savedId = created.id;
  temporaryReports.push(savedId);
  assert.deepEqual(created.definition, draft.definition);
  assert.equal(created.name, draft.name);
  const path = reports + "/" + savedId;
  const revised = {
    name: draft.name + " updated",
    definition: { ...draft.definition, pivot: { ...draft.definition.pivot, measures: ["row-count", "sum-line-amount"] } },
  };
  assert.equal((await owner.write("PUT", path, revised, "")).status, 403);
  const saved = await savedBody(await owner.write("PUT", path, revised, undefined, created.updatedAt), 200);
  assert.equal(saved.id, savedId);
  assert.ok(saved.updatedAt > created.updatedAt);
  assert.deepEqual(saved.definition, revised.definition);
  assert.equal(saved.name, revised.name);

  const returning = await session("fixture-analyst");
  const list = await responseBody(await returning.read(reports), 200);
  assert.deepEqual(list.reports.find(({ id }) => id === savedId),
    { id: savedId, name: saved.name, datasetId: "order-details", updatedAt: saved.updatedAt });
  assert.deepEqual(await responseBody(await returning.read(path), 200), saved);
  assert.equal((await returning.write("POST", path + "/refresh", undefined, "")).status, 403);
  checkResult(await refresh(returning, path, saved), "0.30", "2");

  const peer = await session("fixture-peer");
  assert.equal((await peer.read(dataset)).status, 200);
  assert.ok(!(await responseBody(await peer.read(reports), 200)).reports.some(({ id }) => id === savedId));
  assert.equal((await peer.read(path)).status, 404);
  assert.equal((await peer.write("PUT", path, revised)).status, 404);
  assert.equal((await peer.write("POST", path + "/refresh")).status, 404);

  const otherWorkspace = await session("fixture-analyst", "fixture-test");
  assert.equal((await otherWorkspace.read(dataset)).status, 200);
  assert.ok(!(await responseBody(await otherWorkspace.read(reports), 200)).reports.some(({ id }) => id === savedId));
  assert.equal((await otherWorkspace.read(path)).status, 404);
  assert.equal((await otherWorkspace.write("PUT", path, revised)).status, 404);
  assert.equal((await otherWorkspace.write("POST", path + "/refresh")).status, 404);
  const testReport = await responseBody(await otherWorkspace.write("POST", reports, draft), 201);
  assert.match(testReport.id, /^[a-f0-9-]{36}$/);
  temporaryReports.push(testReport.id);
  assert.equal(sql(`SELECT workspace_id, owner_issuer, owner_id FROM rowframe_reports.saved_reports
    WHERE id = '${testReport.id}'`), "fixture-test\thttps://127.0.0.1:8445\tfixture-analyst");
  assert.equal((await owner.read(reports + "/" + testReport.id)).status, 404);
  await checkActions(owner, returning, peer, otherWorkspace);

  const viewer = await session("fixture-viewer");
  assert.deepEqual(await responseBody(await viewer.read(reports), 200), { reports: [] });
  assert.equal((await viewer.write("POST", reports, draft)).status, 403);
  const restricted = await session("fixture-restricted");
  const allowedDraft = {
    name: "RF11 permitted customerNumber counts",
    definition: { ...draft.definition, pivot: {
      ...draft.definition.pivot, columns: [], measures: ["row-count"], filters: [],
    } },
  };
  assert.equal((await restricted.write("POST", reports, draft)).status, 422);
  const allowedReport = await responseBody(await restricted.write("POST", reports, allowedDraft), 201);
  assert.match(allowedReport.id, /^[a-f0-9-]{36}$/);
  temporaryReports.push(allowedReport.id);
  const allowedPath = reports + "/" + allowedReport.id;
  assert.equal((await restricted.write("PUT", allowedPath, revised, undefined, allowedReport.updatedAt)).status, 422);
  assert.deepEqual(await responseBody(await restricted.read(allowedPath), 200), allowedReport);
  assert.deepEqual((await refresh(restricted, allowedPath, allowedReport)).measures.map(({ id }) => id), ["row-count"]);

  for (const [account, caller] of [["fixture-viewer", viewer], ["fixture-restricted", restricted]]) {
    const revokedId = randomUUID();
    sql(`
      INSERT INTO rowframe_reports.saved_reports (id, workspace_id, owner_issuer, owner_id, dataset_id, name, definition, updated_at)
      SELECT '${revokedId}', workspace_id, owner_issuer, '${account}', dataset_id, name, definition, updated_at
      FROM rowframe_reports.saved_reports WHERE id = '${savedId}'
    `);
    temporaryReports.push(revokedId);
    const revokedPath = reports + "/" + revokedId;
    const visible = await responseBody(await caller.read(reports), 200);
    assert.ok(!visible.reports.some(({ id }) => id === revokedId));
    if (caller === restricted) assert.ok(visible.reports.some(({ id }) => id === allowedReport.id));
    for (const response of [
      await caller.read(revokedPath),
      await caller.write("PUT", revokedPath, allowedDraft),
      await caller.write("PATCH", revokedPath, { name: "denied" }, undefined, saved.updatedAt),
      await caller.write("POST", revokedPath + "/duplicate", { name: "denied" }, undefined, saved.updatedAt),
      await caller.write("DELETE", revokedPath, undefined, undefined, saved.updatedAt),
      await caller.write("POST", revokedPath + "/refresh"),
    ]) {
      assert.deepEqual(await responseBody(response, 403), {
        code: "report_forbidden", message: "This account cannot access the saved report.",
      });
    }
  }

  sql(`
    INSERT INTO rowframe_fixture_cases.orderdetails (order_number, customer_number, product_line_id, line_amount)
    VALUES (${testLine}, ${customerNumber}, ${productLine}, 0.05)
  `);
  insertedLine = true;
  checkResult(await refresh(returning, path, saved), "0.35", "3");
  assert.deepEqual(await responseBody(await returning.read(path), 200), saved);
  console.log("Verified versioned layout and typed selections, revision-checked report actions, owner and workspace isolation, and live SQL refresh.");
}

try {
  assert.ok(process.argv.length === 2 || (process.argv.length === 3 && process.argv[2] === "--migrations"));
  if (process.argv[2] === "--migrations") await checkReportMigrations();
  else await checkFreshReports();
} finally {
  if (insertedLine) sql(`DELETE FROM rowframe_fixture_cases.orderdetails WHERE order_number = ${testLine}`);
  if (temporaryReports.length) sql(`DELETE FROM rowframe_reports.saved_reports WHERE id IN (${temporaryReports.map((id) => `'${id}'`).join(", ")})`);
}
