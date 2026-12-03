//
//  check-staging-browsers.mjs
//  RowFrame
//
//  Copyright (c) 2026 Jerry Hale.
//
//  This file is part of RowFrame and is licensed under the GNU Affero
//  General Public License, version 3 only. See LICENSE for the full text.
//
//  SPDX-License-Identifier: AGPL-3.0-only
//

// Drive staging sign-in and grid workflows in supported browsers and measure benchmark runs.

import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { signIn } from "../Identity/fixture-browser.mjs";
import { compareHierarchy } from "./check-pivot-hierarchy.mjs";
import { until, withDesktop } from "./fixture-desktop.mjs";
import { measureLayout, measureScrolling } from "./grid-benchmark.mjs";
import { savedDefinition } from "./report-fixture.mjs";

const gridSource = "rowframe_catalog.rf32_navigation";
const groupingSource = "rowframe_grouping.samples";
const encode = (value) => Buffer.from(value).toString("base64url");
const field = (value) => "field." + encode(value);
const measure = (kind, value) => `${kind}.${encode(value)}`;
const dataset = (kind, source) => kind + "." + source.split(".").map(encode).join(".");
const gridMeasures = [measure("sum", "sample_value"), measure("min", "sample_value"), measure("distinctCount", "customer_id")];
const groupingMeasures = [measure("sum", "amount"), "row-count", measure("average", "amount"), measure("distinctCount", "customer")];
const gridSQL = ["SUM(sample_value)", "MIN(sample_value)", "COUNT(DISTINCT customer_id)"];
const groupingSQL = ["SUM(amount)", "COUNT(*)", "AVG(amount)", "COUNT(DISTINCT customer)"];
const grid = ".pivot-results [data-pivot-renderer]";
const cell = (row, column) => `${grid} [data-cell-row="${row}"][data-cell-column="${column}"]`;
const cases = [
  { name: "RF37 wide", source: gridSource, inputRows: 48, rows: ["wide_row"], columns: ["column_group", "column_item"],
    dimensions: [12, 165], renderer: "virtual", fetchMs: 750, scroll: true },
  { name: "RF37 sparse", source: gridSource, inputRows: 48, rows: ["row_group", "row_item"], columns: ["column_group", "column_item"],
    dimensions: [55, 165], renderer: "virtual", fetchMs: 1_000, scroll: true },
  { name: "RF43 wide", source: groupingSource, inputRows: 48_000, rows: ["row_leaf"], columns: ["column_leaf"],
    dimensions: [4, 324], renderer: "table", fetchMs: 750, sample: 3 },
  { name: "RF43 sparse", source: groupingSource, inputRows: 36_000, rows: ["row_parent", "row_leaf"], columns: ["column_parent", "column_leaf"],
    dimensions: [41, 184], renderer: "virtual", fetchMs: 1_000, sample: 4 },
];
const budgets = { layoutMs: 100, frameP95Ms: 25, memoryMiB: { safari: 64, edge: 8 } };

function sql(statement) {
  const admin = process.env.ROWFRAME_MYSQL_TEST_ADMIN_CNF;
  assert.ok(admin, "Use the disposable staging workflow.");
  const output = execFileSync(process.env.MYSQL_BIN ?? "mysql", [
    `--defaults-file=${admin}`, "--batch", "--raw", "--skip-column-names", "--execute",
    "SET SESSION div_precision_increment = 4; " + statement,
  ], { encoding: "utf8", timeout: 10_000 }).trimEnd();
  return output ? output.split("\n") : [];
}

async function json(response, status) {
  const body = await response.json();
  assert.equal(response.status, status, JSON.stringify(body));
  return body;
}

async function caller(browser, account, workspace) {
  const client = browser();
  await signIn(client, account, workspace);
  const { csrfToken } = await json(await client.request("/api/v1/session"), 200);
  return { get: (path) => client.request(path), write: (method, path, body) => client.request(path, {
    method, headers: { Origin: client.origin, "X-CSRF-Token": csrfToken, "Content-Type": "application/json" },
    body: JSON.stringify(body),
  }) };
}

async function prepare(browser, workspace, sql, engine) {
  const operator = await caller(browser, "sales-operator", workspace);
  const analyst = await caller(browser, "sales-analyst", workspace);
  const ids = new Map();
  if (engine === "postgresql") {
    const { datasets } = await json(await analyst.get("/api/v1/datasets"), 200);
    for (const source of [gridSource, groupingSource]) {
      const match = datasets.find(({ id, label }) => id.startsWith("postgres-source.") && label === source);
      assert.ok(match, `Expected the PostgreSQL source ${source}`);
      ids.set(source, match.id);
    }
  } else {
    for (const source of [gridSource, groupingSource]) ids.set(source, dataset("source", source));
  }
  const publication = ids.get(groupingSource);
  await json(await operator.write("PUT", `/api/v1/workspaces/${workspace}/dataset-definitions/${publication}`, { definition: {
    label: "Grouping benchmark", grain: "One row per benchmark sample item", fields: [], inputs: [],
    measures: groupingMeasures.map((measureId, index) => ({ measureId,
      label: ["Amount", "Rows", "Average amount", "Distinct customers"][index],
      unit: ["USD", "rows", "USD", "customers"][index],
      ...(index === 0 || index === 2 ? { normalizedCurrency: "USD" } : {}),
    })),
  } }), 200);

  const saved = [];
  for (const entry of cases) {
    const target = entry.sample ? `${groupingSource} WHERE sample = ${entry.sample}` : gridSource;
    assert.deepEqual(sql(`SELECT COUNT(*) FROM ${target}`), [String(entry.inputRows)]);
    const definition = savedDefinition({
      datasetId: entry.sample ? publication.replace("source.", "curated.") : ids.get(entry.source), rows: entry.rows.map(field),
      columns: entry.columns.map(field), measures: entry.sample ? groupingMeasures : gridMeasures,
      filters: entry.sample ? [{ fieldId: field("sample"), operator: "equals", value: { type: "integer", value: String(entry.sample) } }] : [],
      inputs: [],
    });
    const receipt = await json(await analyst.write("POST", "/api/v1/pivots", definition.pivot), 202);
    const result = await until(async () => {
      const query = await json(await analyst.get(`/api/v1/pivots/${receipt.queryId}`), 200);
      assert.ok(query.status !== "failed", JSON.stringify(query));
      return query.status === "completed" && query.result;
    }, `${entry.name} query result`);
    const keys = (names) => engine === "postgresql" ? names :
      names.map((name) => entry.sample || name.endsWith("_item") ? "BINARY " + name : name);
    const aggregates = engine === "postgresql" ?
      ["SUM(amount)", "COUNT(*)", "ROUND(AVG(amount::numeric(38,16)), 6)", "COUNT(DISTINCT customer)"] : groupingSQL;
    compareHierarchy(result, { rows: keys(entry.rows), columns: keys(entry.columns),
      measures: entry.sample ? aggregates : gridSQL, source: target, sql, engine });
    const report = await json(await analyst.write("POST", "/api/v1/reports", { name: entry.name, definition }), 201);
    saved.push({ ...entry, id: report.id });
  }
  return saved;
}

const median = (values) => [...values].sort((a, b) => a - b)[Math.floor(values.length / 2)];

async function checkBrowser(browser, app, workspace, certificate, entries, sql, engine) {
  await withDesktop(browser, certificate, async ({ evaluate, navigate, pressKey, clickAt, rendererMemory }) => {
    const wait = (fn, ...args) => until(() => evaluate(fn, ...args), "Waiting for " + fn.toString());
    const select = (selector, value) => wait((selector, value) => {
      const control = document.querySelector(selector);
      if (!control || control.disabled || ![...control.options].some((option) => option.value === value)) return false;
      control.value = value;
      control.dispatchEvent(new Event("change", { bubbles: true }));
      return true;
    }, selector, value);
    const click = (selector) => wait((selector) => {
      const button = document.querySelector(selector);
      if (!button || button.disabled) return false;
      button.click();
      return true;
    }, selector);
    const enter = async (selector) => {
      await wait((selector) => {
        const node = document.querySelector(selector);
        if (!node || node.disabled) return false;
        node.focus();
        return document.activeElement === node;
      }, selector);
      await pressKey("Enter");
    };
    const run = () => enter(".report-builder .run-pivot");
    const focusIs = (selector) => wait((selector) => document.activeElement.matches(selector), selector);
    const open = async (id, sample) => {
      const search = `?qualification=${sample}`;
      await navigate(app + "/" + search);
      await wait((search) => location.search === search && !!document.querySelector(".report-pickers select"), search);
      await select(".report-pickers select", id);
      await wait(() => !!document.querySelector(".report-builder .run-pivot:enabled"));
    };

    await navigate(app + "/");
    await select("#sign-in-workspace", workspace);
    await enter(".sign-in-form button");
    await click('button[name="account"][value="sales-analyst"]');
    await wait(() => {
      const consent = document.querySelector('button[value="consent"]');
      if (consent) { consent.click(); return false; }
      return document.body?.innerText.includes("Signed in as Staging analyst");
    });

    let sample = 0;
    const violations = [];
    for (const entry of entries) {
      const samples = [];
      for (let attempt = 0; attempt <= 3; attempt++) {
        await open(entry.id, sample++);
        if (entry.scroll) {
          await evaluate(() => {
            const style = document.createElement("style");
            style.textContent = ".pivot-results [data-pivot-renderer] {width: min(900px, 100%); height: 400px; max-height: 400px;}";
            document.head.append(style);
          });
        }
        const baseline = entry.scroll && attempt > 0 ? await rendererMemory() : undefined;
        const render = await measureLayout(evaluate, wait, run, entry.columns.length);
        assert.equal(render.mode, entry.renderer);
        assert.deepEqual([render.logicalRows, render.logicalColumns], entry.dimensions);
        assert.ok(Number.isFinite(render.queryMs) && render.queryMs > 0);
        if (attempt === 0) continue;
        if (baseline) {
          const scroll = await measureScrolling(evaluate, wait);
          const retained = await rendererMemory();
          assert.ok(scroll.horizontal > 0 && scroll.vertical > 0);
          if (baseline.pids) assert.deepEqual(retained.pids, baseline.pids, "Safari changed the Web Content process set during sampling.");
          samples.push({ render, scroll, memoryMiB: (retained.bytes - baseline.bytes) / 1024 ** 2 });
        } else {
          samples.push({ render });
        }
      }
      const result = { fetchMs: median(samples.map(({ render }) => render.queryMs)), layoutMs: median(samples.map(({ render }) => render.ms)),
        ...(entry.scroll ? { frameP95Ms: median(samples.map(({ scroll }) => scroll.p95Ms)), memoryMiB: median(samples.map(({ memoryMiB }) => memoryMiB)) } : {}) };
      const limits = { fetchMs: entry.fetchMs, layoutMs: budgets.layoutMs,
        ...(entry.scroll ? { frameP95Ms: budgets.frameP95Ms, memoryMiB: budgets.memoryMiB[browser] } : {}) };
      console.log(engine === "mysql" ? "RF53 benchmark" : "RF73 benchmark",
        JSON.stringify({ engine, browser, fixture: entry.name, inputRows: entry.inputRows, result, limits, samples }));
      for (const [metric, limit] of Object.entries(limits)) {
        if (!Number.isFinite(result[metric]) || result[metric] > limit) {
          violations.push(`${entry.name} ${metric}: ${result[metric]} exceeds limit ${limit} or is unavailable`);
        }
      }
    }

    const wide = entries[0];
    await open(wide.id, sample++);
    await run();
    const first = cell(0, 0);
    const point = await wait((selector) => {
      const target = document.querySelector(selector);
      if (!target) return false;
      target.scrollIntoView({ block: "center", inline: "nearest" });
      const bounds = target.getBoundingClientRect();
      const x = Math.round(bounds.left + bounds.width / 2), y = Math.round(bounds.top + bounds.height / 2);
      return target.contains(document.elementFromPoint(x, y)) && { x, y };
    }, first);
    await clickAt(point);
    await focusIs(first);
    await pressKey("ArrowRight");
    await focusIs(cell(0, 1));
    const copyGrandSum = async () => {
      await pressKey("End", { control: true });
      await focusIs(cell(11, 164));
      await pressKey("ArrowLeft");
      await pressKey("ArrowLeft");
      await focusIs(cell(11, 162));
      return evaluate(() => {
        const clipboardData = new DataTransfer();
        document.activeElement.dispatchEvent(new ClipboardEvent("copy", { bubbles: true, cancelable: true, clipboardData }));
        return clipboardData.getData("text/plain");
      });
    };
    const sum = () => sql(`SELECT SUM(sample_value) FROM ${gridSource}`)[0];
    assert.equal(await copyGrandSum(), sum());

    await open(wide.id, sample);
    const before = sum();
    sql(`UPDATE ${gridSource} SET sample_value = sample_value + 0.05 WHERE id = 1`);
    try {
      await wait(() => {
        const target = [...document.querySelectorAll("button")].find((button) => button.textContent === "Refresh saved report" && !button.disabled);
        if (!target) return false;
        target.focus();
        return document.activeElement === target;
      });
      await pressKey("Enter");
      await wait(() => !!document.querySelector(".pivot-results time"));
      await enterGrid(first, wait);
      const refreshed = sum();
      assert.notEqual(refreshed, before);
      assert.equal(await copyGrandSum(), refreshed);
    } finally {
      sql(`UPDATE ${gridSource} SET sample_value = sample_value - 0.05 WHERE id = 1`);
    }
    console.log(`${engine} ${browser} passed configured sign-in, native pointer and keyboard grid navigation, exact copy, reopen, and saved refresh.`);
    assert.deepEqual(violations, [], `${browser} exceeded a performance budget`);
  }, { measureMemory: true });
}

function enterGrid(selector, wait) {
  return wait((selector) => {
    const target = document.querySelector(selector);
    target?.focus();
    return !!target && document.activeElement === target;
  }, selector);
}

export async function qualifyBrowsers({ browser, app, workspace, certificate, engine = "mysql", referenceSQL = sql }) {
  const entries = await prepare(browser, workspace, referenceSQL, engine);
  const failures = [];
  for (const name of ["safari", "edge"]) {
    try {
      await checkBrowser(name, app, workspace, certificate, entries, referenceSQL, engine);
    } catch (error) {
      failures.push(new Error(`${name} qualification failed`, { cause: error }));
    }
  }
  if (failures.length) throw new AggregateError(failures, `${engine} browser qualification failed`);
}
