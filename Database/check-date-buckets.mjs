//
//  check-date-buckets.mjs
//  RowFrame
//
//  Copyright (c) 2026 Jerry Hale.
//
//  This file is part of RowFrame and is licensed under the GNU Affero
//  General Public License, version 3 only. See LICENSE for the full text.
//
//  SPDX-License-Identifier: AGPL-3.0-only
//

// Check calendar and fiscal groupings, including daylight-saving boundaries and saved date selections.

import assert from "node:assert/strict";
import { savedDefinition } from "./report-fixture.mjs";
import { execFileSync } from "node:child_process";
import { existsSync, rmSync } from "node:fs";
import { join } from "node:path";
import { setTimeout as pause } from "node:timers/promises";
import { app, FixtureBrowser, signIn } from "../Identity/fixture-browser.mjs";

const directory = process.env.ROWFRAME_MYSQL_PROFILE_DIR;
const cnf = process.env.ROWFRAME_MYSQL_TEST_ADMIN_CNF;
assert.ok(directory && cnf, "Use the disposable workspace fixture.");
const workspace = "fixture-test";
const profileFile = join(directory, workspace + ".json");
const publicationDirectory = join(directory, "datasets");
assert.ok(!existsSync(profileFile) && !existsSync(publicationDirectory));
const datasets = "/api/v1/datasets";
const reports = "/api/v1/reports";
const pivots = "/api/v1/pivots";
const encode = (value) => Buffer.from(value).toString("base64url");
const source = "source." + encode("rowframe_calendar") + "." + encode("events");
const curated = "curated." + encode("rowframe_calendar") + "." + encode("events");
const limited = "source." + encode("rowframe_calendar") + "." + encode("recent_events");
const connection = "/api/v1/workspaces/" + workspace + "/connection";
const publication = "/api/v1/workspaces/" + workspace + "/dataset-definitions/" + source;
const field = (column) => "field." + encode(column);
const members = (dataset, id) => datasets + "/" + dataset + "/fields/" + id + "/members";
const savings = [];
const zone = "America/New_York";
const fiscalStart = 4;

function sql(statement) {
  return execFileSync(process.env.MYSQL_BIN ?? "mysql", [
    "--defaults-file=" + cnf, "--batch", "--skip-column-names", "--execute",
    "SET SESSION time_zone = '+00:00'; " + statement,
  ], { encoding: "utf8", timeout: 5000 }).trim();
}

async function client(account) {
  const browser = new FixtureBrowser();
  await signIn(browser, account, workspace);
  const { csrfToken } = await (await browser.request("/api/v1/session")).json();
  const write = (method, path, body) => browser.request(path, {
    method, headers: { Origin: app, "X-CSRF-Token": csrfToken, "Content-Type": "application/json" },
    body: body === undefined ? undefined : JSON.stringify(body),
  });
  return { get: (path) => browser.request(path), post: write.bind(null, "POST"), put: write.bind(null, "PUT") };
}

async function json(response, status, code) {
  const body = await response.json();
  assert.equal(response.status, status, JSON.stringify(body));
  if (code) assert.equal(body.code, code, JSON.stringify(body));
  return body;
}

function pivot(datasetId, rows, columns = [], filters = [], inputs = []) {
  return { datasetId, rows, columns, measures: ["row-count"], filters, inputs };
}

async function run(analyst, definition, path = pivots) {
  const { queryId } = await json(await analyst.post(path, definition), 202);
  for (let attempt = 0; attempt < 60; attempt++) {
    const state = await json(await analyst.get(pivots + "/" + queryId), 200);
    if (state.status === "completed") return state.result;
    assert.notEqual(state.status, "failed", JSON.stringify(state));
    await pause(75);
  }
  assert.fail("Pivot did not finish.");
}

function bucket(dataset, sourceColumn, period) {
  const match = dataset.fields.find(({ dateBucket }) => dateBucket?.sourceColumn === sourceColumn && dateBucket.period === period);
  assert.ok(match, sourceColumn + " " + period);
  assert.equal(match.valueType, "member");
  assert.deepEqual(match.allowedPlacements, ["rows", "columns", "filters"]);
  return match;
}

const fixtureDays = [
  ["2024-03-01", "2024-02-29"], ["2024-03-01", "2024-03-01"],
  ["2024-03-10", "2024-03-10"], ["2024-03-10", "2024-03-10"],
  ["2024-04-01", "2024-03-31"], ["2024-04-01", "2024-04-01"],
  ["2024-11-03", "2024-11-03"], ["2024-11-03", "2024-11-03"],
  ["2025-01-01", "2024-12-31"], ["2025-01-01", "2025-01-01"],
  [null, null], [null, "2025-04-01"], ["2023-12-31", null],
];

function expectedPeriod(day, period) {
  if (day === null) return { memberId: null, label: "NULL" };
  const [year, month] = day.split("-").map(Number);
  const monthText = String(month).padStart(2, "0");
  const monthKey = year + "-" + monthText + "-01";
  if (period === "month") return { memberId: monthKey, label: year + "-" + monthText };
  if (period === "year") return { memberId: year + "-01-01", label: String(year) };
  if (period === "quarter") {
    const quarter = Math.ceil(month / 3);
    return { memberId: year + "-" + String(3 * quarter - 2).padStart(2, "0") + "-01", label: year + " Q" + quarter };
  }
  const fiscalYear = month >= fiscalStart ? year + 1 : year;
  const fiscalMonth = month >= fiscalStart ? month - 3 : month + 9;
  if (period === "fiscalYear") return { memberId: (fiscalYear - 1) + "-04-01", label: "FY" + fiscalYear };
  if (period === "fiscalMonth") return { memberId: monthKey, label: "FY" + fiscalYear + " M" + String(fiscalMonth).padStart(2, "0") };
  const quarter = Math.ceil(fiscalMonth / 3);
  const quarterStart = ["04", "07", "10", "01"][quarter - 1];
  return { memberId: year + "-" + quarterStart + "-01", label: "FY" + fiscalYear + " Q" + quarter };
}

function expectedAxis(days, period) {
  const groups = new Map();
  for (const day of days) {
    const member = expectedPeriod(day, period);
    const count = groups.get(member.memberId)?.count ?? 0;
    groups.set(member.memberId, { ...member, count: count + 1 });
  }
  return [...groups.values()].sort((a, b) => (a.memberId ?? "").localeCompare(b.memberId ?? ""));
}

function verifyAxis(result, days, period) {
  const observed = result.rows.map(({ members: [{ memberId, label }] }, row) => ({
    memberId, label, count: Number(result.cells.find((cell) => cell.row === row).values[0].value),
  }));
  assert.deepEqual(observed, expectedAxis(days, period), period);
  assert.equal(result.totals.at(-1).values[0].value, String(days.length));
}

function compareTwoAxisSQL(result) {
  // Use explicit quarter ranges and date formatting as an independent SQL baseline.
  const scope = `
    WITH days AS (
      SELECT DATE(CONVERT_TZ(occurred_at, '+00:00', 'America/New_York')) AS occurred_on, booked_on
      FROM rowframe_calendar.events
    ), quarters AS (
      SELECT DATE '2024-01-01' AS start_day UNION ALL SELECT DATE '2024-04-01'
      UNION ALL SELECT DATE '2024-07-01' UNION ALL SELECT DATE '2024-10-01'
      UNION ALL SELECT DATE '2025-01-01' UNION ALL SELECT DATE '2025-04-01'
    ), bucketed AS (
      SELECT q.start_day AS r, DATE_FORMAT(d.booked_on, '%Y-%m-01') AS c
      FROM days d LEFT JOIN quarters q ON d.occurred_on >= q.start_day
        AND d.occurred_on < q.start_day + INTERVAL 3 MONTH
    )
  `;
  const expected = [[1, 1], [1, 0], [0, 1], [0, 0]].flatMap(([rowLevel, columnLevel]) => {
    const columns = [rowLevel && "r", columnLevel && "c"].filter(Boolean);
    const group = columns.length ? " GROUP BY " + columns.join(", ") : "";
    return sql(scope + "SELECT " + [rowLevel ? "r" : "'rollup'", columnLevel ? "c" : "'rollup'", "COUNT(*)"].join(", ") +
      " FROM bucketed" + group).split("\n");
  });
  const key = (axis, index) => index === undefined ? "rollup" : axis[index].members[0].memberId ?? "NULL";
  const observed = [...result.cells, ...result.totals].map(({ row, column, values }) =>
    [key(result.rows, row), key(result.columns, column), values[0].value].join("\t"));
  assert.deepEqual(observed.sort(), expected.sort());
}

const profileFields = (dataset, fields) => ({
  path: datasets + "/" + dataset + "/field-profile", body: { fieldIds: fields, inputs: [] },
});

try {
  const operator = await client("fixture-test-admin");
  const analyst = await client("fixture-analyst");
  const { profile } = await json(await operator.get(connection), 200);
  await json(await operator.put(connection, { ...profile, allowedSchemas: ["rowframe_calendar"] }), 200);

  const sqlDays = sql("SELECT booked_on, DATE(CONVERT_TZ(occurred_at, '+00:00', 'America/New_York')), " +
    "DATE(occurred_at) FROM rowframe_calendar.events ORDER BY id").split("\n")
    .map((line) => line.split("\t").map((value) => value === "NULL" ? null : value));
  assert.deepEqual(sqlDays.map(([booked, local]) => [booked, local]), fixtureDays);
  assert.equal(sql("SELECT COUNT(DISTINCT CONVERT_TZ(occurred_at, '+00:00', 'America/New_York')) " +
    "FROM rowframe_calendar.events WHERE id IN (7, 8)"), "1", "Repeated fall-back instants share the same local clock time.");
  // The reporting connection must normalize TIMESTAMP retrieval even when MySQL defaults to another zone.
  sql("SET GLOBAL time_zone = '+09:00'");

  const discovered = await json(await analyst.get(datasets + "/" + source), 200);
  assert.equal(discovered.fields.filter(({ dateBucket }) => dateBucket).length, 6);
  assert.ok(discovered.fields.some(({ id, valueType }) => id === field("booked_on") && valueType === "date"));
  assert.ok(!discovered.fields.some(({ dateBucket }) => dateBucket?.sourceColumn === "wall_clock"));
  const utcMonth = bucket(discovered, "occurred_at", "month");
  assert.equal(utcMonth.dateBucket.timeZone, "UTC");
  verifyAxis(await run(analyst, pivot(source, [utcMonth.id])), sqlDays.map((row) => row[2]), "month");
  const limitedMetadata = await json(await analyst.get(datasets + "/" + limited), 200);
  assert.ok(limitedMetadata.fields.some(({ dateBucket }) => dateBucket?.sourceColumn === "booked_on"));
  assert.ok(!limitedMetadata.fields.some(({ dateBucket }) => dateBucket?.sourceColumn === "occurred_at"));
  await json(await analyst.get(members(limited, utcMonth.id)), 404, "field_not_found");

  const definition = {
    label: "Reporting calendar", grain: "One row per event", fields: [],
    measures: [{ measureId: "row-count", label: "Events", unit: "events" }],
    inputs: [{ fieldId: field("id"), label: "Event", required: false },
      { fieldId: field("booked_on"), label: "Booking dates", required: false, kind: "range" }],
    dateBuckets: { calendar: "gregorian", timeZone: zone, fiscalYearStartMonth: fiscalStart },
  };
  for (const dateBuckets of [{ ...definition.dateBuckets, fiscalYearStartMonth: 13 }, { ...definition.dateBuckets, timeZone: "Invalid/Zone" }]) {
    await json(await operator.put(publication, { definition: { ...definition, dateBuckets } }), 422, "invalid_dataset_definition");
  }
  await json(await operator.put(publication, {
    definition: { ...definition, dateBuckets: { ...definition.dateBuckets, timeZone: "Europe/Paris" } },
  }), 422, "bucket_time_zone_unavailable");
  await json(await operator.put(publication, { definition: { ...definition,
    inputs: [{ fieldId: field("id"), label: "Event", required: false, kind: "members" }],
  } }), 422, "invalid_dataset_definition");
  const record = await json(await operator.put(publication, { definition }), 200);
  assert.deepEqual(record.definition, definition);
  const configured = await json(await analyst.get(datasets + "/" + curated), 200);
  for (const [sourceColumn, index] of [["booked_on", 0], ["occurred_at", 1]]) {
    for (const period of ["month", "quarter", "year", "fiscalMonth", "fiscalQuarter", "fiscalYear"]) {
      const dimension = bucket(configured, sourceColumn, period);
      assert.equal(dimension.dateBucket.calendar, "gregorian");
      assert.equal(dimension.dateBucket.timeZone, index === 0 ? undefined : zone);
      assert.equal(dimension.dateBucket.fiscalYearStartMonth, period.startsWith("fiscal") ? fiscalStart : undefined);
      verifyAxis(await run(analyst, pivot(curated, [dimension.id])), fixtureDays.map((row) => row[index]), period);
    }
  }

  const localMonth = bucket(configured, "occurred_at", "month");
  const bookedMonth = bucket(configured, "booked_on", "month");
  const fiscalQuarter = bucket(configured, "occurred_at", "fiscalQuarter");
  assert.equal(bookedMonth.id, bucket(discovered, "booked_on", "month").id);
  assert.notEqual(localMonth.id, utcMonth.id);
  let cursor;
  const memberPage = [];
  do {
    const page = await json(await analyst.post(members(curated, localMonth.id), { inputs: [], limit: 2, cursor }), 200);
    memberPage.push(...page.members);
    cursor = page.nextCursor;
  } while (cursor);
  assert.deepEqual(memberPage, expectedAxis(fixtureDays.map((row) => row[1]), "month").map(({ memberId, label }) => {
    const id = memberId ?? "null";
    return { id, label, value: { type: "member", value: id } };
  }));
  const byLabel = await json(await analyst.get(members(curated, fiscalQuarter.id) + "?q=FY2025%20Q1"), 200);
  assert.deepEqual(byLabel.members, [{ id: "2024-04-01", label: "FY2025 Q1" }]);
  const oneEvent = await json(await analyst.post(members(curated, localMonth.id), { inputs: [{
    inputId: configured.inputs[0].id, value: { type: "integer", value: "1" },
  }] }), 200);
  assert.deepEqual(oneEvent.members.map(({ id }) => id), ["2024-02-01"]);
  const rangeId = configured.inputs.find(({ kind, valueType }) => kind === "range" && valueType === "date").id;
  const lower = { type: "date", value: "2024-03-10" };
  const upper = { type: "date", value: "2024-04-01" };
  const inputs = [{ inputId: rangeId, lower, upper }];
  const dateField = field("booked_on");
  const background = [{ fieldId: field("id"), operator: "greaterThanOrEqual", value: { type: "integer", value: "4" } }];
  const scoped = pivot(curated, [dateField], [], background, inputs);
  const expected = sql("SELECT booked_on, COUNT(*) FROM rowframe_calendar.events WHERE " +
    "booked_on BETWEEN '2024-03-10' AND '2024-04-01' AND id >= 4 GROUP BY booked_on ORDER BY booked_on").split("\n");
  const scopedResult = await run(analyst, scoped);
  assert.deepEqual(scopedResult.cells.map(({ row, values }) => [scopedResult.rows[row].members[0].memberId, values[0].value].join("\t")), expected);
  assert.deepEqual(expected.map((row) => row.split("\t")[0]), [lower.value, upper.value]);
  assert.equal(scopedResult.totals.at(-1).values[0].value, "3");
  assert.deepEqual(await run(analyst, pivot(curated, [dateField], [], [
    ...background, { fieldId: dateField, operator: "between", lower, upper },
  ])), scopedResult);
  const scopedDates = await json(await analyst.post(members(curated, dateField), { inputs }), 200);
  assert.deepEqual(scopedDates.members.map(({ id }) => id), [lower.value, upper.value]);
  const dateReport = await json(await analyst.post(reports, { name: "Typed date range", definition: savedDefinition(scoped) }), 201);
  savings.push(dateReport.id);
  assert.deepEqual((await json(await analyst.get(reports + "/" + dateReport.id), 200)).definition.pivot, scoped);
  assert.deepEqual(await run(analyst, undefined, reports + "/" + dateReport.id + "/refresh"), scopedResult);
  for (const invalid of [
    { inputId: rangeId, lower: upper, upper: lower },
    { inputId: rangeId, lower: { type: "date", value: "2024-02-30" }, upper },
    { inputId: rangeId, lower: { type: "integer", value: "4" }, upper },
    { inputId: rangeId, value: lower },
  ]) {
    await json(await analyst.post(pivots, { ...scoped, inputs: [invalid] }), 422, "invalid_pivot");
  }
  const profileRequest = profileFields(curated, [localMonth.id]);
  const estimate = await json(await analyst.post(profileRequest.path, profileRequest.body), 200);
  assert.equal(estimate.fields[0].sampledDistinctCount, memberPage.length);

  const all = await run(analyst, pivot(curated, [fiscalQuarter.id], [bookedMonth.id]));
  compareTwoAxisSQL(all);
  const nullRow = all.rows.findIndex(({ members: [member] }) => member.memberId === null);
  const nullColumn = all.columns.findIndex(({ members: [member] }) => member.memberId === null);
  assert.ok(nullRow >= 0 && nullColumn >= 0);
  assert.deepEqual(all.cells.find(({ row, column }) => row === nullRow && column === nullColumn).values, [{ type: "integer", value: "1" }]);
  assert.equal(all.totals.find(({ row, columnLevel }) => row === nullRow && columnLevel === 0).values[0].value, "2");
  assert.equal(all.totals.find(({ column, rowLevel }) => column === nullColumn && rowLevel === 0).values[0].value, "2");
  assert.equal(all.totals.find(({ rowLevel, columnLevel }) => rowLevel === 0 && columnLevel === 0).values[0].value, "13");

  const selection = memberPage.filter(({ id }) => ["2024-03-01", "null"].includes(id)).map(({ value }) => value);
  const filtered = pivot(curated, [localMonth.id], [], [{ fieldId: localMonth.id, operator: "oneOf", values: selection }]);
  const result = await run(analyst, filtered);
  verifyAxis(result, fixtureDays.map((row) => row[1]).filter((day) => day === null || day.startsWith("2024-03")), "month");
  await json(await analyst.post(pivots, pivot(curated, [], [], [{
    fieldId: fiscalQuarter.id, operator: "equals", value: { type: "member", value: "2024-05-01" },
  }])), 422, "invalid_pivot");
  const saved = await json(await analyst.post(reports, {
    name: "Reporting calendar",
    definition: savedDefinition(filtered),
  }), 201);
  savings.push(saved.id);
  assert.deepEqual(await json(await analyst.get(reports + "/" + saved.id), 200), saved);
  const renamed = await json(await operator.put(publication, {
    expectedRevision: record.revision, definition: { ...definition, label: "Renamed reporting calendar" },
  }), 200);
  assert.deepEqual(await run(analyst, undefined, reports + "/" + saved.id + "/refresh"), result);
  const changedZone = await json(await operator.put(publication, {
    expectedRevision: renamed.revision, definition: { ...definition, dateBuckets: { ...definition.dateBuckets, timeZone: "UTC" } },
  }), 200);
  await json(await analyst.post(reports + "/" + saved.id + "/refresh"), 422, "invalid_pivot");
  await json(await operator.put(publication, {
    expectedRevision: changedZone.revision, definition: {
      ...definition, dateBuckets: { ...definition.dateBuckets, fiscalYearStartMonth: 5 },
    },
  }), 200);
  const mayCalendar = await json(await analyst.get(datasets + "/" + curated), 200);
  const mayQuarter = bucket(mayCalendar, "occurred_at", "fiscalQuarter");
  assert.notEqual(mayQuarter.id, fiscalQuarter.id);
  const mayResult = await run(analyst, pivot(curated, [mayQuarter.id]));
  assert.deepEqual(mayResult.rows.map(({ members: [{ memberId, label }] }, row) =>
    [memberId, label, Number(mayResult.cells.find((cell) => cell.row === row).values[0].value)]), [
    [null, "NULL", 2], ["2024-02-01", "FY2024 Q4", 6], ["2024-11-01", "FY2025 Q3", 4], ["2025-02-01", "FY2025 Q4", 1],
  ]);
  console.log("Verified calendar and fiscal dates, timestamp DST boundaries, NULL and rollups, member paging, and saved selections.");
} finally {
  sql("SET GLOBAL time_zone = 'SYSTEM'");
  if (savings.length) sql("DELETE FROM rowframe_reports.saved_reports WHERE id IN (" + savings.map((id) => "'" + id + "'").join(", ") + ")");
  rmSync(profileFile, { force: true });
  rmSync(publicationDirectory, { recursive: true, force: true });
}
