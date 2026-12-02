//
//  check-aggregations.mjs
//  RowFrame
//
//  Copyright (c) 2026 Jerry Hale.
//
//  This file is part of RowFrame and is licensed under the GNU Affero
//  General Public License, version 3 only. See LICENSE for the full text.
//
//  SPDX-License-Identifier: AGPL-3.0-only
//

// Compare grouped measures, shares, and refreshed report totals with independent SQL results.

import assert from "node:assert/strict";
import { savedDefinition } from "./report-fixture.mjs";
import { execFileSync } from "node:child_process";
import { existsSync, rmSync } from "node:fs";
import { join } from "node:path";
import { setTimeout as pause } from "node:timers/promises";
import { app, FixtureBrowser, signIn } from "../Identity/fixture-browser.mjs";
import { compareHierarchy } from "./check-pivot-hierarchy.mjs";

const adminCnf = process.env.ROWFRAME_MYSQL_TEST_ADMIN_CNF;
const profileDir = process.env.ROWFRAME_MYSQL_PROFILE_DIR;
assert.ok(adminCnf && profileDir, "Use the disposable workspace workflow fixture.");
const workspace = "fixture-test";
const profileFile = join(profileDir, workspace + ".json");
const publicationDirectory = join(profileDir, "datasets");
assert.ok(!existsSync(profileFile) && !existsSync(publicationDirectory));
const savedIds = [];
const pivots = "/api/v1/pivots";
const reports = "/api/v1/reports";
const catalogs = "/api/v1/datasets";
const connection = `/api/v1/workspaces/${workspace}/connection`;
const encode = (name) => Buffer.from(name).toString("base64url");
const field = (name) => "field." + encode(name);
const measure = (kind, operand) => kind + "." + encode(operand);
const source = `source.${encode("rowframe_metrics")}.${encode("samples")}`;
const curated = source.replace(/^source\./, "curated.");
const publication = `/api/v1/workspaces/${workspace}/dataset-definitions/${source}`;

function sql(query) {
  const output = execFileSync(process.env.MYSQL_BIN ?? "mysql", [
    `--defaults-file=${adminCnf}`, "--batch", "--skip-column-names", "--execute", "SET SESSION div_precision_increment=4; " + query,
  ], { encoding: "utf8", timeout: 5000 }).replace(/\n$/, "");
  return output ? output.split("\n").map((row) => row.split("\t")) : [];
}

async function session(account, workspace) {
  const browser = new FixtureBrowser();
  await signIn(browser, account, workspace);
  const { csrfToken } = await (await browser.request("/api/v1/session")).json();
  const write = (method, path, body, revision) => browser.request(path, {
    method, headers: { Origin: app, "X-CSRF-Token": csrfToken, "Content-Type": "application/json",
      ...(revision ? { "If-Match": `"${revision}"` } : {}) },
    body: body === undefined ? undefined : JSON.stringify(body),
  });
  return { get: (path) => browser.request(path), post: write.bind(null, "POST"), put: write.bind(null, "PUT") };
}

async function json(response, expected, code) {
  const body = await response.json();
  assert.equal(response.status, expected, JSON.stringify(body));
  if (code) assert.equal(body.code, code, JSON.stringify(body));
  return body;
}

function pivot(datasetId, rows, columns, measures, filters = [], inputs = []) {
  return { datasetId, rows, columns, measures, filters, inputs };
}

const display = { memberLabels: "both", measureAxis: "columns", excludeZeros: false };
const currency = (value) => ({ fieldId: field("currency_code"), operator: "equals", value: { type: "text", value } });

async function query(caller, definition, path = pivots) {
  const { queryId } = await json(await caller.post(path, definition), 202);
  for (let attempt = 0; attempt < 60; attempt++) {
    const state = await json(await caller.get(pivots + "/" + queryId), 200);
    if (state.status === "completed" || state.status === "failed") return state;
    await pause(75);
  }
  assert.fail("Pivot did not finish.");
}

async function run(caller, definition, path = pivots) {
  const state = await query(caller, definition, path);
  assert.equal(state.status, "completed", JSON.stringify(state));
  return state.result;
}

async function save(caller, name, definition) {
  const saved = await json(await caller.post(reports, { name, definition: savedDefinition(definition, display) }), 201);
  savedIds.push(saved.id);
  return saved;
}

function compareGroups(result, table, rowColumn, columnColumn, expressions, where = "TRUE") {
  const expected = [[rowColumn, columnColumn], [rowColumn, null], [null, columnColumn], [null, null]]
    .flatMap(([row, column]) => {
      const group = [row, column].filter(Boolean).join(", ");
      return sql(`SELECT ${group ? "SQL_BIG_RESULT " : ""}${row ?? "NULL"}, ${column ?? "NULL"}, ${expressions.join(", ")}
        FROM ${table} WHERE ${where} ${group ? "GROUP BY " + group : ""}`);
    });
  // The discovered text dimensions use encoded IDs. Fixtures using the order view have numeric member IDs.
  const key = (axis, index) => {
    if (index === undefined) return "NULL";
    const member = axis[index].members[0];
    return member.memberId.startsWith("text.") ? member.label : member.memberId;
  };
  const observed = [...result.cells, ...result.totals].map(({ row, column, values }) =>
    [key(result.rows, row), key(result.columns, column), ...values.map((value) => value?.value ?? "NULL")]);
  assert.deepEqual(observed.sort(), expected.sort());
}

const lineMetrics = ["sum-line-amount", "row-count", "min-line-amount", "max-line-amount", "average-line-amount", "distinct-count-customer"];
const lineSQL = ["SUM(line_amount)", "COUNT(*)", "MIN(line_amount)", "MAX(line_amount)", "AVG(line_amount)",
  "COUNT(DISTINCT customer_number)"];
const moneyKinds = ["sum", "min", "max", "average"];
const rawMoney = moneyKinds.map((kind) => measure(kind, "line_amount"));
const readings = [...rawMoney, "row-count", measure("distinctCount", "customer_id"), measure("min", "units"), measure("max", "units"),
  measure("average", "units"), measure("sum", "wide_value"), measure("average", "wide_value"),
  measure("sum", "wide_fraction"), measure("average", "wide_fraction")];
const readingSQL = ["SUM(line_amount)", "MIN(line_amount)", "MAX(line_amount)", "AVG(line_amount)",
  "COUNT(*)", "COUNT(DISTINCT customer_id)", "MIN(units)", "MAX(units)", "AVG(units)", "SUM(wide_value)", "AVG(wide_value)",
  "SUM(wide_fraction)", "AVG(wide_fraction)"];
const fixture = "rowframe_metrics.samples";

async function checkSalesCurrency(analyst) {
  const dataset = `source.${encode("rowframe_metrics")}.${encode("sales_currency")}`;
  const sales = ["gross_sales", "net_sales"].map((column) => measure("sum", column));
  const units = measure("sum", "unit_sales");
  const definition = pivot(dataset, [], [field("currency_code")], [...sales, units]);

  const mixed = await query(analyst, definition);
  assert.equal(mixed.error?.code, "currency_scope_required", JSON.stringify(mixed));
  assert.equal(mixed.result, undefined);

  const catalog = await json(await analyst.get(catalogs + "/" + dataset), 200);
  for (const id of sales) {
    const option = catalog.measures.find((item) => item.id === id);
    assert.equal(option?.format, "currency");
    assert.equal(option.currencyFieldId, field("currency_code"));
  }
  const counts = await run(analyst, pivot(dataset, [], [], [units]));
  assert.equal(counts.measures[0].format, "decimal");
  assert.equal(counts.cells[0].values[0].value, "6");

  const scoped = await run(analyst, { ...definition, columns: [], filters: [currency("USD")] });
  const [expected] = sql("SELECT SUM(gross_sales), SUM(net_sales), SUM(unit_sales) " +
    "FROM rowframe_metrics.sales_currency WHERE BINARY currency_code = 'USD'");
  assert.deepEqual(scoped.cells[0].values.map(({ value }) => value), expected);
  assert.deepEqual(scoped.measures.slice(0, 2).map(({ currencyCode }) => currencyCode), ["USD", "USD"]);

  const saved = await save(analyst, "Sales by currency", definition);
  const refreshed = await query(analyst, undefined, reports + "/" + saved.id + "/refresh");
  assert.equal(refreshed.error?.code, "currency_scope_required", JSON.stringify(refreshed));
  assert.equal(refreshed.result, undefined);
  console.log("Verified gross and net sales reject mixed currencies on Run and refresh, and matched USD totals to MySQL.");
}

async function checkAverageTies(analyst) {
  const dataset = `source.${encode("rowframe_metrics")}.${encode("average_ties")}`;
  const definition = pivot(dataset, [field("polarity")], [], [measure("average", "reading"), "row-count"]);
  const result = await run(analyst, definition);
  compareHierarchy(result, {
    rows: ["BINARY polarity"], columns: [], measures: ["AVG(reading)", "COUNT(*)"],
    source: "rowframe_metrics.average_ties", sql: (statement) => sql(statement).map(([line]) => line),
  });
  assert.deepEqual(result.cells.map(({ row, values }) => [result.rows[row].members[0].label, ...values.map(({ value }) => value)]),
    [["Negative", "-0.000313", "33"], ["Positive", "0.000313", "33"]]);
  assert.deepEqual(result.totals[0].values, [{ type: "decimal", value: "0.000000" }, { type: "integer", value: "66" }]);
}

async function checkHierarchyBudgets(analyst) {
  const source = `source.${encode("rowframe_metrics")}.${encode("hierarchy_budget")}`;
  const columns = [field("column_parent"), field("column_leaf")];
  const rows = [field("row_parent"), field("row_leaf")];
  const integer = (column, operator, value) => ({ fieldId: field(column), operator, value: { type: "integer", value } });
  const sample = (value) => [integer("sample_case", "equals", value)];
  const noExtra = (value) => [...sample(value), integer("row_parent", "equals", "0")];
  function assertBudget(error, resource, limit, minimum, fieldId, phase = "result") {
    assert.equal(error?.code, "result_too_large", JSON.stringify(error));
    assert.deepEqual(error.budget, { resource, phase, limit, minimum, ...(fieldId ? { fieldId } : {}) });
  }
  async function over(definition, path, resource, limit, minimum, fieldId) {
    const failure = await query(analyst, definition, path);
    assert.equal(failure.status, "failed");
    assertBudget(failure.error, resource, limit, minimum, fieldId);
    assert.equal(failure.result, undefined);
  }
  const sparse = await run(analyst, pivot(source, rows, columns, ["row-count"], sample("1")));
  assert.equal(sparse.cells.length, 36);
  assert.equal(sparse.hierarchy.rowPaths.length, 73);
  assert.equal(sparse.hierarchy.columnPaths.length, 73);
  assert.equal(sparse.cells.length + sparse.totals.length + sparse.hierarchy.subtotals.length, 289);
  const logical = await query(analyst, pivot(source, rows, columns, ["row-count", measure("sum", "row_leaf")], sample("1")));
  assert.equal(logical.error?.code, "result_too_large", JSON.stringify(logical));
  assert.equal(logical.result, undefined);

  const flat = await run(analyst, pivot(source, rows.slice(1), columns.slice(1), ["row-count"], sample("2")));
  assert.equal(flat.cells.length + flat.totals.length, 441);
  assert.equal(flat.hierarchy, undefined);
  const groups = await query(analyst, pivot(source, rows, columns, ["row-count"], sample("2")));
  assert.equal(groups.error?.code, "result_too_large", JSON.stringify(groups));
  assert.equal(groups.result, undefined);

  const groupPivot = pivot(source, rows.slice(1), columns.slice(1), ["row-count"], sample("3"));
  const atGroups = await run(analyst, { ...groupPivot, filters: noExtra("3") });
  assert.equal(atGroups.cells.length, 455);
  assert.equal(atGroups.cells.length + atGroups.totals.length, 500);
  await over(groupPivot, pivots, "groups", 500, 501);

  for (const [axis, resource, id] of [["rows", "rowPaths", rows[1]], ["columns", "columnPaths", columns[1]]]) {
    const definition = { ...pivot(source, [], [], ["row-count"], sample("4")), [axis]: [id] };
    const atPaths = await run(analyst, { ...definition, filters: noExtra("4") });
    assert.equal(atPaths[axis].length, 99);
    assert.equal(atPaths.totals.at(-1).values[0].value, "99");
    await over(definition, pivots, resource, 100, 101, id);
  }

  const atCells = await run(analyst, pivot(source, rows.slice(1), columns.slice(1), ["row-count"], noExtra("4")));
  assert.equal(atCells.cells.length, 99);
  assert.equal((atCells.rows.length + 1) * (atCells.columns.length + 1) * atCells.measures.length, 10_000);

  const table = "rowframe_metrics.wide_budget";
  const measures = Array.from({ length: 44 }, (_, index) => `row_leaf + ${index} AS metric_${index}`);
  sql(`CREATE OR REPLACE SQL SECURITY DEFINER VIEW ${table} AS
    SELECT row_leaf, ${measures.join(", ")} FROM rowframe_metrics.hierarchy_budget WHERE sample_case = 4;
    GRANT SELECT, SHOW VIEW ON ${table} TO 'rowframe_query'@'127.0.0.1'`);
  const wide = `source.${encode("rowframe_metrics")}.${encode("wide_budget")}`;
  const catalog = await json(await analyst.get(`${catalogs}/${wide}`), 200);
  const wideMeasures = catalog.measures.slice(0, 137).map(({ id }) => id);
  assert.equal(wideMeasures.length, 137);
  const overCells = pivot(wide, [field("row_leaf")], [], wideMeasures, [integer("row_leaf", "lessThanOrEqual", "72")]);
  await over(overCells, pivots, "logicalCells", 10_000, 10_001);

  const dimensions = catalog.fields.map(({ id }) => id);
  const excessLayout = pivot(wide, dimensions.slice(0, 22), dimensions.slice(22, 43), ["row-count"]);
  const planned = await json(await analyst.post(pivots, excessLayout), 422);
  assertBudget(planned, "groups", 500, 506, undefined, "plan");
  const plannedReport = await save(analyst, "Over-budget layout", excessLayout);
  assert.equal((await json(await analyst.get(`${reports}/${plannedReport.id}`), 200)).repairIssues, undefined);
  assertBudget(await json(await analyst.post(`${reports}/${plannedReport.id}/refresh`), 422), "groups", 500, 506, undefined, "plan");

  const changing = pivot(source, [], [columns[1]], ["row-count"], sample("4"));
  sql("DELETE FROM rowframe_metrics.hierarchy_budget WHERE sample_case=4 AND row_parent=1");
  const saved = await save(analyst, "Growing column groups", changing);
  const refresh = `${reports}/${saved.id}/refresh`;
  assert.equal((await run(analyst, undefined, refresh)).columns.length, 99);
  sql("INSERT INTO rowframe_metrics.hierarchy_budget VALUES (4, 1, 100, 0, 100)");
  await over(undefined, refresh, "columnPaths", 100, 101, columns[1]);
  const narrowed = { ...changing, filters: noExtra("4") };
  const update = await analyst.put(`${reports}/${saved.id}`, { name: saved.name, definition: savedDefinition(narrowed, display) }, saved.updatedAt);
  assert.equal((await json(update, 200)).id, saved.id);
  assert.equal((await run(analyst, undefined, refresh)).columns.length, 99);
  console.log("Verified exact group, row-path, column-path, and cell limits, structured preflight, and recovery of the same saved report.");

  sql(`CREATE OR REPLACE SQL SECURITY DEFINER VIEW rowframe_metrics.slow_budget AS
    SELECT IF(SLEEP(4) = 0, row_leaf, -1) AS paced_key FROM rowframe_metrics.hierarchy_budget WHERE sample_case=4 AND row_leaf=1;
    GRANT SELECT, SHOW VIEW ON rowframe_metrics.slow_budget TO 'rowframe_query'@'127.0.0.1'`);
  const slow = `source.${encode("rowframe_metrics")}.${encode("slow_budget")}`;
  const began = performance.now();
  const timeout = await query(analyst, pivot(slow, [field("paced_key")], [], ["row-count"]));
  assert.equal(timeout.error?.code, "query_timeout", JSON.stringify(timeout));
  assert.equal(timeout.result, undefined);
  const elapsed = performance.now() - began;
  assert.ok(elapsed >= 1_800 && elapsed < 4_000, `MySQL statement timeout took ${Math.round(elapsed)} ms`);
  console.log("Verified the MySQL statement deadline during execution.");
}

async function checkWeightedRatios(analyst, operator) {
  const source = `source.${encode("rowframe_metrics")}.${encode("ratio_samples")}`;
  const curated = source.replace(/^source\./, "curated.");
  const publication = `/api/v1/workspaces/${workspace}/dataset-definitions/${source}`;
  const ratio = (key, numerator, denominator, format, scale) => ({
    measureId: "ratio." + key, label: key, format, decimalScale: scale, unit: format === "percentage" ? "%" : "per visit",
    weightedRatio: {
      numeratorFieldId: field(numerator), denominatorFieldId: field(denominator),
      eligibleRows: "pairedNonNull", rounding: "halfAwayFromZero", zeroDenominator: "null",
    },
  });
  const conversion = ratio("conversion", "activations", "visits", "percentage", 4);
  const precision = ratio("precise", "precision_top", "precision_bottom", "rate", 30);
  const rounded = ratio("whole", "precision_top", "precision_bottom", "rate", 0);
  const distinct = { measureId: measure("distinctCount", "channel"), label: "Channels", unit: "channels" };
  const definition = { label: "Activation ratios", grain: "One row per sample", fields: [], inputs: [],
    measures: [conversion, precision, rounded, { measureId: "row-count", label: "Rows", unit: "rows" }, distinct] };
  for (const denominator of ["wide_value", "region"]) {
    const invalid = ratio("invalid", "activations", denominator, "percentage", 4);
    await json(await operator.put(publication, { definition: { ...definition, measures: [invalid] } }),
      422, "invalid_dataset_definition");
  }
  await json(await analyst.put(publication, { definition }), 403);
  const record = await json(await operator.put(publication, { definition }), 200);
  assert.deepEqual((await json(await operator.get(publication), 200)).published, record);
  const dataset = await json(await analyst.get(catalogs + "/" + curated), 200);
  assert.deepEqual(dataset.measures[0].weightedRatio, conversion.weightedRatio);
  assert.equal(dataset.measures[0].aggregation, "weightedRatio");
  assert.deepEqual(dataset.measures[0].validRollups, ["rowTotal", "columnTotal", "grandTotal"]);

  const report = pivot(curated, [field("region")], [field("channel")], [conversion.measureId, "row-count"]);
  const saved = await save(analyst, "Activation ratios", report);
  const runResult = await run(analyst, report);
  const refreshed = await run(analyst, undefined, reports + "/" + saved.id + "/refresh");
  assert.deepEqual(refreshed, runResult);
  assert.deepEqual(runResult.measures[0], {
    id: conversion.measureId, label: conversion.label, valueType: "decimal", format: "percentage", unit: "%", decimalScale: 4,
  });

  const eligible = "activations IS NOT NULL AND visits IS NOT NULL";
  const sqlRatio = `ROUND(SUM(CASE WHEN ${eligible} THEN activations END) /
    NULLIF(SUM(CASE WHEN ${eligible} THEN visits END), 0), 4)`;
  compareGroups(runResult, "rowframe_metrics.ratio_samples", "region", "channel", [sqlRatio, "COUNT(*)"]);
  const detail = (region, channel) => runResult.cells.find(({ row, column }) =>
    runResult.rows[row].members[0].label === region && runResult.columns[column].members[0].label === channel).values[0];
  assert.equal(detail("North", "Direct").value, "0.5000");
  assert.equal(detail("North", "Partner").value, "0.1000");
  assert.equal(detail("East", "Direct").value, "0.0313");
  assert.equal(detail("West", "Direct").value, "-0.0313");
  assert.equal(detail("South", "Direct"), null);
  assert.equal(detail("South", "Retail"), null);
  assert.equal(runResult.totals.at(-1).values[0].value, "0.1111");

  const nestedPivot = pivot(curated, [field("region"), field("id")], [field("channel"), field("visits")],
    [conversion.measureId, distinct.measureId, "row-count"], [{ fieldId: field("id"), operator: "lessThan",
      value: { type: "integer", value: "9" } }]);
  const nested = await run(analyst, nestedPivot);
  compareHierarchy(nested, {
    rows: ["BINARY region", "id"], columns: ["BINARY channel", "visits"],
    measures: [sqlRatio, "COUNT(DISTINCT BINARY channel)", "COUNT(*)"], source: "rowframe_metrics.ratio_samples WHERE id < 9",
    sql: (statement) => sql(statement).map(([line]) => line),
  });
  const north = nested.hierarchy.rowPaths.find(({ level, members }) => level === 1 && members[0].label === "North");
  const northSort = nested.hierarchy.subtotals.find(({ rowKey, columnLevel }) => rowKey === north.key && columnLevel === 0);
  assert.deepEqual(northSort.values.map(({ value }) => value), ["0.1087", "2", "4"]);
  assert.deepEqual(nested.hierarchy.measureRollups, Array.from({ length: 3 }, () => ["rowTotal", "columnTotal", "grandTotal"]));
  const transposed = await run(analyst, { ...nestedPivot, rows: nestedPivot.columns, columns: nestedPivot.rows });
  assert.deepEqual(transposed.hierarchy.columnPaths.map(({ key }) => key).sort(), nested.hierarchy.rowPaths.map(({ key }) => key).sort());
  assert.deepEqual(transposed.hierarchy.rowPaths.map(({ key }) => key).sort(), nested.hierarchy.columnPaths.map(({ key }) => key).sort());

  const byID = (id) => [{ fieldId: field("id"), operator: "equals", value: { type: "integer", value: id } }];
  const wide = await run(analyst, pivot(curated, [], [], [precision.measureId], byID("1")));
  assert.equal(wide.measures[0].format, "rate");
  assert.equal(wide.cells[0].values[0].value, "36028797018963968.5625" + "0".repeat(26));
  const wideTotals = await run(analyst, pivot(curated, report.rows, report.columns, [precision.measureId], [
    { fieldId: field("id"), operator: "greaterThanOrEqual", value: { type: "integer", value: "8" } },
  ]));
  const wideRatio = "-" + "9".repeat(35) + "." + "78".repeat(15);
  for (const { values } of [...wideTotals.cells, ...wideTotals.totals]) {
    assert.deepEqual(values, [{ type: "decimal", value: wideRatio }]);
  }
  const nearHalf = await run(analyst, pivot(curated, [], [], [rounded.measureId], byID("2")));
  assert.equal(nearHalf.cells[0].values[0].value, "0");
  const empty = await run(analyst, pivot(curated, [], [], [conversion.measureId, "row-count"], byID("999")));
  assert.deepEqual(empty.cells[0].values, [null, { type: "integer", value: "0" }]);
  const emptyNested = await run(analyst, { ...nestedPivot, filters: byID("999") });
  compareHierarchy(emptyNested, {
    rows: ["BINARY region", "id"], columns: ["BINARY channel", "visits"],
    measures: [sqlRatio, "COUNT(DISTINCT BINARY channel)", "COUNT(*)"], source: "rowframe_metrics.ratio_samples WHERE id = 999",
    sql: (statement) => sql(statement).map(([line]) => line),
  });
  assert.deepEqual(emptyNested.hierarchy.rowPaths.map(({ level }) => level), [0]);
  assert.deepEqual(emptyNested.hierarchy.columnPaths.map(({ level }) => level), [0]);

  sql("REVOKE SELECT ON rowframe_metrics.ratio_samples FROM 'rowframe_query'@'127.0.0.1'; " +
    "GRANT SELECT (id, region, channel, activations, precision_top, precision_bottom) ON rowframe_metrics.ratio_samples " +
    "TO 'rowframe_query'@'127.0.0.1'");
  try {
    const restricted = await json(await analyst.get(catalogs + "/" + source), 200);
    assert.ok(restricted.fields.some(({ id }) => id === field("activations")));
    assert.ok(!restricted.fields.some(({ id }) => id === field("visits")));
    await json(await analyst.post(pivots, report), 422, "dataset_definition_changed");
    await json(await analyst.post(reports + "/" + saved.id + "/refresh"), 422, "dataset_definition_changed");
  } finally {
    sql("REVOKE SELECT (id, region, channel, activations, precision_top, precision_bottom) ON rowframe_metrics.ratio_samples " +
      "FROM 'rowframe_query'@'127.0.0.1'; GRANT SELECT ON rowframe_metrics.ratio_samples TO 'rowframe_query'@'127.0.0.1'");
  }
  console.log("Matched weighted ratios at every grouping level and checked exact rounding, refresh, and both component grants.");
}

async function checkPercentOfTotal(analyst, operator, expectedRevision) {
  const sum = { measureId: rawMoney[0], label: "Line amount", unit: "currency", currencyFieldId: field("currency_code") };
  const count = { measureId: "row-count", label: "Rows", unit: "rows" };
  const percent = (name, baseMeasureId, denominator) => ({
    measureId: `percent.${name}`, label: name, format: "percentage", unit: "%", decimalScale: 4,
    percentOfTotal: { baseMeasureId, denominator },
  });
  const grand = percent("of-grand-total", sum.measureId, "grandTotal");
  const row = percent("of-row-total", sum.measureId, "rowTotal");
  const column = percent("of-column-total", sum.measureId, "columnTotal");
  const countShare = percent("of-rows", count.measureId, "grandTotal");
  const definition = { label: "Percent of totals", grain: "One row per sample", fields: [],
    inputs: [{ fieldId: field("currency_code"), label: "Currency", required: false }],
    measures: [grand, sum, row, column, countShare, count] };
  const nonAdditive = { measureId: rawMoney[3], label: "Average amount", unit: "currency" };
  for (const measures of [
    [grand, count],
    [percent("bad", nonAdditive.measureId, "rowTotal"), nonAdditive],
    [percent("chain", grand.measureId, "grandTotal"), grand, sum],
    [{ ...grand, decimalScale: 31 }, sum],
    [{ ...grand, currencyFieldId: field("currency_code") }, sum],
  ]) {
    await json(await operator.put(publication, { definition: { ...definition, measures }, expectedRevision }), 422, "invalid_dataset_definition");
  }
  await json(await analyst.put(publication, { definition, expectedRevision }), 403);
  const published = await json(await operator.put(publication, { definition, expectedRevision }), 200);
  assert.deepEqual(published.definition.measures, definition.measures);
  const metadata = await json(await analyst.get(catalogs + "/" + curated), 200);
  for (const share of [grand, row, column, countShare]) {
    const measure = metadata.measures.find(({ id }) => id === share.measureId);
    assert.deepEqual(measure.percentOfTotal, share.percentOfTotal);
    assert.equal(measure.aggregation, "percentOfTotal");
  }
  const rowFields = ["region", "customer_id"], columnFields = ["channel", "id"];
  const rows = ["BINARY region", "customer_id"], columns = ["BINARY channel", "id"];
  const measureIds = [grand.measureId, sum.measureId, row.measureId, column.measureId, countShare.measureId];
  const input = (value) => [{ inputId: metadata.inputs[0].id, value: { type: "text", value } }];
  const basePivot = pivot(curated, rowFields.map(field), columnFields.map(field), measureIds, [], input("USD"));
  const quotient = (aggregate, denominator) =>
    `ROUND(CAST(${aggregate} AS DECIMAL(65,20)) / NULLIF(MAX(${denominator}), 0), 4)`;
  function compare(result, where) {
    const partition = (keys) => keys.length ? `PARTITION BY ${keys.join(", ")}` : "";
    compareHierarchy(result, {
      rows, columns,
      measures: [quotient("SUM(line_amount)", "grand_sum"), "SUM(line_amount)",
        quotient("SUM(line_amount)", "row_sum"), quotient("SUM(line_amount)", "column_sum"), quotient("COUNT(*)", "grand_count")],
      source: (r, c) => `(SELECT line_amount, region, customer_id, channel, id,
        SUM(line_amount) OVER () AS grand_sum, COUNT(*) OVER () AS grand_count,
        SUM(line_amount) OVER (${partition(rows.slice(0, r))}) AS row_sum,
        SUM(line_amount) OVER (${partition(columns.slice(0, c))}) AS column_sum
        FROM ${fixture} WHERE ${where}) scoped`,
      sql: (statement) => sql(statement).map(([line]) => line),
    });
  }
  const initial = await run(analyst, basePivot);
  compare(initial, "BINARY currency_code = 'USD'");
  assert.deepEqual(initial.measures[0], {
    id: grand.measureId, label: grand.label, valueType: "decimal", format: "percentage", unit: "%", decimalScale: 4,
  });
  const byId = (result, id) => result.cells.find(({ column }) => result.columns[column].members[1].memberId === id).values;
  assert.deepEqual(byId(initial, "4").map((item) => item?.value ?? null), [null, null, null, null, "0.1667"]);
  assert.deepEqual(byId(initial, "5").map((item) => item?.value ?? null), ["0.0000", "0.00", null, null, "0.1667"]);

  const filtered = { ...basePivot, filters: [{ fieldId: field("id"), operator: "lessThan",
    value: { type: "integer", value: "10" } }] };
  const scope = "BINARY currency_code = 'USD' AND id < 10";
  const filteredResult = await run(analyst, filtered);
  compare(filteredResult, scope);
  assert.equal(byId(filteredResult, "1")[0].value, "0.0667");
  const report = await save(analyst, "Filtered shares", filtered);
  const refresh = `${reports}/${report.id}/refresh`;
  sql(`UPDATE ${fixture} SET line_amount = 2.00 WHERE id = 1`);
  try {
    const result = await run(analyst, undefined, refresh);
    compare(result, scope);
    assert.equal(byId(result, "1")[0].value, "0.1250");
  } finally {
    sql(`UPDATE ${fixture} SET line_amount = 1.00 WHERE id = 1`);
  }
  const empty = await run(analyst, { ...basePivot, inputs: input("JPY") });
  compare(empty, "BINARY currency_code = 'JPY'");
  assert.deepEqual(empty.totals[0].values, Array(measureIds.length).fill(null));
  const noAxes = await run(analyst, { ...basePivot, rows: [], columns: [], measures: [row.measureId, countShare.measureId] });
  assert.deepEqual(noAxes.cells[0].values.map(({ value }) => value), ["1.0000", "1.0000"]);
  const mixed = await query(analyst, { ...basePivot, inputs: [], measures: [grand.measureId] });
  assert.equal(mixed.error?.code, "currency_scope_required");
  console.log("Matched grand, row, and column shares to SQL at every grouping level and after a filtered saved-report refresh.");
}

try {
  const analyst = await session("fixture-analyst", workspace);
  const operator = await session("fixture-test-admin", workspace);
  const restricted = await session("fixture-restricted");
  const { profile } = await json(await operator.get(connection), 200);
  await json(await operator.put(connection, { ...profile, allowedSchemas: ["rowframe_metrics"] }), 200);
  await checkSalesCurrency(analyst);
  await checkHierarchyBudgets(analyst);

  const fixturePivot = pivot("order-details", ["customer"], ["product-line"], lineMetrics);
  const lineResult = await run(analyst, fixturePivot);
  compareGroups(lineResult, "rowframe_fixture.approved_order_details", "customer_number", "product_line_id", lineSQL);
  assert.equal(lineResult.totals.at(-1).values.at(-1).value, "3", "Both Twin Models IDs remain distinct.");
  const permitted = await run(restricted, pivot("order-details", [], [], ["row-count", "distinct-count-customer"]));
  assert.deepEqual(permitted.cells[0].values.map(({ value }) => value), ["4", "2"]);
  await json(await restricted.post(pivots, pivot("order-details", [], [], ["distinct-count-product-line"])), 422, "invalid_pivot");
  await json(await restricted.post(pivots, pivot("order-details", [], [], ["min-line-amount"])), 422, "invalid_pivot");

  const catalog = await json(await analyst.get(catalogs + "/" + source), 200);
  const average = catalog.measures.find(({ id }) => id === measure("average", "line_amount"));
  assert.equal(average.decimalScale, 6);
  assert.equal(average.format, "currency");
  assert.equal(average.currencyFieldId, field("currency_code"));
  assert.deepEqual(average.validRollups, ["rowTotal", "columnTotal", "grandTotal"]);
  assert.ok(!catalog.measures.some(({ id }) => id === measure("min", "region")));

  const usd = pivot(source, [field("region")], [field("channel")], readings, [currency("USD")]);
  const usdResult = await run(analyst, usd);
  assert.deepEqual(usdResult.measures.slice(0, 4).map(({ unit, currencyCode }) => [unit, currencyCode]),
    Array.from({ length: 4 }, () => ["USD", "USD"]));
  assert.equal(usdResult.measures.at(-3).decimalScale, 4);
  assert.equal(usdResult.measures.at(-1).decimalScale, 6);
  assert.equal(usdResult.measures[7].valueType, "integer");
  compareGroups(usdResult, fixture, "region", "channel", readingSQL, "BINARY currency_code = 'USD'");
  const grandValues = usdResult.totals.at(-1).values;
  assert.equal(grandValues[6].value, "-9223372036854775808");
  assert.deepEqual(grandValues.slice(-4).map(({ value }) => value), [
    "1" + "9".repeat(64) + "8", "9".repeat(65) + ".0000",
    "-1" + "9".repeat(63) + ".56", "-" + "9".repeat(63) + ".780000",
  ]);

  const nestedUSD = await run(analyst, { ...usd, rows: [...usd.rows, field("customer_id")], columns: [...usd.columns, field("id")] });
  compareHierarchy(nestedUSD, {
    rows: ["BINARY region", "customer_id"], columns: ["BINARY channel", "id"], measures: readingSQL,
    source: `${fixture} WHERE BINARY currency_code = 'USD'`, sql: (statement) => sql(statement).map(([line]) => line),
  });
  const northRow = nestedUSD.rows.findIndex(({ members }) => members[0].label === "North");
  const southColumn = nestedUSD.columns.findIndex(({ members }) => members[1].memberId === "4");
  assert.ok(northRow >= 0 && southColumn >= 0);
  assert.ok(!nestedUSD.cells.some(({ row, column }) => row === northRow && column === southColumn));
  const detail = (region, channel) => usdResult.cells.find(({ row, column }) =>
    usdResult.rows[row].members[0].label === region && usdResult.columns[column].members[0].label === channel);
  assert.deepEqual(detail("South", "Direct").values.slice(0, 5), [null, null, null, null, { type: "integer", value: "1" }]);
  assert.deepEqual(detail("South", "Partner").values.slice(0, 6), [
    ...["0.00", "0.00", "0.00", "0.000000"].map((value) => ({ type: "decimal", value })),
    { type: "integer", value: "1" }, { type: "integer", value: "0" },
  ]);

  for (const id of rawMoney) {
    const mixed = await query(analyst, pivot(source, [field("region")], [field("currency_code")], [id], [{
      fieldId: field("currency_code"), operator: "oneOf", values: ["USD", "EUR"].map((value) => ({ type: "text", value })),
    }]));
    assert.equal(mixed.error?.code, "currency_scope_required", JSON.stringify(mixed));
    assert.equal(mixed.result, undefined);
  }
  const malformed = await query(analyst, pivot(source, [], [], [rawMoney[0]], [currency("usd")]));
  assert.equal(malformed.error?.code, "currency_scope_required");
  const missing = await query(analyst, pivot(source, [], [], [rawMoney[0]], [{
    fieldId: field("id"), operator: "equals", value: { type: "integer", value: "8" },
  }]));
  assert.equal(missing.error?.code, "currency_scope_required");

  const counts = await run(analyst, pivot(source, [], [], ["row-count", measure("distinctCount", "customer_id"), measure("sum", "units")]));
  assert.deepEqual(counts.cells[0].values.map(({ value }) => value), ["10", "3", "-9223372036854775798"]);
  const trimmed = await run(analyst, pivot(source, [field("region")], [field("channel")], readings, [currency("JPY")]));
  assert.deepEqual(trimmed.cells, []);
  compareGroups(trimmed, fixture, "region", "channel", readingSQL, "currency_code = 'JPY'");
  assert.deepEqual(trimmed.totals[0].values.slice(0, 6), [null, null, null, null,
    { type: "integer", value: "0" }, { type: "integer", value: "0" }]);
  assert.equal(trimmed.measures[0].currencyCode, undefined);

  const limited = `source.${encode("rowframe_metrics")}.${encode("column_scope")}`;
  const limitedCatalog = await json(await analyst.get(catalogs + "/" + limited), 200);
  assert.ok(limitedCatalog.measures.find(({ id }) => id === measure("sum", "amount")).requiresCurrencyPolicy);
  await json(await analyst.post(pivots, pivot(limited, [], [], [measure("sum", "amount")])), 422, "currency_policy_required");

  const normalized = moneyKinds.map((kind) => measure(kind, "normalized_amount"));
  const moneyRate = {
    measureId: "ratio.money-per-unit", label: "Money per unit", unit: "per unit", format: "rate", decimalScale: 4,
    weightedRatio: {
      numeratorFieldId: field("line_amount"), denominatorFieldId: field("units"), eligibleRows: "pairedNonNull",
      rounding: "halfAwayFromZero", zeroDenominator: "null",
    },
  };
  const definition = {
    label: "Normalized USD samples", grain: "One row per sample", fields: [], inputs: [],
    measures: [...normalized.map((id) => ({ measureId: id, label: id.split(".")[0], unit: "USD", normalizedCurrency: "USD" })),
      moneyRate],
  };
  await json(await operator.put(publication, {
    definition: { ...definition, measures: [{ ...definition.measures[0], currencyFieldId: field("currency_code") }] },
  }), 422, "invalid_dataset_definition");
  await json(await operator.put(publication, {
    definition: { ...definition, measures: [{ measureId: measure("sum", "units"), label: "Price", unit: "USD" }] },
  }), 422, "currency_policy_required");
  await json(await operator.put(publication, {
    definition: { ...definition, measures: [{ ...moneyRate, format: "percentage", unit: "%" }] },
  }), 422, "invalid_dataset_definition");
  const record = await json(await operator.put(publication, { definition }), 200);
  assert.deepEqual((await json(await operator.get(publication), 200)).published, record);

  const normalizedSQL = ["SUM(normalized_amount)", "MIN(normalized_amount)", "MAX(normalized_amount)", "AVG(normalized_amount)"];
  const normalizedPivot = pivot(curated, [field("region")], [field("channel")], normalized);
  const saved = await save(analyst, "Normalized amounts", normalizedPivot);
  assert.deepEqual(await json(await analyst.get(reports + "/" + saved.id), 200), saved);
  for (const outcome of [await run(analyst, normalizedPivot), await run(analyst, undefined, reports + "/" + saved.id + "/refresh")]) {
    assert.ok(outcome.measures.every(({ currencyCode, format }) => currencyCode === "USD" && format === "currency"));
    compareGroups(outcome, fixture, "region", "channel", normalizedSQL);
  }
  const mixedRate = await query(analyst, pivot(curated, [], [], [moneyRate.measureId]));
  assert.equal(mixedRate.error?.code, "currency_scope_required");
  const singleCurrencyRate = await run(analyst, pivot(curated, [], [], [moneyRate.measureId], [{
    fieldId: field("id"), operator: "equals", value: { type: "integer", value: "1" },
  }]));
  assert.equal(singleCurrencyRate.cells[0].values[0].value, "-0.2000");

  const withInput = {
    ...definition,
    inputs: [{ fieldId: field("currency_code"), label: "Original currency", required: true }],
    measures: rawMoney.map((id) => ({ measureId: id, label: id.split(".")[0], unit: "currency", currencyFieldId: field("currency_code") })),
  };
  const inputRecord = await json(await operator.put(publication, { expectedRevision: record.revision, definition: withInput }), 200);
  const metadata = await json(await analyst.get(catalogs + "/" + curated), 200);
  const inputPivot = pivot(curated, [], [], rawMoney, [], [{ inputId: metadata.inputs[0].id, value: { type: "text", value: "JPY" } }]);
  const empty = await run(analyst, inputPivot);
  assert.deepEqual(empty.cells[0].values, [null, null, null, null]);
  assert.equal(empty.measures[0].currencyCode, undefined);

  await checkAverageTies(analyst);
  console.log("Matched exact aggregates at all grouping levels, including full-width sums, signed average ties, sparse cells, and currency scope.");
  await checkWeightedRatios(analyst, operator);
  await checkPercentOfTotal(analyst, operator, inputRecord.revision);
} finally {
  if (savedIds.length) sql(`DELETE FROM rowframe_reports.saved_reports WHERE id IN (${savedIds.map((id) => `'${id}'`).join(", ")})`);
  rmSync(profileFile, { force: true });
  rmSync(publicationDirectory, { recursive: true, force: true });
}
