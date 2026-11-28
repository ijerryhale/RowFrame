import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { existsSync, rmSync } from "node:fs";
import { join } from "node:path";
import { setTimeout as pause } from "node:timers/promises";
import { app, FixtureBrowser, signIn } from "../Identity/fixture-browser.mjs";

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
  const write = (method, path, body) => browser.request(path, {
    method, headers: { Origin: app, "X-CSRF-Token": csrfToken, "Content-Type": "application/json" },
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
  const saved = await json(await caller.post(reports, { name, definition: { formatVersion: 1, pivot: definition, display } }), 201);
  savedIds.push(saved.id);
  return saved;
}

function compareGroups(result, table, rowColumn, columnColumn, expressions, where = "TRUE") {
  const expected = [[rowColumn, columnColumn], [rowColumn, null], [null, columnColumn], [null, null]]
    .flatMap(([row, column]) => {
      const group = [row, column].filter(Boolean).join(", ");
      return sql(`SELECT ${row ?? "NULL"}, ${column ?? "NULL"}, ${expressions.join(", ")}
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

const lineMetrics = ["sum-line-amount", "row-count", "min-line-amount", "max-line-amount", "average-line-amount", "distinct-count-region"];
const lineSQL = ["SUM(line_amount)", "COUNT(*)", "MIN(line_amount)", "MAX(line_amount)", "AVG(line_amount)",
  "COUNT(DISTINCT region_id)"];
const moneyKinds = ["sum", "min", "max", "average"];
const rawMoney = moneyKinds.map((kind) => measure(kind, "line_amount"));
const readings = [...rawMoney, "row-count", measure("distinctCount", "customer_id"), measure("min", "units"), measure("max", "units"),
  measure("average", "units"), measure("average", "wide_value")];
const readingSQL = ["SUM(line_amount)", "MIN(line_amount)", "MAX(line_amount)", "AVG(line_amount)",
  "COUNT(*)", "COUNT(DISTINCT customer_id)", "MIN(units)", "MAX(units)", "AVG(units)", "AVG(wide_value)"];
const fixture = "rowframe_metrics.samples";

try {
  const analyst = await session("fixture-analyst", workspace);
  const operator = await session("fixture-test-admin", workspace);
  const restricted = await session("fixture-restricted");
  const { profile } = await json(await operator.get(connection), 200);
  await json(await operator.put(connection, { ...profile, allowedSchemas: ["rowframe_metrics"] }), 200);

  const fixturePivot = pivot("order-lines", ["region"], ["channel"], lineMetrics);
  const lineResult = await run(analyst, fixturePivot);
  compareGroups(lineResult, "rowframe_fixture.approved_order_lines", "region_id", "channel_id", lineSQL);
  assert.equal(lineResult.totals.at(-1).values.at(-1).value, "3", "Both West IDs remain distinct.");
  const permitted = await run(restricted, pivot("order-lines", [], [], ["row-count", "distinct-count-region"]));
  assert.deepEqual(permitted.cells[0].values.map(({ value }) => value), ["4", "2"]);
  await json(await restricted.post(pivots, pivot("order-lines", [], [], ["distinct-count-channel"])), 422, "invalid_pivot");
  await json(await restricted.post(pivots, pivot("order-lines", [], [], ["min-line-amount"])), 422, "invalid_pivot");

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
  assert.equal(usdResult.measures.at(-1).decimalScale, 4);
  assert.equal(usdResult.measures[7].valueType, "integer");
  compareGroups(usdResult, fixture, "region", "channel", readingSQL, "BINARY currency_code = 'USD'");
  assert.equal(usdResult.totals.at(-1).values[6].value, "-9223372036854775808");
  assert.equal(usdResult.totals.at(-1).values.at(-1).value, "9".repeat(65) + ".0000");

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
  assert.equal(trimmed.measures[0].currencyCode, undefined);

  const limited = `source.${encode("rowframe_metrics")}.${encode("column_scope")}`;
  const limitedCatalog = await json(await analyst.get(catalogs + "/" + limited), 200);
  assert.ok(limitedCatalog.measures.find(({ id }) => id === measure("sum", "amount")).requiresCurrencyPolicy);
  await json(await analyst.post(pivots, pivot(limited, [], [], [measure("sum", "amount")])), 422, "currency_policy_required");

  const normalized = moneyKinds.map((kind) => measure(kind, "normalized_amount"));
  const definition = {
    label: "Normalized USD samples", grain: "One row per sample", fields: [], inputs: [],
    measures: normalized.map((id) => ({ measureId: id, label: id.split(".")[0], unit: "USD", normalizedCurrency: "USD" })),
  };
  await json(await operator.put(publication, {
    definition: { ...definition, measures: [{ ...definition.measures[0], currencyFieldId: field("currency_code") }] },
  }), 422, "invalid_dataset_definition");
  await json(await operator.put(publication, {
    definition: { ...definition, measures: [{ measureId: measure("sum", "units"), label: "Price", unit: "USD" }] },
  }), 422, "currency_policy_required");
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

  const withInput = {
    ...definition,
    inputs: [{ fieldId: field("currency_code"), label: "Original currency", required: true }],
    measures: rawMoney.map((id) => ({ measureId: id, label: id.split(".")[0], unit: "currency", currencyFieldId: field("currency_code") })),
  };
  await json(await operator.put(publication, { expectedRevision: record.revision, definition: withInput }), 200);
  const metadata = await json(await analyst.get(catalogs + "/" + curated), 200);
  const inputPivot = pivot(curated, [], [], rawMoney, [], [{ inputId: metadata.inputs[0].id, value: { type: "text", value: "JPY" } }]);
  const empty = await run(analyst, inputPivot);
  assert.deepEqual(empty.cells[0].values, [null, null, null, null]);
  assert.equal(empty.measures[0].currencyCode, undefined);

  console.log("Matched all measure grouping levels to MySQL and verified currency scope, normalization, and saved-report refresh.");
} finally {
  if (savedIds.length) sql(`DELETE FROM rowframe_reports.saved_reports WHERE id IN (${savedIds.map((id) => `'${id}'`).join(", ")})`);
  rmSync(profileFile, { force: true });
  rmSync(publicationDirectory, { recursive: true, force: true });
}
