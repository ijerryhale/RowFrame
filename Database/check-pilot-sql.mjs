//
//  check-pilot-sql.mjs
//  RowFrame
//
//  Copyright (c) 2026 Jerry Hale.
//
//  This file is part of RowFrame and is licensed under the GNU Affero
//  General Public License, version 3 only. See LICENSE for the full text.
//
//  SPDX-License-Identifier: AGPL-3.0-only
//

// Reconcile pilot dataset pivots and saved reports with SQL across permissions, currencies, and sparse groups.

import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { setTimeout as pause } from "node:timers/promises";
import { signIn } from "../Identity/fixture-browser.mjs";
import { compareHierarchy } from "./check-pivot-hierarchy.mjs";
import { savedDefinition } from "./report-fixture.mjs";

const schema = "rowframe_fixture";
const view = "approved_order_details";
const edgeTable = "pilot_currency_cases";
const edgeSource = `rowframe_catalog.${edgeTable}`;
const customerIDs = ["124", "141"];
export const pilotRestriction = {
  source: { schema, name: view }, customerColumn: "customer_number",
  restrictedColumns: ["customer_number", "product_line", "quantity_ordered"],
};
export const pilotOperators = [
  { subject: "sales-operator", displayName: "Staging operator", role: "administrator" },
  { subject: "sales-restricted", displayName: "Staging restricted analyst", role: "restrictedAnalyst", customerIDs },
];

const encode = (name) => Buffer.from(name).toString("base64url");
const sourceID = (schema, name) => `source.${encode(schema)}.${encode(name)}`;
const field = (name) => "field." + encode(name);
const measure = (kind, name) => `${kind}.${encode(name)}`;
const base = sourceID(schema, view);
const edge = sourceID("rowframe_catalog", edgeTable);
const curated = base.replace(/^source\./, "curated.");
const catalogs = "/api/v1/datasets";
const pivots = "/api/v1/pivots";
const reports = "/api/v1/reports";
const currency = (code) => ({ fieldId: field("currency_code"), operator: "equals", value: { type: "text", value: code } });

// The primary reference reads the normalized base tables and recomputes the extended line price.
const joins = `rowframe_fixture.sales_order_items AS i
  INNER JOIN rowframe_fixture.sales_orders AS o ON o.order_number = i.order_number
  INNER JOIN rowframe_fixture.sales_customers AS c ON c.customer_number = o.customer_number
  INNER JOIN rowframe_fixture.sales_products AS p ON p.product_id = i.product_id
  INNER JOIN rowframe_fixture.sales_product_lines AS l ON l.product_line_id = p.product_line_id`;
const amount = "i.quantity_ordered * i.unit_price";

function sql(query) {
  const admin = process.env.ROWFRAME_MYSQL_TEST_ADMIN_CNF;
  assert.ok(admin, "Use the disposable pilot rehearsal.");
  const output = execFileSync(process.env.MYSQL_BIN ?? "mysql", [
    `--defaults-file=${admin}`, "--batch", "--raw", "--skip-column-names", "--connect-timeout=3", "--execute",
    `SET SESSION time_zone = '+00:00'; SET SESSION div_precision_increment = 4; ${query}`,
  ], { encoding: "utf8", timeout: 5_000 }).trimEnd();
  return output ? output.split("\n") : [];
}

async function session(browser, subject, workspace) {
  const client = browser();
  await signIn(client, subject, workspace);
  const { csrfToken, user, workspace: active } = await json(await client.request("/api/v1/session"), 200);
  assert.equal(user.id, subject);
  assert.equal(active.id, workspace);
  return {
    get: (path) => client.request(path),
    write: (method, path, body) => client.request(path, { method,
      headers: { Origin: client.origin, "X-CSRF-Token": csrfToken,
        ...(body === undefined ? {} : { "Content-Type": "application/json" }) },
      body: body === undefined ? undefined : JSON.stringify(body),
    }),
  };
}

async function json(response, status, code) {
  const data = await response.json();
  assert.equal(response.status, status, JSON.stringify(data));
  if (code) assert.equal(data.code, code);
  return data;
}

async function settled(caller, receipt) {
  for (let attempt = 0; attempt < 80; attempt++) {
    const query = await json(await caller.get(`${pivots}/${receipt.queryId}`), 200);
    if (query.status === "completed" || query.status === "failed") return query;
    assert.ok(["queued", "running"].includes(query.status), JSON.stringify(query));
    await pause(75);
  }
  assert.fail("The pilot query did not finish.");
}

async function run(caller, pivot) {
  const receipt = await json(await caller.write("POST", pivots, pivot), 202);
  const query = await settled(caller, receipt);
  assert.equal(query.status, "completed", JSON.stringify(query));
  return query.result;
}

async function save(caller, name, pivot) {
  const definition = savedDefinition(pivot);
  const report = await json(await caller.write("POST", reports, { name, definition }), 201);
  assert.deepEqual(report.definition, definition);
  return report;
}

function reconcile(result, reference, ids, currencyCode) {
  assert.deepEqual(result.measures.map(({ id }) => id), ids);
  if (currencyCode) {
    assert.deepEqual(result.measures.filter(({ format }) => format === "currency").map(({ currencyCode }) => currencyCode),
      [currencyCode, currencyCode]);
  }
  compareHierarchy(result, { ...reference, sql });
  return result.totals.find(({ rowLevel, columnLevel }) => rowLevel === 0 && columnLevel === 0).values;
}

async function refresh(caller, report) {
  const path = `${reports}/${report.id}`;
  const list = await json(await caller.get(reports), 200);
  assert.ok(list.reports.some(({ id }) => id === report.id));
  assert.deepEqual(await json(await caller.get(path), 200), report);
  const receipt = await json(await caller.write("POST", `${path}/refresh`), 202);
  assert.deepEqual(receipt.report, report);
  const query = await settled(caller, receipt);
  assert.equal(query.status, "completed", JSON.stringify(query));
  return query.result;
}

export async function checkPilotSQL({ browser, workspace }) {
  assert.deepEqual(sql(`SELECT COUNT(*), COUNT(DISTINCT order_number, product_code),
    SUM(line_amount IS NULL OR customer_number IS NULL OR product_line_id IS NULL) FROM ${schema}.${view}`), ["921\t921\t0"]);
  assert.deepEqual(sql(`SELECT COUNT(*) FROM ${joins}`), ["921"]);
  const operator = await session(browser, "sales-operator", workspace);
  const broad = await session(browser, "sales-analyst", workspace);
  const restricted = await session(browser, "sales-restricted", workspace);

  const total = measure("sum", "line_amount");
  const average = measure("average", "line_amount");
  const distinct = measure("distinctCount", "customer_number");
  const share = "percent.sales-share";
  const money = (measureId, label) => ({ measureId, label, unit: "USD", normalizedCurrency: "USD" });
  const definition = {
    label: "Order details · USD sales", grain: "One product per order", fields: [], inputs: [],
    dateBuckets: { calendar: "gregorian", timeZone: "UTC" },
    measures: [money(total, "Line sales"), money(average, "Average line sale"),
      { measureId: distinct, label: "Distinct customers", unit: "customers" },
      { measureId: share, label: "Share of selected sales", unit: "%", format: "percentage", decimalScale: 4,
        percentOfTotal: { baseMeasureId: total, denominator: "grandTotal" } }],
  };
  await json(await operator.write("PUT", `/api/v1/workspaces/${workspace}/dataset-definitions/${base}`, { definition }), 200);

  const sales = {
    datasetId: curated, rows: [field("customer_country"), field("customer_number")],
    columns: [`bucket.month.${encode("order_date")}`, field("product_line_id")], measures: [total, average, distinct, share],
    filters: [
      { fieldId: field("customer_country"), operator: "oneOf", values: ["USA", "Canada"].map((value) => ({ type: "text", value })) },
      { fieldId: field("order_date"), operator: "between", lower: { type: "date", value: "2024-01-01" },
        upper: { type: "date", value: "2024-03-31" } },
    ], inputs: [],
  };
  const scope = `${joins} WHERE BINARY c.country IN ('USA', 'Canada') AND o.order_date BETWEEN '2024-01-01' AND '2024-03-31'`;
  const salesSQL = {
    rows: ["BINARY c.country", "o.customer_number"], columns: ["DATE_FORMAT(o.order_date, '%Y-%m-01')", "p.product_line_id"],
    measures: [`SUM(${amount})`, `AVG(${amount})`, "COUNT(DISTINCT o.customer_number)",
      `ROUND(CAST(SUM(${amount}) AS DECIMAL(65,20)) / NULLIF((SELECT SUM(${amount}) FROM ${scope}), 0), 4)`], source: scope,
  };
  const unitMeasures = ["row-count", measure("sum", "quantity_ordered"), distinct];
  const units = { datasetId: base, rows: [field("customer_number")], columns: [field("product_line"), field("quantity_ordered")],
    measures: unitMeasures, filters: [], inputs: [] };
  const unitsSQL = { rows: ["o.customer_number"], columns: ["BINARY l.name", "i.quantity_ordered"],
    measures: ["COUNT(*)", "SUM(i.quantity_ordered)", "COUNT(DISTINCT o.customer_number)"],
    source: `${joins} WHERE o.customer_number IN (124, 141)` };

  const restrictedCatalog = await json(await restricted.get(catalogs), 200);
  assert.deepEqual(restrictedCatalog.datasets.map(({ id }) => id), [base]);
  const restrictedFields = await json(await restricted.get(`${catalogs}/${base}`), 200);
  assert.deepEqual(restrictedFields.fields.map(({ id }) => id).sort(), pilotRestriction.restrictedColumns.map(field).sort());
  await json(await restricted.get(`${catalogs}/${curated}`), 404, "dataset_source_unavailable");
  await json(await restricted.write("POST", pivots, { ...units, measures: [total] }), 422, "invalid_pivot");

  const salesBefore = reconcile(await run(broad, sales), salesSQL, sales.measures, "USD");
  const unitsBefore = reconcile(await run(restricted, units), unitsSQL, unitMeasures);
  const salesReport = await save(broad, "RF52 monthly USD sales", sales);
  const unitsReport = await save(restricted, "RF52 customer line sizes", units);
  await json(await restricted.get(`${reports}/${salesReport.id}`), 404, "report_not_found");
  await json(await broad.get(`${reports}/${unitsReport.id}`), 404, "report_not_found");

  sql("UPDATE rowframe_fixture.sales_order_items SET quantity_ordered = quantity_ordered + 1 WHERE order_number = 10001 AND line_number = 1");
  const returningBroad = await session(browser, "sales-analyst", workspace);
  const returningRestricted = await session(browser, "sales-restricted", workspace);
  const salesAfter = reconcile(await refresh(returningBroad, salesReport), salesSQL, sales.measures, "USD");
  const unitsAfter = reconcile(await refresh(returningRestricted, unitsReport), unitsSQL, unitMeasures);
  assert.notEqual(salesAfter[0].value, salesBefore[0].value);
  assert.equal(BigInt(unitsAfter[1].value), BigInt(unitsBefore[1].value) + 1n);
  const values = (cells) => cells.map(({ value }) => value).join(", ");
  console.log(`RF52 broad totals (USD sum, USD average, distinct customers, sales share) ${values(salesBefore)} → ${values(salesAfter)}`);
  console.log(`RF52 restricted totals (lines, units, distinct customers) ${values(unitsBefore)} → ${values(unitsAfter)}`);

  const edgePivot = { datasetId: edge, rows: [field("customer_label"), field("customer_number")],
    columns: [field("product_line_key")], measures: [total, average, distinct, "row-count"], filters: [], inputs: [] };
  const rejectMixed = (query) => {
    assert.equal(query.status, "failed");
    assert.equal(query.error.code, "currency_scope_required");
    assert.equal(query.result, undefined);
  };
  rejectMixed(await settled(broad, await json(await broad.write("POST", pivots, edgePivot), 202)));
  const knownCurrencies = { ...edgePivot, filters: [{ fieldId: field("currency_code"), operator: "oneOf",
    values: ["USD", "EUR"].map((value) => ({ type: "text", value })) }] };
  rejectMixed(await settled(broad, await json(await broad.write("POST", pivots, knownCurrencies), 202)));
  const mixed = await save(broad, "RF52 mixed currencies", knownCurrencies);
  rejectMixed(await settled(returningBroad, await json(await returningBroad.write("POST", `${reports}/${mixed.id}/refresh`), 202)));

  const edgeSQL = (code) => ({ rows: ["BINARY customer_label", "customer_number"], columns: ["product_line_key"],
    measures: ["SUM(line_amount)", "AVG(line_amount)", "COUNT(DISTINCT customer_number)", "COUNT(*)"],
    source: `${edgeSource} WHERE BINARY currency_code = '${code}'` });
  const usdPivot = { ...edgePivot, filters: [currency("USD")] };
  const usd = await run(broad, usdPivot);
  const usdBefore = reconcile(usd, edgeSQL("USD"), edgePivot.measures, "USD");
  assert.deepEqual(usd.rows.map(({ members }) => [members[0].label, members[1].memberId]).sort(),
    [["Twin Outfitters", "124"], ["Twin Outfitters", "141"]]);
  const missingKey = usd.columns.findIndex(({ members }) => members[0].memberId === null);
  assert.ok(missingKey >= 0);
  assert.deepEqual(usd.cells.find(({ column }) => column === missingKey)?.values.slice(0, 2), [null, null]);
  assert.ok(usd.cells.length < usd.rows.length * usd.columns.length);
  assert.equal(reconcile(await run(broad, { ...edgePivot, filters: [currency("EUR")] }), edgeSQL("EUR"),
    edgePivot.measures, "EUR")[0].value, "24.00");
  const edgeReport = await save(broad, "RF52 USD edge cases", usdPivot);
  sql(`UPDATE ${edgeSource} SET line_amount = line_amount + 0.05 WHERE line_id = 3`);
  const usdAfter = reconcile(await refresh(returningBroad, edgeReport), edgeSQL("USD"), edgePivot.measures, "USD");
  assert.deepEqual([usdBefore[0].value, usdAfter[0].value], ["30.00", "30.05"]);
  console.log("RF52 matched all prefix groups and refreshed reports, rejected mixed currencies on Run and Refresh, and verified NULLs, missing keys, duplicate labels, and sparse intersections.");
}
