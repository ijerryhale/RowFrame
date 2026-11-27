import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { randomBytes, randomUUID } from "node:crypto";
import { setTimeout } from "node:timers/promises";
import { app, FixtureBrowser, signIn } from "../Identity/fixture-browser.mjs";

const adminConfig = process.env.ROWFRAME_MYSQL_TEST_ADMIN_CNF;
assert.ok(adminConfig, "Set ROWFRAME_MYSQL_TEST_ADMIN_CNF to a private administrator option file.");
const mysql = process.env.MYSQL_BIN ?? "mysql";
const reports = "/api/v1/reports";
const dataset = "/api/v1/datasets/order-lines";
const region = "9007199254740993";
const channel = "12";
const testLine = BigInt(`0x${randomBytes(8).toString("hex")}`) | (1n << 63n);
const temporaryReports = [];
let insertedLine = false;

function sql(statement) {
  return execFileSync(mysql, [
    `--defaults-file=${adminConfig}`, "--batch", "--skip-column-names", "--connect-timeout=3", "--execute", statement,
  ], { encoding: "utf8", timeout: 5_000 }).trim();
}

async function session(account, workspace) {
  const browser = new FixtureBrowser();
  await signIn(browser, account, workspace);
  const { csrfToken } = await (await browser.request("/api/v1/session")).json();
  assert.ok(csrfToken);
  return {
    read: (path) => browser.request(path),
    write: (method, path, body, token = csrfToken) => browser.request(path, {
      method,
      headers: {
        Origin: app,
        "X-CSRF-Token": token,
        ...(body === undefined ? {} : { "Content-Type": "application/json" }),
      },
      body: body === undefined ? undefined : JSON.stringify(body),
    }),
  };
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
  const row = rows.findIndex(({ members }) => members[0].memberId === region);
  const column = columns.findIndex(({ members }) => members[0].memberId === channel);
  assert.ok(row >= 0 && column >= 0, "Expected the exact fixture member IDs in the result");
  assert.deepEqual(measures.map(({ id }) => id), ["row-count", "sum-line-amount"]);
  assert.deepEqual(cells.find((cell) => cell.row === row && cell.column === column)?.values, [
    { type: "integer", value: count },
    { type: "decimal", value: amount },
  ]);
  assert.equal(sql(`
    SELECT SUM(line_amount), COUNT(*)
    FROM rowframe_fixture.approved_order_lines
    WHERE region_id = ${region} AND channel_id = ${channel}
  `), `${amount}\t${count}`);
}

const draft = {
  name: "RF07 check – West's orders",
  definition: {
    formatVersion: 1,
    pivot: {
      datasetId: "order-lines",
      rows: ["region"],
      columns: ["channel"],
      measures: ["sum-line-amount", "row-count"],
      filters: [
        { fieldId: "region", operator: "equals", value: { type: "member", value: region } },
        { fieldId: "line-amount", operator: "oneOf", values: ["0.10", "0.20", "0.05", "12345678901234567890.05"]
          .map((value) => ({ type: "decimal", value })) },
      ],
      inputs: [],
    },
    display: { memberLabels: "both", measureAxis: "rows", excludeZeros: true },
  },
};

try {
  const signedOut = new FixtureBrowser();
  assert.equal((await signedOut.request(reports)).status, 401);
  const owner = await session("fixture-analyst");
  assert.equal((await owner.write("POST", reports, draft, "")).status, 403);
  assert.equal((await owner.write("POST", reports, { ...draft, definition: { ...draft.definition, formatVersion: 2 } })).status, 422);
  const invalidPivot = { ...draft.definition.pivot, rows: ["line-amount"] };
  assert.equal((await owner.write("POST", reports, { ...draft, definition: { ...draft.definition, pivot: invalidPivot } })).status, 422);

  const created = await responseBody(await owner.write("POST", reports, draft), 201);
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
  const saved = await responseBody(await owner.write("PUT", path, revised), 200);
  assert.equal(saved.id, savedId);
  assert.ok(saved.updatedAt > created.updatedAt);
  assert.deepEqual(saved.definition, revised.definition);
  assert.equal(saved.name, revised.name);

  const returning = await session("fixture-analyst");
  const list = await responseBody(await returning.read(reports), 200);
  assert.deepEqual(list.reports.find(({ id }) => id === savedId),
    { id: savedId, name: saved.name, datasetId: "order-lines", updatedAt: saved.updatedAt });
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

  const viewer = await session("fixture-viewer");
  assert.deepEqual(await responseBody(await viewer.read(reports), 200), { reports: [] });
  assert.equal((await viewer.write("POST", reports, draft)).status, 403);
  const restricted = await session("fixture-restricted");
  const allowedDraft = {
    name: "RF11 permitted region counts",
    definition: { ...draft.definition, pivot: {
      ...draft.definition.pivot, columns: [], measures: ["row-count"], filters: [],
    } },
  };
  assert.equal((await restricted.write("POST", reports, draft)).status, 422);
  const allowedReport = await responseBody(await restricted.write("POST", reports, allowedDraft), 201);
  assert.match(allowedReport.id, /^[a-f0-9-]{36}$/);
  temporaryReports.push(allowedReport.id);
  const allowedPath = reports + "/" + allowedReport.id;
  assert.equal((await restricted.write("PUT", allowedPath, revised)).status, 422);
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
      await caller.write("POST", revokedPath + "/refresh"),
    ]) {
      assert.deepEqual(await responseBody(response, 403), {
        code: "report_forbidden", message: "This account cannot access the saved report.",
      });
    }
  }

  sql(`
    INSERT INTO rowframe_fixture.order_lines (order_line_id, region_id, channel_id, line_amount)
    VALUES (${testLine}, ${region}, ${channel}, 0.05)
  `);
  insertedLine = true;
  checkResult(await refresh(returning, path, saved), "0.35", "3");
  assert.deepEqual(await responseBody(await returning.read(path), 200), saved);
  console.log("Verified workspace and owner isolation, saved-definition access checks, CSRF, and live refresh from 0.30 / 2 to 0.35 / 3.");
} finally {
  if (insertedLine) sql(`DELETE FROM rowframe_fixture.order_lines WHERE order_line_id = ${testLine}`);
  if (temporaryReports.length) sql(`DELETE FROM rowframe_reports.saved_reports WHERE id IN (${temporaryReports.map((id) => `'${id}'`).join(", ")})`);
}
