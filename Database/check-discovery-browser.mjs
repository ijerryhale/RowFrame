//
//  check-discovery-browser.mjs
//  RowFrame
//
//  Copyright (c) 2026 Jerry Hale.
//
//  This file is part of RowFrame and is licensed under the GNU Affero
//  General Public License, version 3 only. See LICENSE for the full text.
//
//  SPDX-License-Identifier: AGPL-3.0-only
//

import assert from "node:assert/strict";
import { execFileSync, spawn } from "node:child_process";
import { once } from "node:events";
import { readFileSync, renameSync, writeFileSync } from "node:fs";
import { app } from "../Identity/fixture-browser.mjs";
import { until, withDesktop } from "./fixture-desktop.mjs";
import { benchmarkGrid } from "./grid-benchmark.mjs";
import { compareHierarchy } from "./check-pivot-hierarchy.mjs";
import { calculationTSV, orderLines, orderLinesReference, restrictedOrders, restrictedOrdersReference } from "./query-calculation-fixture.mjs";

const browser = process.argv[2];
const workspace = browser === "safari" ? "fixture-test" : "fixture";
const otherWorkspace = workspace === "fixture" ? "fixture-test" : "fixture";
const admin = workspace === "fixture" ? "fixture-admin" : "fixture-test-admin";
const cnf = process.env.ROWFRAME_MYSQL_TEST_ADMIN_CNF;
const certificate = process.env.ROWFRAME_TLS_CERT;
assert.ok(cnf && certificate && process.env.ROWFRAME_MYSQL_PROFILE_DIR, "Use the disposable workspace workflow.");
const mysql = process.env.MYSQL_BIN ?? "mysql";
const mysqlArgs = ["--defaults-file=" + cnf, "--batch", "--skip-column-names", "--connect-timeout=5"];
const encode = (name) => Buffer.from(name).toString("base64url");
const inspections = encode("rowframe_catalog") + "." + encode("inspections");
const source = "source." + inspections;
const tableLabel = "rowframe_catalog.inspections";
const viewLabel = "rowframe_catalog_views.inspection_summary";
const sharedLabel = "RF25 shared inspections";
const rangeLabel = "RF29 booking ranges";
const calendar = "source." + encode("rowframe_calendar") + "." + encode("events");
const pagingSchema = "rowframe_catalog_pages_" + browser;
const shareLabel = "Share of reading";
const field = (name) => "field." + encode(name);
const reading = "sum." + encode("reading");
const reportName = (suffix) => "RF25 " + browser + " " + suffix;

function sql(query) {
  return execFileSync(mysql, [...mysqlArgs, "--execute", query], { encoding: "utf8", timeout: 5000 }).trimEnd();
}

async function withLockedOrderDetails(exercise, includeOrders = false) {
  const locker = spawn(mysql, [...mysqlArgs, "--unbuffered"], { stdio: ["pipe", "pipe", "ignore"] });
  const closed = once(locker, "close");
  let output = "";
  locker.stdout.on("data", (bytes) => { output += bytes; });
  locker.stdin.on("error", () => {}); // The exit status is checked separately.
  const tables = "rowframe_fixture_cases.orderdetails WRITE" + (includeOrders ? ", rowframe_fixture_cases.orders WRITE" : "");
  locker.stdin.write("SET SESSION lock_wait_timeout=5; LOCK TABLES " + tables + "; SELECT 'Locked';\n");
  try {
    await until(() => output.includes("Locked"), "MySQL did not lock the order details.");
    await exercise();
  } finally {
    locker.stdin.end("UNLOCK TABLES;\n");
    const [code] = await closed;
    assert.equal(code, 0, "MySQL lock session failed.");
  }
}

await withDesktop(browser, certificate, async ({ evaluate, navigate, pressKey, typeText, clickAt, dragBetween, focusedAccessibility, rendererMemory }) => {
  const waitFor = (fn, ...args) => until(() => evaluate(fn, ...args), "Waiting for " + fn.toString());
  const visible = (text) => waitFor((text) => document.body?.innerText.includes(text), text);
  const click = (selector) => waitFor((selector) => {
    const element = document.querySelector(selector);
    if (!element || element.disabled) return false;
    element.click();
    return true;
  }, selector);
  const button = (text) => waitFor((text) => {
    const element = [...document.querySelectorAll("button")].find((button) => button.textContent === text && !button.disabled);
    if (!element) return false;
    element.click();
    return true;
  }, text);
  async function capturedRefresh() {
    await evaluate(() => {
      const original = window.fetch;
      window.rf49RefreshQuery = undefined;
      window.fetch = async (input, init) => {
        const url = new URL(input instanceof Request ? input.url : input, location.href);
        if (!/^\/api\/v1\/reports\/[^/]+\/refresh$/.test(url.pathname)) return original(input, init);
        window.fetch = original;
        const response = await original(input, init);
        window.rf49RefreshQuery = (await response.clone().json()).queryId;
        return response;
      };
    });
    await button("Refresh saved report");
    return waitFor(() => window.rf49RefreshQuery);
  }

  async function evictCompletedQuery(queryId) {
    await evaluate((queryId) => {
      window.rf49Eviction = undefined;
      const path = "/api/v1/pivots";
      const state = (id) => fetch(`${path}/${id}`, { cache: "no-store" });
      void (async () => {
        if ((await state(queryId)).status !== 200) throw new Error("Previous query was already missing.");
        const { csrfToken } = await fetch("/api/v1/session", { cache: "no-store" }).then((response) => response.json());
        const definition = { datasetId: "order-details", rows: [], columns: [], measures: ["row-count"], filters: [], inputs: [] };
        for (let i = 0; i < 64; i++) {
          const response = await fetch(path, {
            method: "POST", headers: { "X-CSRF-Token": csrfToken, "Content-Type": "application/json" },
            body: JSON.stringify(definition),
          });
          if (response.status !== 202) {
            throw new Error(`Could not start filler query (${response.status}): ${(await response.json()).message}`);
          }
          const { queryId: filler } = await response.json();
          for (;;) {
            const status = await state(filler);
            if (!status.ok) throw new Error(`Could not read filler query (${status.status}).`);
            const job = await status.json();
            if (job.status === "completed") break;
            if (!["queued", "running"].includes(job.status)) throw new Error(`Filler query ${job.status}.`);
            await new Promise((resolve) => setTimeout(resolve, 20));
          }
        }
        const missing = await state(queryId);
        if (missing.status !== 404 || (await missing.json()).code !== "query_not_found") {
          throw new Error("The original job was not evicted.");
        }
        window.rf49Eviction = { evicted: true };
      })().catch((error) => { window.rf49Eviction = { error: error.message }; });
    }, queryId);
    assert.deepEqual(await waitFor(() => window.rf49Eviction), { evicted: true });
  }
  const select = (selector, value) => waitFor((selector, value) => {
    const control = document.querySelector(selector);
    if (!control || control.disabled || ![...control.options].some((option) => option.value === value)) return false;
    control.value = value;
    control.dispatchEvent(new Event("change", { bubbles: true }));
    return true;
  }, selector, value);
  async function choose(label, value) {
    await waitFor((label, value) => {
      const control = [...document.querySelectorAll("label")].find((item) => [...item.childNodes]
        .filter((node) => node.nodeType === Node.TEXT_NODE).map((node) => node.textContent).join("").trim() === label)?.control;
      if (!control || control.disabled || ![...control.options].some((option) => option.value === value)) return false;
      control.value = value;
      control.dispatchEvent(new Event("change", { bubbles: true }));
      return true;
    }, label, value);
  }
  const fill = (label, value) => waitFor((label, value) => {
    const element = [...document.querySelectorAll("label")].find((item) => item.firstChild?.textContent?.trim() === label)?.control;
    if (!element || element.disabled) return false;
    const prototype = element instanceof HTMLTextAreaElement ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype;
    Object.getOwnPropertyDescriptor(prototype, "value").set.call(element, value);
    element.dispatchEvent(new Event("input", { bubbles: true }));
    return true;
  }, label, value);
  const open = (label) => waitFor((label) => {
    const summary = [...document.querySelectorAll("summary")].find((item) => item.textContent === label);
    if (!summary) return false;
    if (!summary.parentElement.open) summary.click();
    return true;
  }, label);

  async function finishSignIn(account, restoringDraft = false) {
    const names = {
      "fixture-analyst": "Fixture analyst", "fixture-restricted": "Fixture restricted analyst",
      "fixture-admin": "Fixture Development administrator", "fixture-test-admin": "Fixture Test administrator",
    };
    await click(`button[name=account][value='${account}']`);
    await waitFor((name, restoringDraft) => {
      const consent = document.querySelector('button[value="consent"]');
      if (consent) { consent.click(); return false; }
      if (!document.body?.innerText.includes("Signed in as " + name)) return false;
      if (restoringDraft) return document.body.innerText.includes("Unsaved draft restored.");
      const browser = document.querySelector(".dataset-browser:not([hidden])");
      return browser &&
        (!!browser.querySelector(".dataset-link") || browser.innerText.includes("This account has no dataset access."));
    }, names[account], restoringDraft);
  }

  async function signIn(account, scope) {
    await select("#sign-in-workspace", scope);
    await click(".sign-in-form button");
    await finishSignIn(account);
  }

  const datasetLabels = () => evaluate(() => [...document.querySelectorAll(".dataset-browser:not([hidden]) .dataset-link")]
    .map((button) => button.textContent));

  async function tabTo(from, to) {
    const focused = (selector) => document.activeElement.matches(selector);
    await pressKey("Tab");
    // Safari can require Option-Tab to include buttons in sequential focus navigation.
    if (browser === "safari" && !await evaluate(focused, to)) {
      await evaluate((selector) => document.querySelector(selector).focus(), from);
      await pressKey("Tab", true);
    }
    await waitFor(focused, to);
  }

  async function keyboardOpen(query, label) {
    await waitFor(() => {
      const input = document.querySelector(".dataset-browser:not([hidden]) input[type=search]");
      if (!input || input.value) return false;
      input.focus();
      return document.activeElement === input;
    });
    await typeText(query);
    await waitFor((query, label) => document.activeElement.value === query &&
      document.querySelector(".dataset-browser:not([hidden]) .dataset-link")?.textContent === label, query, label);
    await tabTo(".dataset-search input", ".dataset-link");
    await pressKey("Enter");
    await waitFor((label) => document.activeElement.id === "report-heading" && document.activeElement.textContent === label, label);
  }

  async function reopen(name) {
    await navigate(app + "/");
    const id = await waitFor((name) => [...document.querySelectorAll(".report-pickers label select option")]
      .find((option) => option.textContent === name)?.value, name);
    await select(".report-pickers label select", id);
  }

  async function save(name) {
    await fill("Report name", name);
    await button("Save report");
    await visible("Report saved.");
  }

  async function checkReportActions(name, expectedDefinition) {
    const readSaved = (label) => {
      const row = sql(`SELECT JSON_OBJECT('id', id, 'definition', definition) FROM rowframe_reports.saved_reports
        WHERE workspace_id = '${workspace}' AND owner_id = 'fixture-analyst' AND name = '${label}'`);
      return row ? JSON.parse(row) : undefined;
    };
    const expectDialog = ".report-action-dialog[open]";
    const confirm = () => click(expectDialog + " button[type=submit]");
    const original = readSaved(name);
    assert.deepEqual(original.definition, expectedDefinition);

    const renamed = reportName("RF33 renamed orders");
    await open("Display options");
    await setChecked("Exclude zeros", true);
    await button("Rename report");
    await waitFor((selector) => !!document.querySelector(selector), expectDialog);
    await fill("New report name", renamed);
    await confirm();
    await visible("Report renamed.");
    assert.deepEqual(readSaved(renamed), original);
    assert.equal(readSaved(name), undefined);
    assert.equal((await draft()).display.excludeZeros, true);
    assert.equal((await draft()).layout.showRowTotals, false);

    const copyName = reportName("RF33 copied orders");
    await button("Duplicate report");
    await fill("New report name", copyName);
    await confirm();
    await visible("Report duplicated.");
    const copy = readSaved(copyName);
    assert.notEqual(copy.id, original.id);
    assert.deepEqual(copy.definition, original.definition);
    assert.deepEqual(readSaved(renamed), original);
    assert.equal((await draft()).display.excludeZeros, true);
    await setChecked("Exclude zeros", false);
    await save(renamed);
    await reopen(copyName);

    await button("Delete report");
    await visible(`Permanently delete “${copyName}”?`);
    await click(expectDialog + " button[type=button]");
    await waitFor((selector) => !document.querySelector(selector), expectDialog);
    assert.deepEqual(readSaved(copyName), copy);
    await button("Delete report");
    await confirm();
    await visible("Report deleted.");
    assert.equal(readSaved(copyName), undefined);
    assert.deepEqual(readSaved(renamed), original);
    await reopen(renamed);
  }

  function displayIDs() {
    return open("Display options").then(() => choose("Member labels", "both"));
  }

  async function compareGrid(query, measureCount, hasColumns) {
    const expected = sql(query).split("\n").sort();
    const actual = await waitFor((measureCount, hasColumns) => {
      const table = document.querySelector(".pivot-results table");
      if (!table || [...document.querySelectorAll(".report-builder button")]
        .some((button) => button.textContent === "Cancel" && !button.disabled)) return false;
      const columnIDs = new Map([...table.tHead.querySelectorAll('[data-column-header="value"]')]
        .map((header) => [header.dataset.pathKey, header.querySelector(".member-id")?.textContent]));
      return [...table.querySelectorAll('tbody[data-row-kind="detail"] tr')].flatMap((row) => {
        const rowID = row.querySelector(".member-id")?.textContent ?? "";
        const groups = new Map();
        for (const cell of row.querySelectorAll("td.number-cell")) {
          const key = cell.dataset.columnKey;
          if (hasColumns && !columnIDs.get(key)) continue;
          const values = groups.get(key) ?? [];
          values.push(cell.title || cell.textContent);
          groups.set(key, values);
        }
        return [...groups].filter(([, values]) => values.length === measureCount)
          .map(([key, values]) => [rowID, ...(hasColumns ? [columnIDs.get(key)] : []), ...values].join("\t"));
      }).sort();
    }, measureCount, hasColumns);
    assert.deepEqual(actual, expected);
  }

  const addRow = (id) => select("[aria-label='Add row field']", id);
  const addColumn = (id) => select("[aria-label='Add column field']", id);
  const addMeasure = (id) => select("[aria-label='Add measure']", id);
  const runSelector = ".report-builder button[type=submit]";
  const run = () => click(runSelector);
  const resultTime = (after) => waitFor((after) => {
    const timestamp = document.querySelector(".pivot-results time")?.dateTime;
    return timestamp && (!after || timestamp > after) && timestamp;
  }, after ?? null);
  const zone = (name) => `[data-placement-zone="${name}"]`;
  const library = (id) => `[data-library-id="${id}"] > span`;
  const chip = (name, id) => `${zone(name)} [data-placement-id="${id}"]`;
  const arrange = (name, id, action) => select(`${chip(name, id)} select`, action);
  const focusIs = (selector) => waitFor((selector) => document.activeElement.matches(selector), selector);
  const draft = () => evaluate(() => {
    const saved = JSON.parse(sessionStorage.getItem("rowframe:unsaved-report:v1"));
    return saved?.drafts?.[saved.active]?.draft ?? saved?.draft;
  });

  const focus = (selector) => waitFor((selector) => {
    const control = document.querySelector(selector);
    if (!control || control.disabled) return false;
    control.focus();
    return document.activeElement === control;
  }, selector);

  async function activate(selector) {
    await focus(selector);
    await pressKey("Enter");
  }

  const gridSelector = ".pivot-results table";
  const rowPath = (key) => `${gridSelector} tbody[data-row-key="${key}"]`;
  const columnPath = (key) => `${gridSelector} thead [data-path-key="${key}"]`;
  const pathKey = (...members) => Buffer.from(JSON.stringify(members)).toString("base64url");
  const rootPath = pathKey();

  const clipboard = () => evaluate(() => {
    const data = new DataTransfer();
    document.activeElement.dispatchEvent(new ClipboardEvent("copy", { bubbles: true, cancelable: true, clipboardData: data }));
    return data.getData("text/plain");
  });

  async function checkCalculationGrid(result) {
    const selector = `${gridSelector} [data-cell-row]`;
    const cells = await waitFor((selector) => {
      const cells = [...document.querySelectorAll(selector)];
      return cells.length && cells.map((cell) => ({
        row: Number(cell.dataset.cellRow), column: Number(cell.dataset.cellColumn), rowKey: cell.closest("tbody").dataset.rowKey,
        columnKey: cell.dataset.columnKey, measureId: cell.dataset.measureId, display: cell.textContent, exact: cell.getAttribute("title"),
        missing: cell.classList.contains("missing-cell"),
      }));
    }, selector);
    const expected = calculationTSV(result, cells);
    const first = `${selector}[data-cell-row="0"][data-cell-column="0"]`;
    const { row, column } = cells.at(-1);
    await focus(first);
    await pressKey("Home", { control: true });
    await pressKey("End", { control: true, shift: true });
    await focusIs(`${selector}[data-cell-row="${row}"][data-cell-column="${column}"]`);
    assert.equal(await clipboard(), expected);
  }

  async function captureCalculation(trigger, refresh = false) {
    await evaluate((refresh) => {
      const original = window.fetch;
      const runPath = "/api/v1/pivots";
      let receipt;
      window.rf44Calculation = null;
      window.endRF44Capture = () => { window.fetch = original; };
      window.fetch = async (request, options) => {
        const response = await original(request, options);
        if (!response.ok || !(request instanceof Request)) return response;
        const path = new URL(request.url).pathname;
        if (request.method === "POST" && (refresh ? /^\/api\/v1\/reports\/[^/]+\/refresh$/.test(path) : path === runPath)) {
          receipt = await response.clone().json();
        } else if (request.method === "GET" && receipt && path === `${runPath}/${receipt.queryId}`) {
          const terminal = await response.clone().json();
          if (terminal.result) window.rf44Calculation = { receipt, terminal };
        }
        return response;
      };
    }, refresh);
    try {
      await trigger();
      const captured = await waitFor(() => window.rf44Calculation);
      assert.equal(captured.terminal.status, "completed");
      assert.equal(captured.terminal.queryId, captured.receipt.queryId);
      return captured;
    } finally {
      await evaluate(() => window.endRF44Capture());
    }
  }

  async function checkCalculationWorkflow(restricted) {
    const definition = restricted ? restrictedOrders : orderLines;
    const name = `RF44 ${browser} ${restricted ? "restricted orders" : "order lines"}`;
    const reference = restricted ? restrictedOrdersReference((statement) => sql(statement).split("\n"), "rowframe_fixture") : orderLinesReference(sql);
    const label = restricted ? "Orders" : "Order details";
    await keyboardOpen(label.toLowerCase(), label);
    if (restricted) {
      await activate("#report-input-selected-customer");
      await chooseMember("Twin Models (124)", true);
      await chooseMember("Twin Models (141)");
      await button("Apply input");
    }
    for (const id of definition.rows) await addRow(id);
    for (const id of definition.columns) await addColumn(id);
    for (const id of definition.measures) await addMeasure(id);
    const [{ fieldId, operator, value }] = definition.filters;
    await select("[aria-label='Add filter field']", fieldId);
    await choose("Operator", operator);
    await fill("Value", value.value);
    await button("Apply filter");

    const initial = (await captureCalculation(run)).terminal.result;
    const timestamp = await resultTime();
    compareHierarchy(initial, reference);
    await checkCalculationGrid(initial);
    if (!restricted) {
      for (const threshold of ["1.25", value.value]) {
        await arrange("filters", fieldId, "edit");
        await fill("Value", threshold);
        await button("Apply filter");
        if (threshold !== value.value) {
          await visible("Results are out of date.");
          assert.equal(await resultTime(), timestamp);
          await checkCalculationGrid(initial);
        }
      }
    }
    await save(name);
    await reopen(name);
    const rowId = "18446744073709551065";
    const table = restricted ? "orders" : "orderdetails";
    try {
      sql(`INSERT INTO rowframe_fixture_cases.${table} VALUES (${rowId}, ${restricted ? "141, 3" : "124, 12, 0.35"})`);
      const { receipt, terminal } = await captureCalculation(() => button("Refresh saved report"), true);
      await resultTime(timestamp);
      assert.deepEqual(receipt.report.definition.pivot, definition);
      compareHierarchy(terminal.result, reference);
      assert.notDeepEqual(terminal.result.totals, initial.totals);
      await checkCalculationGrid(terminal.result);

      if (restricted) {
        const policy = process.env.ROWFRAME_RF12_TEST_POLICY_FILE;
        assert.ok(policy, "Use the disposable row policy file.");
        const original = readFileSync(policy);
        const replacePolicy = (content) => {
          writeFileSync(policy + ".rf44", content, { mode: 0o600 });
          renameSync(policy + ".rf44", policy);
        };
        try {
          replacePolicy(JSON.stringify({ fixture: { "fixture-restricted": ["124"] } }));
          await button("Refresh saved report");
          await visible("Report or result access is unavailable.");
          assert.equal(await evaluate(() => !!document.querySelector(".pivot-results time, .pivot-results table")), false);
          await evaluate((id) => {
            window.rf44PriorQueryStatus = null;
            void fetch(`/api/v1/pivots/${id}`, { cache: "no-store" }).then((response) => { window.rf44PriorQueryStatus = response.status; });
          }, terminal.queryId);
          assert.equal(await waitFor(() => window.rf44PriorQueryStatus), 404);
        } finally {
          replacePolicy(original);
        }
      }
    } finally {
      sql(`DELETE FROM rowframe_fixture_cases.${table} WHERE order_number = ${rowId}`);
    }
    console.log(`RF44 matched every ${restricted ? "restricted Orders" : "broad Order details"} API group, displayed value, and copied TSV to SQL on Run and saved refresh in ${browser}.`);
  }

  function setChecked(label, checked) {
    return waitFor((label, checked) => {
      const control = [...document.querySelectorAll("label.checkbox-label")]
        .find((item) => item.textContent.trim() === label)?.control;
      if (!control) return false;
      if (control.checked !== checked) control.click();
      return true;
    }, label, checked);
  }

  function gridValue(row, column, measure) {
    return evaluate((row, column, measure) => {
      const cell = [...document.querySelectorAll(".pivot-results tbody[data-row-key] td[data-column-key]")]
        .find((cell) => cell.closest("tbody").dataset.rowKey === row && cell.dataset.columnKey === column &&
          cell.dataset.measureId === measure);
      if (!cell) return null;
      if (cell.classList.contains("missing-cell")) return "missing";
      if (cell.classList.contains("unsupported-cell")) return "unsupported";
      if (cell.classList.contains("hidden-pivot-value")) return "hidden";
      return cell.title || cell.textContent;
    }, row, column, measure);
  }

  async function checkPercentOfTotalGrid() {
    const previous = await resultTime();
    const share = await waitFor((label) => [...(document.querySelector("[aria-label='Add measure']")?.options ?? [])]
      .find((option) => option.textContent === label)?.value, shareLabel);
    const inspection = field("inspection_id"), site = field("site_id"), location = field("location_id");
    const site7 = pathKey([site, "7"]), site8 = pathKey([site, "8"]);
    const column9 = pathKey([location, "9"]), column11 = pathKey([location, "11"]);
    const inspectionId = "9007199254740993", zeroId = "18446744073709551040";
    const inspectionKey = pathKey([site, "7"], [inspection, inspectionId]);
    const zeroKey = pathKey([site, "7"], [inspection, zeroId]);
    const toggle = `${rowPath(site7)} .pivot-toggle`;
    const rowOrder = () => evaluate(() => [...document.querySelectorAll('.pivot-results tbody[data-row-kind="subtotal"]')]
      .map((row) => row.dataset.rowKey));
    const reference = (predicate) => sql(`SELECT ROUND(CAST(SUM(CASE WHEN ${predicate} THEN reading END) AS DECIMAL(65,20))
      / NULLIF(SUM(reading), 0), 4) FROM rowframe_catalog.inspections`);
    await click(`${chip("rows", inspection)} button[aria-label^="Remove "]`);
    for (const id of [reading, "row-count"]) await click(`${chip("measures", id)} button[aria-label^="Remove "]`);
    await addRow(site);
    await addRow(inspection);
    await addColumn(location);
    await addMeasure(share);

    sql(`INSERT INTO rowframe_catalog.inspections (inspection_id, location_id, site_id, reading, reference)
      VALUES (${zeroId}, 11, 7, 0, 'RF40 zero')`);
    try {
      await run();
      const timestamp = await resultTime(previous);
      assert.equal(await gridValue(inspectionKey, column9, share), reference(`inspection_id = ${inspectionId}`));
      assert.equal(await gridValue(zeroKey, column11, share), "0.0000");
      assert.equal(await gridValue(site7, rootPath, share), reference("site_id = 7"));
      const displayed = `${rowPath(inspectionKey)} [data-column-key="${column9}"][data-measure-id="${share}"]`;
      assert.equal(await evaluate((selector) => document.querySelector(selector).textContent, displayed), "37.78%");

      await open("Sort and totals");
      await choose("Sort site_id", `desc:${share}`);
      assert.deepEqual(await rowOrder(), [site8, site7]);
      await click(toggle);
      assert.equal(await gridValue(inspectionKey, column9, share), null);
      assert.equal(await gridValue(site7, rootPath, share), reference("site_id = 7"));
      await click(toggle);
      await open("Display options");
      await setChecked("Exclude zeros", true);
      assert.equal(await evaluate((selector) => !!document.querySelector(selector), rowPath(zeroKey)), false);
      assert.equal(await gridValue(inspectionKey, column9, share), reference(`inspection_id = ${inspectionId}`));
      assert.equal(await resultTime(), timestamp);

      const name = reportName("shared inspections");
      await save(name);
      await open("Report definition");
      await waitFor(() => document.querySelector(".report-definition[open]").innerText.includes("Inspection identifier"));
      await reopen(name);
      sql(`UPDATE rowframe_catalog.inspections SET reading = 4.125 WHERE inspection_id = ${inspectionId}`);
      await button("Refresh saved report");
      await resultTime(timestamp);
      assert.equal(await gridValue(inspectionKey, column9, share), reference(`inspection_id = ${inspectionId}`));
      assert.equal(await gridValue(rootPath, rootPath, share), "1.0000");
      assert.deepEqual(await rowOrder(), [site7, site8]);
    } finally {
      sql(`UPDATE rowframe_catalog.inspections SET reading = 2.125 WHERE inspection_id = ${inspectionId};
        DELETE FROM rowframe_catalog.inspections WHERE inspection_id = ${zeroId}`);
    }
    console.log("RF40 verified publishing, exact percent display, sorting, collapse, Exclude Zeros, and saved refresh in", browser);
  }

  async function checkQueryBudgetRecovery() {
    const table = "rowframe_calendar.rf41_budget";
    const booked = field("booked_on"), lane = field("lane");
    const month = `bucket.month.${encode("booked_on")}`;
    const name = reportName("RF41 column budget");
    const reportId = () => sql(`SELECT id FROM rowframe_reports.saved_reports WHERE workspace_id='${workspace}' AND
      owner_id='fixture-analyst' AND name='${name}'`);
    const recovery = '[aria-label="Reduce the pivot size"]';
    const total = async () => await gridValue(rootPath, rootPath, "row-count") ?? await gridValue("[]", "[]", "row-count");
    const assertOverBudget = async (timestamp) => {
      await visible("The pivot exceeds a query limit.");
      await visible("limit of 100 column paths");
      await waitFor((selector) => !!document.querySelector(selector), recovery);
      assert.equal(await resultTime(), timestamp);
    };
    sql(`CREATE TABLE ${table} (booked_on DATE PRIMARY KEY, lane INT NOT NULL);
      INSERT INTO ${table} WITH RECURSIVE days (n) AS (SELECT 0 UNION ALL SELECT n + 1 FROM days WHERE n < 96)
      SELECT DATE_ADD('2024-01-01', INTERVAL n DAY), n MOD 2 FROM days;
      GRANT SELECT ON ${table} TO 'rowframe_query'@'127.0.0.1'`);
    try {
      await navigate(app + "/");
      await keyboardOpen("rf41_budget", table);
      await addColumn(lane);
      await addColumn(booked);
      await addMeasure("row-count");
      await open("Field estimates");
      await choose("Choose fields to estimate", booked);
      await button("Estimate fields");
      await visible("Sample preview.");
      await run();
      let timestamp = await resultTime();
      assert.equal(await total(), "97");
      await save(name);
      const original = reportId();
      assert.match(original, /^[a-f0-9-]{36}$/);

      sql(`INSERT INTO ${table} VALUES ('2024-04-07', 1)`);
      await button("Refresh saved report");
      await assertOverBudget(timestamp);
      await waitFor(() => !!document.querySelector(".pivot-results table"));
      assert.equal(await total(), "97");

      await button("Move booked_on to Rows");
      assert.deepEqual((await draft()).rows, [booked]);
      await run();
      timestamp = await resultTime(timestamp);
      assert.equal(await total(), "98");
      await arrange("rows", booked, "columns");
      await run();
      await assertOverBudget(timestamp);

      await button("Use booked_on (Month)");
      assert.deepEqual((await draft()).columns, [lane, month]);
      await run();
      timestamp = await resultTime(timestamp);
      assert.equal(await total(), "98");
      await click(`${chip("columns", month)} button[aria-label^="Remove "]`);
      await addColumn(booked);
      await run();
      await assertOverBudget(timestamp);

      await button("Filter booked_on");
      await choose("Operator", "lessThanOrEqual");
      await fill("Value", "2024-04-06");
      await button("Apply filter");
      await run();
      timestamp = await resultTime(timestamp);
      assert.equal(await total(), "97");
      await save(name);
      assert.equal(reportId(), original);
      await button("Refresh saved report");
      await resultTime(timestamp);
      assert.equal(await total(), "97");
    } finally {
      sql(`DROP TABLE ${table}`);
    }
    console.log("RF41 verified budget recovery, retained results, date coarsening, axis moves, and saved-report refresh in", browser);
  }

  async function chooseByKeyboard(selector, key) {
    await focus(selector);
    await pressKey(key);
  }

  async function clickRunButton() {
    // SafariDriver did not deliver native clicks on the scrolled form. Verify button activation in the DOM.
    if (browser === "safari") return click(runSelector);
    await waitFor((selector) => {
      const element = document.querySelector(selector);
      if (!element || element.disabled) return false;
      element.scrollIntoView({ block: "center", inline: "nearest", behavior: "instant" });
      return true;
    }, runSelector);
    const point = await waitFor((selector) => {
      const element = document.querySelector(selector);
      if (!element || element.disabled) return false;
      const box = element.getBoundingClientRect();
      const x = Math.round(box.x + box.width / 2), y = Math.round(box.y + box.height / 2);
      return element.contains(document.elementFromPoint(x, y)) && { x, y };
    }, runSelector);
    await clickAt(point);
  }

  async function chooseMember(label, keyboard = false) {
    await waitFor((label, keyboard) => {
      const match = [...document.querySelectorAll(".member-choices label")].find((item) => item.textContent === label);
      if (!match || match.control.disabled) return false;
      if (keyboard) match.control.focus();
      else if (!match.control.checked) match.control.click();
      return true;
    }, label, keyboard);
    if (keyboard) await pressKey(" ");
  }

  async function drag(from, to, before = false) {
    if (!dragBetween) {
      // SafariDriver's pointer sequence starts a drag but does not deliver the drop on this fixture.
      return waitFor((from, to, before) => {
        const source = document.querySelector(from);
        const target = document.querySelector(to);
        if (!source || !target) return false;
        const { top, height } = target.getBoundingClientRect();
        const dataTransfer = new DataTransfer();
        const options = { bubbles: true, cancelable: true, dataTransfer, clientY: top + height * (before ? 0.2 : 0.5) };
        source.dispatchEvent(new DragEvent("dragstart", options));
        target.dispatchEvent(new DragEvent("dragover", options));
        target.dispatchEvent(new DragEvent("drop", options));
        source.dispatchEvent(new DragEvent("dragend", options));
        return true;
      }, from, to, before);
    }
    const points = await waitFor((from, to, before) => {
      const source = document.querySelector(from);
      const target = document.querySelector(to);
      if (!source || !target) return false;
      source.scrollIntoView({ block: "nearest", inline: "nearest" });
      target.scrollIntoView({ block: "nearest", inline: "nearest" });
      const point = (element, height) => {
        const box = element.getBoundingClientRect();
        return { x: Math.round(box.left + box.width / 2), y: Math.round(box.top + box.height * height) };
      };
      return [point(source, 0.5), point(target, before ? 0.2 : 0.5)];
    }, from, to, before);
    await dragBetween(...points);
  }

  async function checkPivotNavigation() {
    const fixture = "rowframe_catalog.rf32_navigation";
    const rowGroup = field("row_group");
    const columnGroup = field("column_group");
    const dataCell = ".pivot-results [data-cell-row]";
    const activeCell = dataCell + '[tabindex="0"]';
    const renderer = ".pivot-results [data-pivot-renderer]";
    const groupToggle = (axis, key) => `${renderer} .pivot-toggle[data-axis="${axis}"][data-path-key="${key}"]`;
    const position = (row, column) => `${dataCell}[data-cell-row="${row}"][data-cell-column="${column}"]`;
    const exactMeasures = "SUM(sample_value), MIN(sample_value), COUNT(DISTINCT customer_id)";
    const metricIDs = ["sum." + encode("sample_value"), "min." + encode("sample_value"), "distinctCount." + encode("customer_id")];
    sql(`CREATE TABLE ${fixture} (
      id INT PRIMARY KEY, row_group INT, row_item CHAR(2), column_group INT, column_item CHAR(2),
      sample_value DECIMAL(21, 2), customer_id INT, wide_row INT
    )`);
    try {
      sql(`INSERT INTO ${fixture}
        WITH RECURSIVE items (id) AS (SELECT 1 UNION ALL SELECT id + 1 FROM items WHERE id < 48)
        SELECT id, (id - 1) DIV 8 + 1, LPAD(id, 2, '0'), (id - 1) DIV 8 + 1, LPAD(id, 2, '0'),
          IF(id = 1, 9007199254740993.01, IF(id = 48, NULL, id)), id MOD 4, (id - 1) MOD 11 + 1
        FROM items;
        GRANT SELECT ON ${fixture} TO 'rowframe_query'@'127.0.0.1'`);
      await navigate(app + "/");
      await keyboardOpen("rf32_navigation", fixture);
      for (const id of [rowGroup, field("row_item")]) await addRow(id);
      for (const id of [columnGroup, field("column_item")]) await addColumn(id);
      for (const id of metricIDs) await addMeasure(id);

      async function measureGrid() {
        await waitFor(() => !!document.querySelector(".pivot-results"));
        await evaluate(() => {
          window.rf32Paint = null;
          let start;
          let submitted;
          document.querySelector(".report-builder").addEventListener("submit", () => { submitted = performance.now(); }, { once: true });
          const isPivot = (response) => /\/api\/v1\/pivots\/[^/]+$/.test(new URL(response.url).pathname);
          const originalJson = Response.prototype.json;
          const originalText = Response.prototype.text;
          Response.prototype.json = async function () {
            const body = await originalJson.call(this);
            if (isPivot(this) && body.status === "completed") start = performance.now();
            return body;
          };
          Response.prototype.text = async function () {
            const body = await originalText.call(this);
            if (isPivot(this) && body.includes('"completed"')) start = performance.now();
            return body;
          };
          const observer = new MutationObserver(() => {
            const grid = document.querySelector(".pivot-results [data-pivot-renderer]");
            if (start === undefined || !grid?.querySelector("[data-cell-row]")) return;
            observer.disconnect();
            Response.prototype.json = originalJson;
            Response.prototype.text = originalText;
            requestAnimationFrame(() => {
              const role = grid.querySelector('[role="grid"]');
              role.getBoundingClientRect();
              window.rf32Paint = {
                mode: grid.dataset.pivotRenderer, ms: Math.round((performance.now() - start) * 10) / 10,
                queryMs: submitted === undefined ? null : Math.round((start - submitted) * 10) / 10,
                mounted: grid.querySelectorAll("[data-cell-row]").length,
                elements: grid.querySelectorAll("*").length,
                logicalRows: Number(role.getAttribute("aria-rowcount")) - 3,
                logicalColumns: Number(role.getAttribute("aria-colcount")) - 1,
              };
            });
          });
          observer.observe(document.querySelector(".pivot-results"), { childList: true, subtree: true });
        });
        await run();
        return waitFor(() => window.rf32Paint);
      }

      async function cellFocus(row, column) {
        const selector = position(row, column);
        try {
          await until(() => evaluate((selector) => document.activeElement.matches(selector), selector),
            `Waiting for cell (${row}, ${column}) to have focus`, 2500);
        } catch (error) {
          const focused = await evaluate(() => ({
            row: document.activeElement.dataset.cellRow, column: document.activeElement.dataset.cellColumn,
            name: document.activeElement.getAttribute("aria-label"),
          }));
          throw new Error(error.message + " Actual focus " + JSON.stringify(focused), { cause: error });
        }
      }

      async function cornerRange() {
        await focus(activeCell);
        await pressKey("Home", { control: true });
        await pressKey("ArrowDown");
        await cellFocus(1, 0);
        const accessible = await focusedAccessibility();
        assert.equal(accessible.role, "gridcell");
        assert.match(accessible.name, /Row 2 of .*row_group 1, row_item 01.*Column 1 of .*column_group 1, column_item 01.*Sum of sample_value/);
        await pressKey("ArrowRight", { shift: true });
        await cellFocus(1, 1);
        await pressKey("ArrowRight", { shift: true });
        await cellFocus(1, 2);
        await pressKey("ArrowDown", { shift: true });
        await cellFocus(2, 2);
        return clipboard();
      }

      const large = await measureGrid();
      assert.equal(large.mode, "virtual");
      assert.equal(large.logicalRows * large.logicalColumns, 9075);
      assert.ok(large.mounted < 300, JSON.stringify(large));
      const virtualCorner = await cornerRange();
      assert.equal(virtualCorner, sql(`SELECT ${exactMeasures} FROM ${fixture} WHERE id=1`) + "\n\t\t");
      await pressKey("Home", { control: true });
      await cellFocus(0, 0);
      await pressKey("ArrowDown");
      await cellFocus(1, 0);
      await pressKey("End", { control: true, shift: true });
      const far = position(large.logicalRows - 1, large.logicalColumns - 1);
      await focusIs(far);
      const farAccessibility = await focusedAccessibility();
      assert.equal(farAccessibility.role, "gridcell");
      assert.match(farAccessibility.name, /Row 55 of 55, Grand total\. Column 165 of 165, Total\. Distinct count of customer_id: 4/);
      const copied = (await clipboard()).split("\n");
      assert.equal(copied.length, 54);
      assert.ok(copied.every((line) => line.split("\t").length === 165));
      assert.equal(copied.at(-1).split("\t").slice(-3).join("\t"), sql(`SELECT ${exactMeasures} FROM ${fixture}`));
      const geometry = await evaluate((selector) => {
        const grid = document.querySelector(selector);
        const active = document.activeElement;
        const cell = active.getBoundingClientRect();
        const edge = grid.getBoundingClientRect();
        const corner = grid.querySelector(".virtual-pivot-corner").getBoundingClientRect();
        const heading = grid.querySelector(`.virtual-column-measure[aria-colindex="${active.getAttribute("aria-colindex")}"]`).getBoundingClientRect();
        const rowLabel = active.closest('[role="row"]').querySelector(".virtual-row-label").getBoundingClientRect();
        const aligned = cell.top >= corner.bottom - 1 && cell.left >= corner.right - 1 &&
          cell.right <= edge.left + grid.clientWidth + 2 && cell.bottom <= edge.top + grid.clientHeight + 2 &&
          Math.abs(heading.left - cell.left) < 1 && Math.abs(rowLabel.top - cell.top) < 1 &&
          Math.abs(rowLabel.left - corner.left) < 1;
        const left = grid.scrollLeft;
        const top = grid.scrollTop;
        grid.scrollTop = 0;
        grid.scrollLeft = 0;
        return { aligned, left, top, corner: [corner.left - edge.left, corner.top - edge.top] };
      }, renderer);
      assert.equal(geometry.aligned, true);
      assert.ok(geometry.left > 0 && geometry.top > 0);
      await waitFor((selector) => !!document.querySelector(selector), position(0, 0));
      const beforeResize = await evaluate((renderer, cells) => {
        const grid = document.querySelector(renderer);
        const mounted = document.querySelectorAll(cells).length;
        grid.style.maxWidth = Math.floor(grid.clientWidth * 0.55) + "px";
        grid.style.maxHeight = Math.floor(grid.clientHeight * 0.58) + "px";
        return mounted;
      }, renderer, dataCell);
      await waitFor((selector, mounted) => document.querySelectorAll(selector).length < mounted, dataCell, beforeResize);
      await focusIs(far);
      assert.equal(await evaluate((selector, before) => {
        const grid = document.querySelector(selector);
        grid.scrollTop = 300;
        grid.scrollLeft = 600;
        const edge = grid.getBoundingClientRect();
        const corner = grid.querySelector(".virtual-pivot-corner").getBoundingClientRect();
        const overhang = Number.parseFloat(grid.style.getPropertyValue("--pivot-head-overhang")) || 0;
        return Math.abs(corner.left - edge.left - before[0]) < 1 &&
          Math.abs(corner.top - edge.top - before[1] + overhang) < 1;
      }, renderer, geometry.corner), true);
      assert.equal(await clipboard(), copied.join("\n"));
      await pressKey("ArrowUp");
      for (let step = 0; step < 6; step += 1) await pressKey("ArrowLeft");
      await cellFocus(large.logicalRows - 2, large.logicalColumns - 7);
      const distantAccessibility = await focusedAccessibility();
      assert.equal(distantAccessibility.role, "gridcell");
      assert.match(distantAccessibility.name, /row_group 6, row_item 48.*column_group 6, column_item 48.*Distinct count of customer_id: 1/);
      console.log("RF37 accessibility", JSON.stringify({ far: farAccessibility, detail: distantAccessibility }));
      await pressKey("Home", { control: true });
      await pressKey("ArrowDown");
      await focusIs(position(1, 0));
      const rowParent = pathKey([rowGroup, "1"]);
      const colParent = pathKey([columnGroup, "1"]);
      const activeRow = () => evaluate(() => document.activeElement.closest("[data-row-key]")?.dataset.rowKey);
      const detailRow = await activeRow();
      const rowToggle = groupToggle("rows", rowParent);
      const collapsePoint = await waitFor((region, toggle) => {
        const grid = document.querySelector(region);
        grid.scrollTop = 0;
        grid.scrollLeft = 0;
        grid.scrollIntoView({ block: "center", inline: "nearest" });
        const button = document.querySelector(toggle);
        const box = button.getBoundingClientRect();
        const x = Math.round(box.left + box.width / 2);
        const y = Math.round(box.top + box.height / 2);
        return button.contains(document.elementFromPoint(x, y)) && { x, y };
      }, renderer, rowToggle);
      if (browser === "safari") {
        const keptFocus = await evaluate((selector) => {
          const button = document.querySelector(selector);
          const pointerDown = new PointerEvent("pointerdown", {
            button: 0, buttons: 1, pointerType: "mouse", isPrimary: true, bubbles: true, cancelable: true,
          });
          const keptFocus = !button.dispatchEvent(pointerDown);
          button.click();
          return keptFocus;
        }, rowToggle);
        assert.equal(keptFocus, true);
      } else {
        await clickAt(collapsePoint);
      }
      await waitFor((selector) => document.querySelector(selector)?.getAttribute("aria-expanded") === "false", rowToggle);
      await cellFocus(0, 0);
      assert.equal(await activeRow(), rowParent);
      await click(groupToggle("rows", rowParent));
      assert.equal(await activeRow(), detailRow);
      const detailColumn = await evaluate(() => document.activeElement.dataset.columnKey);
      await click(groupToggle("columns", colParent));
      assert.equal(await evaluate(() => document.activeElement.dataset.columnKey), colParent);
      await click(groupToggle("columns", colParent));
      assert.equal(await evaluate(() => document.activeElement.dataset.columnKey), detailColumn);
      await open("Display options");
      await choose("Measures on", "rows");
      assert.equal(await evaluate((selector, id) => document.querySelector(selector)?.dataset.measureId === id,
        activeCell, metricIDs[0]), true);
      await choose("Measures on", "columns");

      await select("[aria-label='Add filter field']", rowGroup);
      await choose("Operator", "lessThanOrEqual");
      await fill("Value", "2");
      await button("Apply filter");
      const small = await measureGrid();
      assert.equal(small.mode, "table");
      assert.equal(small.logicalRows * small.logicalColumns, 1083);
      assert.equal(small.mounted, 1083);
      assert.equal(await cornerRange(), virtualCorner);
      await click(position(1, 0));
      await cellFocus(1, 0);
      await evaluate((selector) => document.querySelector(selector)
        .dispatchEvent(new MouseEvent("click", { bubbles: true, shiftKey: true })), position(2, 2));
      await cellFocus(2, 2);
      assert.equal(await clipboard(), virtualCorner);
      console.log("RF32 fixture paint (completed response to first layout)", JSON.stringify({ small, large }));

      for (const [mode, entry] of [
        ["table", process.env.ROWFRAME_RF32_BENCH_TABLE],
        ["virtual", process.env.ROWFRAME_RF32_BENCH_VIRTUAL],
      ]) {
        if (!entry) continue;
        assert.match(entry, /^\/assets\/[\w-]+\.js$/);
        for (const [groups, logicalCells] of [[2, 1083], [3, 2352], [6, 9075]]) {
          // Each bundle restores the same tab draft, with only the size of the SQL fixture selection varying.
          await evaluate((entry, groups) => {
            const draftKey = "rowframe:unsaved-report:v1";
            const saved = JSON.parse(sessionStorage.getItem(draftKey));
            const active = saved.drafts?.[saved.active] ?? saved.drafts?.[0] ?? saved;
            active.draft.filters[0].value.text = String(groups);
            sessionStorage.setItem(draftKey, JSON.stringify(saved));
            const root = document.createElement("div");
            root.id = "root";
            document.getElementById("root").replaceWith(root);
            const script = document.createElement("script");
            script.type = "module";
            script.src = entry + "?groups=" + groups;
            document.body.append(script);
          }, entry, groups);
          const samples = [];
          for (let attempt = 0; attempt < 3; attempt += 1) samples.push(await measureGrid());
          assert.ok(samples.every((sample) => sample.mode === mode && sample.logicalRows * sample.logicalColumns === logicalCells));
          console.log("RF32 benchmark", JSON.stringify({ browser, mode, groups, samples }));
        }
      }
      if (process.env.ROWFRAME_RF37_BENCHMARK === "1") {
        await benchmarkGrid({ browser, app, wideRow: field("wide_row"), evaluate, navigate, waitFor, measureGrid, rendererMemory });
      }

      await save(reportName("grid navigation"));
    } finally {
      sql(`DROP TABLE ${fixture}`);
    }
    console.log("Verified virtual windowing, keyboard focus and selection, accessibility labels, and exact TSV in both renderers.");
  }

  async function checkHierarchyDisplay() {
    const fixture = "rowframe_catalog.rf31_samples";
    const tableName = "rf31_samples";
    const amount = "sum." + encode("sample_value");
    const customers = "distinctCount." + encode("customer_id");
    const rowKey = (group, item) => pathKey([field("row_group"), String(group)],
      ...(item === undefined ? [] : [[field("row_item"), String(item)]]));
    const columnKey = (group, item) => pathKey([field("column_group"), String(group)],
      ...(item === undefined ? [] : [[field("column_item"), String(item)]]));
    sql(`CREATE TABLE ${fixture} (
      id INT PRIMARY KEY, row_group INT, row_item INT, column_group INT, column_item INT,
      sample_value DECIMAL(21, 2), customer_id INT
    )`);
    try {
      sql(`INSERT INTO ${fixture} VALUES
        (1, 10, 1, 10, 1, 9007199254740993.01, 101), (2, 10, 2, 20, 2, -1.00, 101),
        (3, 20, 3, 10, 1, 9007199254740992.02, 101), (4, 30, 4, 30, 3, 0.00, NULL),
        (5, 40, 5, 40, 4, NULL, NULL), (6, 10, 1, 20, 2, 0.00, NULL);
        GRANT SELECT ON ${fixture} TO 'rowframe_query'@'127.0.0.1'`);
      await navigate(app + "/");
      await keyboardOpen(tableName, fixture);
      await addRow(field("row_group"));
      await addRow(field("row_item"));
      await addColumn(field("column_group"));
      await addColumn(field("column_item"));
      await addMeasure(amount);
      await addMeasure(customers);
      await run();
      await waitFor((selector) => !!document.querySelector(selector), rowPath(rowKey(10, 1)));
      await open("Sort and totals");
      await choose("Sort row_group", "desc:" + amount);
      const known = sql(`SELECT row_group, SUM(sample_value) AS total_value FROM ${fixture} GROUP BY row_group
        ORDER BY total_value IS NULL, total_value DESC, row_group`).split("\n")
        .map((line) => rowKey(Number(line.split("\t")[0])));
      const sortedPaths = () => evaluate(() => [...document.querySelectorAll('.pivot-results tbody[data-row-kind="subtotal"]')]
        .map((body) => body.dataset.rowKey));
      assert.deepEqual(await sortedPaths(), known);
      await choose("Sort column_group", "desc:" + amount);
      const knownColumns = sql(`SELECT column_group, SUM(sample_value) AS total_value FROM ${fixture} GROUP BY column_group
        ORDER BY total_value IS NULL, total_value DESC, column_group`).split("\n")
        .map((line) => columnKey(Number(line.split("\t")[0])));
      assert.deepEqual(await evaluate(() => [...document.querySelectorAll('.pivot-results thead [data-column-header="branch"]')]
        .map((header) => header.dataset.pathKey)), knownColumns);
      const distinct = sql(`SELECT COUNT(DISTINCT customer_id) FROM ${fixture}`);
      const sum = sql(`SELECT SUM(sample_value) FROM ${fixture}`);
      const subtotal = sql(`SELECT SUM(sample_value) FROM ${fixture} WHERE row_group=10 AND column_group=10`);
      assert.equal(await gridValue(rowKey(10), columnKey(10), amount), subtotal);
      assert.equal(await gridValue(rowKey(30, 4), columnKey(30, 3), amount), "0.00");
      assert.equal(await gridValue(rowKey(40, 5), columnKey(40, 4), amount), "NULL");
      assert.equal(await gridValue(rowKey(40, 5), columnKey(10, 1), amount), "missing");
      await open("Display options");
      await setChecked("Exclude zeros", true);
      for (const axis of ["columns", "rows"]) {
        await choose("Measures on", axis);
        assert.deepEqual(await sortedPaths(), known);
        assert.equal(await gridValue(rowKey(30, 4), columnKey(30, 3), amount), null);
        assert.equal(await evaluate((row, column) => !document.querySelector(row) && !document.querySelector(column),
          rowPath(rowKey(30, 4)), columnPath(columnKey(30, 3))), true);
        assert.equal(await gridValue(rowKey(30), columnKey(30), amount), "0.00");
        assert.equal(await gridValue(rowKey(10, 1), columnKey(20, 2), amount), "0.00");
        assert.equal(await gridValue(rowKey(40, 5), columnKey(40, 4), amount), "NULL");
        assert.equal(await gridValue(rootPath, rootPath, customers), distinct);
        assert.equal(await gridValue(rootPath, rootPath, amount), sum);
        assert.equal(await gridValue(rowKey(10), columnKey(10), amount), subtotal);
      }

      const frozen = await evaluate(() => {
        const scroll = document.querySelector(".pivot-results .table-scroll");
        scroll.style.maxWidth = "350px";
        scroll.style.maxHeight = "160px";
        const head = scroll.querySelector("thead");
        const row = scroll.querySelector("tbody .pivot-row-label");
        const measure = scroll.querySelector("tbody .measure-row-label");
        const before = [head.getBoundingClientRect().top, row.getBoundingClientRect().left, measure.getBoundingClientRect().left];
        scroll.scrollLeft = 100;
        scroll.scrollTop = 100;
        const after = [head.getBoundingClientRect().top, row.getBoundingClientRect().left, measure.getBoundingClientRect().left];
        scroll.scrollLeft = 0;
        scroll.scrollTop = 0;
        scroll.style.maxWidth = "";
        scroll.style.maxHeight = "";
        return before.every((value, index) => Math.abs(value - after[index]) < 1);
      });
      assert.equal(frozen, true, "Column headings and both row headers stay frozen");

      // Published fixture measures support all rollups. Simulate a limited declaration on the live result.
      await evaluate(() => {
        const original = window.fetch;
        window.fetch = async (...args) => {
          const response = await original(...args);
          if (!/\/api\/v1\/pivots\/[^/]+$/.test(new URL(response.url).pathname) || !response.ok) return response;
          const body = await response.clone().json();
          const result = body.result;
          if (!result?.hierarchy) return response;
          result.hierarchy.measureRollups[1] = ["rowTotal"];
          for (const group of [...result.totals, ...result.hierarchy.subtotals]) {
            if (group.rowLevel < 2) group.values[1] = null;
          }
          return new Response(JSON.stringify(body), { headers: { "Content-Type": "application/json" } });
        };
        // The API client captures fetch when it loads. Reopen the tab draft with the fixture transport installed.
        const entry = new URL(document.querySelector('script[type="module"][src]').src);
        entry.searchParams.set("fixture", "rollups");
        const root = document.createElement("div");
        root.id = "root";
        document.getElementById("root").replaceWith(root);
        const script = document.createElement("script");
        script.type = "module";
        script.src = entry;
        document.body.append(script);
      });
      try {
        await run();
        await waitFor(() => !!document.querySelector(".pivot-results .unsupported-cell"));
        for (const axis of ["rows", "columns"]) {
          await choose("Measures on", axis);
          assert.equal(await gridValue(rowKey(10), columnKey(10), customers), "unsupported");
          assert.equal(await gridValue(rootPath, rootPath, customers), "unsupported");
          assert.equal(await gridValue(rowKey(10, 1), columnKey(10), customers), "1");
          assert.equal(await gridValue(rowKey(40, 5), columnKey(40, 4), amount), "NULL");
          assert.equal(await gridValue(rootPath, rootPath, amount), sum);
        }
      } finally {
        await navigate(app + "/");
      }
    } finally {
      sql(`DROP TABLE ${fixture}`);
    }
    console.log("Verified nested headers, exact SQL sort and totals, frozen headers, zero suppression, and unavailable rollups in both measure layouts.");
  }

  const orderDetailsSQL = "SELECT customer_number, product_line_id, SUM(line_amount), COUNT(*) FROM rowframe_fixture.approved_order_details " +
    "GROUP BY customer_number, product_line_id";
  const inspectionSQL = "SELECT inspection_id, SUM(reading), COUNT(*) FROM rowframe_catalog.inspections " +
    "WHERE BINARY reference = 'West' GROUP BY inspection_id";

  async function checkRefreshAll() {
    const lines = reportName("RF36 lines");
    const orders = reportName("RF36 orders");
    const copy = reportName("RF36 orders copy");
    const dirty = reportName("RF36 unsaved orders");
    const openTab = (name) => waitFor((name) => {
      const tab = [...document.querySelectorAll(".open-reports li > div:first-child button")]
        .find((button) => button.textContent === name && !button.disabled);
      if (!tab) return false;
      tab.click();
      return tab.getAttribute("aria-current") === "true";
    }, name);
    const status = (name, text, after) => waitFor((name, text, after) => {
      const tab = [...document.querySelectorAll(".open-reports li")].find((item) => item.querySelector("button").textContent === name);
      const status = tab?.querySelector("[role=status]");
      if (!status?.textContent.startsWith(text)) return false;
      const time = status.querySelector("time")?.dateTime;
      return !after || (time && time > after) ? { time: time ?? null } : false;
    }, name, text, after ?? null);
    const duplicate = async (name) => {
      await button("Duplicate report");
      await fill("New report name", name);
      await click(".report-action-dialog[open] button[type=submit]");
      await visible("Report duplicated.");
      await openTab(name);
    };
    const idFor = (name) => sql(`SELECT id FROM rowframe_reports.saved_reports WHERE workspace_id='${workspace}'
      AND owner_id='fixture-analyst' AND name='${name}'`);
    const watchedRefreshes = () => evaluate(() => JSON.parse(sessionStorage.getItem("rf42-refresh-starts") ?? "[]"));
    const watchRefreshes = () => evaluate(() => {
      sessionStorage.setItem("rf42-refresh-starts", "[]");
      const original = window.fetch;
      window.fetch = (input, init) => {
        const url = new URL(input instanceof Request ? input.url : input, location.href);
        const match = /^\/api\/v1\/reports\/([^/]+)\/refresh$/.exec(url.pathname);
        if (match && (init?.method ?? (input instanceof Request ? input.method : "GET")) === "POST") {
          const ids = JSON.parse(sessionStorage.getItem("rf42-refresh-starts") ?? "[]");
          sessionStorage.setItem("rf42-refresh-starts", JSON.stringify([...ids, match[1]]));
        }
        return original(input, init);
      };
    });

    await navigate(app + "/");
    await keyboardOpen("order details", "Order details");
    await addRow("customer");
    await addMeasure("row-count");
    await displayIDs();
    await save(lines);
    await button("Browse datasets");
    await fill("Search datasets", "");
    await keyboardOpen("orders", "Orders");
    await addRow("customer");
    await addMeasure("row-count");
    await activate("#report-input-selected-customer");
    await fill("Search members by ID or label", "Twin Models");
    await chooseMember("Twin Models (124)", true);
    await chooseMember("Twin Models (141)");
    await button("Apply input");
    await displayIDs();
    await save(orders);
    await duplicate(copy);
    await duplicate(dirty);
    await addColumn("status");
    const dirtyDraft = await draft();
    await visible("Unsaved changes");
    await button("Close report");
    await visible(`Discard unsaved changes to “${dirty}” and close it?`);
    await click(".report-action-dialog[open] button[type=button]");
    assert.deepEqual(await draft(), dirtyDraft);

    await button("Refresh All");
    const initialLines = (await status(lines, "Succeeded")).time;
    const initialOrders = (await status(orders, "Succeeded")).time;
    const initialCopy = (await status(copy, "Succeeded")).time;
    assert.ok(initialLines && initialOrders && initialCopy);
    assert.equal(await evaluate(() => !!document.querySelector(".pivot-results time")), false);
    assert.deepEqual(await draft(), dirtyDraft);

    sql("INSERT INTO rowframe_fixture_cases.orderdetails VALUES (18446744073709551036, 124, 12, 2.00);" +
      "INSERT INTO rowframe_fixture_cases.orders VALUES (18446744073709551036, 124, 1)");
    try {
      await withLockedOrderDetails(async () => {
        await button("Refresh All");
        await status(lines, "Refreshing");
        await status(orders, "Refreshing");
        await status(copy, "Queued");
        await click(`[aria-label="Cancel refresh for ${lines}"]`);
        await status(lines, "Cancelled");
        await status(orders, "Refreshing");
      }, true);
      await openTab(lines);
      assert.equal(await resultTime(), initialLines);
      await status(orders, "Succeeded", initialOrders);
      await status(copy, "Succeeded", initialCopy);
      await openTab(orders);
      const ordersSQL = "SELECT customer_number, COUNT(*) FROM rowframe_fixture.approved_orders " +
        "WHERE customer_number IN (124, 141) GROUP BY customer_number";
      await compareGrid(ordersSQL, 1, false);
      await openTab(lines);
      const previousLinesQuery = await capturedRefresh();
      const freshLines = await resultTime(initialLines);
      const detailsSQL = "SELECT customer_number, COUNT(*) FROM rowframe_fixture.approved_order_details GROUP BY customer_number";
      await compareGrid(detailsSQL, 1, false);
      const freshLinesGrid = await evaluate(() => document.querySelector(".pivot-results table").innerText);
      await evictCompletedQuery(previousLinesQuery);

      await withLockedOrderDetails(async () => {
        await button("Refresh All");
        await status(lines, "The query timed out.");
        await visible("Showing the previous result.");
        assert.equal(await resultTime(), freshLines);
        assert.equal(await evaluate(() => document.querySelector(".pivot-results table").innerText), freshLinesGrid);
        await status(orders, "Succeeded", initialOrders);
        await status(copy, "Succeeded", initialCopy);
      });

      const beforeSupersession = (await status(orders, "Succeeded")).time;
      await withLockedOrderDetails(async () => {
        await button("Refresh All");
        await status(lines, "Refreshing");
        await status(orders, "Refreshing");
        await run();
        await status(lines, "Running");
        await status(orders, "Refreshing");
        await openTab(orders);
      }, true);
      await status(lines, "Succeeded", freshLines);
      await status(orders, "Succeeded", beforeSupersession);
      await compareGrid(ordersSQL, 1, false);
      await status(copy, "Succeeded");

      await openTab(dirty);
      assert.deepEqual(await draft(), dirtyDraft);
      assert.equal(await evaluate(() => !!document.querySelector(".pivot-results time")), false);

      const activeIds = [idFor(lines), idFor(orders)].sort();
      const assertOnlyRunningReportsSent = async () => assert.deepEqual((await watchedRefreshes()).sort(), activeIds);
      await watchRefreshes();
      await withLockedOrderDetails(async () => {
        await button("Refresh All");
        await status(lines, "Refreshing");
        await status(orders, "Refreshing");
        await status(copy, "Queued");
        await assertOnlyRunningReportsSent();
        await button("Sign out");
        await waitFor(() => !!document.querySelector(".sign-in-form") && !document.querySelector(".open-reports"));
      }, true);
      await assertOnlyRunningReportsSent();

      await signIn("fixture-analyst", workspace);
      for (const [index, name] of [lines, orders, copy].entries()) {
        if (index > 0) await button("Browse datasets");
        await select(".report-pickers label select", idFor(name));
        await openTab(name);
      }
      await watchRefreshes();
      await button("Switch workspace");
      await select("#sign-in-workspace", otherWorkspace);
      await withLockedOrderDetails(async () => {
        await button("Refresh All");
        await status(copy, "Queued");
        await status(lines, "Refreshing");
        await status(orders, "Refreshing");
        await assertOnlyRunningReportsSent();
        await click(".sign-in-form button");
        await waitFor(() => !!document.querySelector('button[name="account"]'));
      }, true);
      await finishSignIn("fixture-analyst");
      await assertOnlyRunningReportsSent();
    } finally {
      sql("DELETE FROM rowframe_fixture_cases.orderdetails WHERE order_number=18446744073709551036;" +
        "DELETE FROM rowframe_fixture_cases.orders WHERE order_number=18446744073709551036");
    }
    console.log("Verified Refresh All retains the verified grid after eviction and timeout, and drops queued work on sign-out or workspace switch.");
  }

  let pagingCreated = false;
  let pagingGranted = false;
  try {
    await navigate(app + "/");
    await signIn("fixture-restricted", "fixture");
    await checkCalculationWorkflow(true);
    await button("Sign out");
    await signIn("fixture-restricted", "fixture");
    await keyboardOpen("order details", "Order details");
    await addRow("customer");
    const values = await waitFor(() => [...(document.querySelector("[aria-label='Add measure']")?.options ?? [])]
      .map(({ value }) => value).filter(Boolean));
    assert.deepEqual(values, ["row-count", "percent.row-count", "distinct-count-customer"]);
    await addMeasure("row-count");
    await addMeasure("percent.row-count");
    await displayIDs();
    await run();
    await compareGrid(`SELECT customer_number, COUNT(*), ROUND(CAST(COUNT(*) AS DECIMAL(65,20)) /
      (SELECT COUNT(*) FROM rowframe_fixture.approved_order_details WHERE customer_number IN (124, 141)), 4)
      FROM rowframe_fixture.approved_order_details WHERE customer_number IN (124, 141) GROUP BY customer_number`, 2, false);
    await button("Sign out");

    await signIn("fixture-analyst", workspace);
    await checkCalculationWorkflow(false);
    await button("Close report");
    await button("Order details");
    const searchFields = "[aria-labelledby='field-library-heading'] input";
    await focus(searchFields);
    await typeText("customer");
    await waitFor(() => document.querySelector('[data-library-id="customer"]') &&
      document.querySelector('[data-library-id="distinct-count-customer"]') && !document.querySelector('[data-library-id="product-line"]'));
    await chooseByKeyboard("[aria-label='Place Customer']", "r");
    await focusIs(`${chip("rows", "customer")} select`);
    await fill("Search fields and measures", "");
    await addRow("product-line");
    await chooseByKeyboard(`${chip("rows", "product-line")} select`, "m");
    assert.deepEqual((await draft()).rows, ["product-line", "customer"]);
    await arrange("rows", "product-line", "columns");
    await focusIs(`${chip("columns", "product-line")} select`);
    await addMeasure("row-count");
    await addMeasure("sum-line-amount");
    await chooseByKeyboard(`${chip("measures", "sum-line-amount")} select`, "m");
    const keyboardDraft = await draft();
    assert.deepEqual([keyboardDraft.rows, keyboardDraft.columns, keyboardDraft.measures],
      [["customer"], ["product-line"], ["sum-line-amount", "row-count"]]);
    await drag(library("line-amount"), zone("rows"));
    await visible("Line amount can’t be placed in Rows.");
    assert.deepEqual(await draft(), keyboardDraft);
    await activate('[aria-label="Remove Customer from Rows"]');
    await activate('[aria-label="Remove Product line from Columns"]');
    await activate('[aria-label="Remove Sum of line amount from Values"]');
    await activate('[aria-label="Remove Row count from Values"]');
    await drag(library("product-line"), zone("rows"));
    await drag(library("customer"), chip("rows", "product-line"), true);
    assert.deepEqual((await draft()).rows, ["customer", "product-line"]);
    await drag(`${chip("rows", "product-line")} > span`, zone("columns"));
    await drag(library("row-count"), zone("measures"));
    await drag(library("sum-line-amount"), `${zone("measures")} [data-placement-add]`);
    await drag(`${chip("measures", "sum-line-amount")} > span`, chip("measures", "row-count"), true);
    assert.deepEqual(await draft(), keyboardDraft);
    await displayIDs();
    await run();
    await compareGrid(orderDetailsSQL, 2, true);
    const swap = ".field-arrangement > div > .report-actions button";
    const beforeSwap = await resultTime();
    await activate(swap);
    await focusIs(swap);
    await visible("Results are out of date.");
    assert.equal(await resultTime(), beforeSwap);
    await compareGrid(orderDetailsSQL, 2, true);
    await run();
    await compareGrid("SELECT product_line_id, customer_number, SUM(line_amount), COUNT(*) FROM rowframe_fixture.approved_order_details " +
      "GROUP BY product_line_id, customer_number", 2, true);
    assert.equal(await evaluate(() => document.querySelector(".pivot-results").innerText.includes("out of date")), false);
    await activate(swap);
    assert.deepEqual([(await draft()).rows, (await draft()).columns], [["customer"], ["product-line"]]);
    await run();
    await compareGrid(orderDetailsSQL, 2, true);
    await save(reportName("order details"));
    await reopen(reportName("order details"));
    sql("INSERT INTO rowframe_fixture_cases.orderdetails VALUES (18446744073709551024, 124, 12, 0.05)");
    let previousRefresh, previousGrid;
    try {
      const previousQuery = await capturedRefresh();
      await compareGrid(orderDetailsSQL, 2, true);
      previousRefresh = await resultTime();
      previousGrid = await evaluate(() => document.querySelector(".pivot-results table").innerText);
      await evictCompletedQuery(previousQuery);
    } finally {
      sql("DELETE FROM rowframe_fixture_cases.orderdetails WHERE order_number=18446744073709551024");
    }
    await withLockedOrderDetails(async () => {
      await button("Refresh saved report");
      await visible("The query timed out.");
      await visible("Showing the previous result.");
      assert.equal(await resultTime(), previousRefresh);
      assert.equal(await evaluate(() => document.querySelector(".pivot-results table").innerText), previousGrid);
    });
    await button("Retry");
    const retriedAt = await resultTime(previousRefresh);
    await compareGrid(orderDetailsSQL, 2, true);
    assert.equal(await evaluate(() => !!document.querySelector(".pivot-results [role='alert']")), false);
    console.log("Verified the same grid and timestamp after job eviction and a Refresh timeout, then a successful Retry.");
    await withLockedOrderDetails(async () => {
      await button("Refresh saved report");
      await button("Cancel");
      await visible("Pivot cancelled.");
    });
    assert.equal(await resultTime(), retriedAt);
    await compareGrid(orderDetailsSQL, 2, true);

    await activate(swap);
    const unsaved = await draft();
    await evaluate(() => {
      void fetch("/api/v1/session", { cache: "no-store" }).then((response) => response.json()).then(({ csrfToken }) =>
        fetch("/api/v1/session/sign-out", { method: "POST", headers: { "X-CSRF-Token": csrfToken } }),
      ).then((response) => { window.rf35SessionEnded = response.status; });
    });
    await waitFor(() => window.rf35SessionEnded === 204);
    await run();
    await visible("Your session ended. Sign in again to continue.");
    await button("Sign in");
    await finishSignIn("fixture-analyst", true);
    assert.deepEqual(await draft(), unsaved);
    assert.equal(await evaluate(() => !!document.querySelector(".pivot-results time, .pivot-results table")), false);

    const savedLink = () => evaluate(() => {
      const saved = JSON.parse(sessionStorage.getItem("rowframe:unsaved-report:v1"));
      return saved?.drafts?.[saved.active]?.savedId;
    });
    const originalLink = await savedLink();
    assert.match(originalLink, /^[a-f0-9-]{36}$/);
    await evaluate(() => {
      const original = window.fetch;
      window.fetch = (request, ...args) => {
        if (request instanceof Request && request.method === "GET" && new URL(request.url).pathname === "/api/v1/reports") {
          return Promise.resolve(new Response(JSON.stringify({ code: "report_store_unavailable", message: "Fixture list unavailable." }), {
            status: 503, headers: { "Content-Type": "application/json" },
          }));
        }
        return original(request, ...args);
      };
      const entry = new URL(document.querySelector('script[type="module"][src]').src);
      entry.searchParams.set("fixture", "unavailable-report-list");
      const root = document.createElement("div");
      root.id = "root";
      document.getElementById("root").replaceWith(root);
      const script = document.createElement("script");
      script.type = "module";
      script.src = entry;
      document.body.append(script);
    });
    await visible("Unsaved draft restored.");
    await waitFor(() => document.querySelector(".dataset-browser .report-error")?.textContent.includes("Fixture list unavailable."));
    assert.equal(await savedLink(), originalLink);
    assert.deepEqual(await draft(), unsaved);
    await navigate(app + "/");
    await visible("Unsaved draft restored.");
    await activate(swap);
    await save(reportName("order details"));

    await button("Browse datasets");
    await keyboardOpen("orders", "Orders");
    await addRow("customer");
    await addMeasure("row-count");
    await activate(runSelector);
    await focusIs("#report-input-selected-customer[aria-invalid='true']");
    await visible("Apply the required report inputs before running.");
    await visible("Apply a selection for this required input.");
    await activate("#report-input-selected-customer");
    await fill("Search members by ID or label", "Twin Models");
    await chooseMember("Twin Models (124)", true);
    await chooseMember("Twin Models (141)");
    await button("Apply input");
    await focusIs("#report-input-selected-customer[aria-invalid='false']");
    assert.deepEqual((await draft()).inputs[0].values.map(({ memberId }) => memberId), ["124", "141"]);
    await displayIDs();
    await run();
    await compareGrid("SELECT customer_number, COUNT(*) FROM rowframe_fixture.approved_orders " +
      "WHERE customer_number IN (124, 141) GROUP BY customer_number", 1, false);
    await addRow("order-number");
    await addColumn("status");
    await addColumn("customer-name");
    await select("[aria-label='Add filter field']", "order-number");
    await choose("Operator", "between");
    await fill("Start", "1");
    await fill("End", "9007199254740993");
    await button("Apply filter");
    await run();
    const customerIds = ["124", "141"];
    const customerPaths = customerIds.map((id) => pathKey(["customer", id]));
    const shipped = pathKey(["status", "1"]);
    const customerOrderNumbers = `${gridSelector} tbody[data-row-kind="detail"] .member-id`;
    const rowToggle = `${rowPath(customerPaths[0])} .pivot-toggle`;
    const columnToggle = `${columnPath(shipped)} .pivot-toggle`;
    await waitFor((selector) => !!document.querySelector(selector), rowToggle);
    const branches = () => evaluate(() => [...document.querySelectorAll('.pivot-results tbody[data-row-kind="subtotal"]')]
      .map((row) => [row.dataset.rowKey, row.querySelector(".member-label").textContent, row.querySelector(".member-id").textContent]));
    assert.deepEqual(await branches(), customerPaths.map((key, index) => [key, "Twin Models", customerIds[index]]));
    const scopeSQL = " FROM rowframe_fixture.approved_orders WHERE customer_number IN (124, 141)";
    const rowSubtotal = sql("SELECT COUNT(*)" + scopeSQL + " AND customer_number=124 AND status_id=1");
    const grandTotal = sql("SELECT COUNT(*)" + scopeSQL);
    assert.equal(await gridValue(customerPaths[0], shipped, "row-count"), rowSubtotal);
    assert.equal(await gridValue(rootPath, rootPath, "row-count"), grandTotal);
    await open("Sort and totals");
    await choose("Sort Customer", "desc:row-count");
    assert.deepEqual((await branches()).map(([key]) => key), [...customerPaths].reverse());
    await choose("Sort Customer", "asc:");
    assert.deepEqual((await branches()).map(([key]) => key), customerPaths);
    await activate(rowToggle);
    await focusIs(rowToggle + '[aria-expanded="false"]');
    assert.deepEqual(await evaluate((selector) => [...document.querySelectorAll(selector)].map((leaf) => leaf.textContent),
      customerOrderNumbers), ["4", "5", "6", "7"]);
    await activate(columnToggle);
    await focusIs(columnToggle + '[aria-expanded="false"]');
    assert.equal(await gridValue(customerPaths[0], shipped, "row-count"), rowSubtotal);
    assert.equal(await gridValue(rootPath, rootPath, "row-count"), grandTotal);
    await choose("Measures on", "rows");
    assert.equal(await evaluate(() => document.querySelector(".pivot-results td.number-cell")
      .getAttribute("headers").split(" ").every((id) => document.getElementById(id)?.tagName === "TH")), true);
    assert.equal(await gridValue(customerPaths[0], shipped, "row-count"), rowSubtotal);
    await setChecked("Row totals", false);
    await setChecked("Column totals", false);
    assert.equal(await gridValue(customerPaths[0], rootPath, "row-count"), "hidden");
    assert.equal(await gridValue(rootPath, shipped, "row-count"), "hidden");
    assert.equal(await gridValue(rootPath, rootPath, "row-count"), grandTotal);
    await setChecked("Grand total", false);
    assert.equal(await gridValue(rootPath, rootPath, "row-count"), null);
    await setChecked("Row totals", true);
    await setChecked("Column totals", true);
    await setChecked("Grand total", true);
    await setChecked("Customer subtotals", false);
    await activate(rowToggle);
    await focusIs(rowToggle + '[aria-expanded="true"]');
    assert.equal(await gridValue(customerPaths[0], shipped, "row-count"), null);
    await setChecked("Status subtotals", false);
    await activate(columnToggle);
    await focusIs(columnToggle + '[aria-expanded="true"]');
    assert.equal(await gridValue(rootPath, shipped, "row-count"), null);
    await choose("Sort Customer", "desc:row-count");
    await setChecked("Row totals", false);
    await setChecked("Grand total", false);
    const savedOrders = reportName("RF33 nested orders");
    await save(savedOrders);
    await checkReportActions(savedOrders, {
      formatVersion: 2,
      pivot: {
        datasetId: "orders", rows: ["customer", "order-number"], columns: ["status", "customer-name"], measures: ["row-count"],
        filters: [{ fieldId: "order-number", operator: "between", lower: { type: "integer", value: "1" },
          upper: { type: "integer", value: "9007199254740993" } }],
        inputs: [{ inputId: "selected-customer", values: customerIds.map((value) => ({ type: "member", value })) }],
      },
      display: { memberLabels: "both", measureAxis: "rows", excludeZeros: false },
      layout: {
        levels: [{ fieldId: "customer", direction: "desc", measureId: "row-count", subtotal: false },
          { fieldId: "status", direction: "asc", subtotal: false }],
        showRowTotals: false, showColumnTotals: true, showGrandTotal: false,
      },
    });
    await button("Refresh saved report");
    await waitFor((selector) => !!document.querySelector(selector), rowToggle);
    assert.deepEqual(await evaluate(() => [...document.querySelectorAll('.pivot-results tbody[data-row-kind="group"]')]
      .map(({ dataset }) => dataset.rowKey)), [...customerPaths].reverse());
    assert.equal(await gridValue(rootPath, rootPath, "row-count"), null);
    assert.equal(await evaluate(() => !!document.querySelector(".pivot-results .measure-row-label")), true);
    await open("Display options");
    await choose("Measures on", "columns");
    await activate('[aria-label="Remove Order number from Rows"]');
    await activate('[aria-label="Remove Status from Columns"]');
    await activate('[aria-label="Remove Customer name from Columns"]');
    await arrange("rows", "customer", "filters");
    await choose("Operator", "equals");
    await chooseMember("Twin Models (141)", true);
    await button("Apply filter");
    assert.equal((await draft()).filters.find(({ fieldId }) => fieldId === "customer").value.memberId, "141");
    await run();
    await compareGrid("SELECT customer_number, COUNT(*) FROM rowframe_fixture.approved_orders " +
      "WHERE customer_number=141 GROUP BY customer_number", 1, false);
    const beforeEmpty = await resultTime();
    await arrange("filters", "order-number", "edit");
    await choose("Operator", "lessThan");
    await fill("Value", "0");
    await button("Apply filter");
    await run();
    await visible("No matching data.");
    await resultTime(beforeEmpty);
    assert.equal(await evaluate(() => !!document.querySelector(".pivot-results table")), false);
    await button("Sign out");
    console.log("Verified keyboard and drag placements, saved layouts, report actions, stale and empty results, timeout recovery, cancellation, and draft reauthentication.");

    await signIn("fixture-analyst", workspace);
    await checkRefreshAll();
    assert.equal(await evaluate(() => !!document.querySelector(".open-reports, .report-editor")), false);
    await button("Sign out");

    sql(`CREATE SCHEMA ${pagingSchema}`);
    pagingCreated = true;
    sql(Array.from({ length: 50 }, (_, index) => `CREATE TABLE ${pagingSchema}.catalog_page_${index} (id INT PRIMARY KEY)`).join("; "));
    sql(`GRANT SELECT ON ${pagingSchema}.* TO 'rowframe_query'@'127.0.0.1'`);
    pagingGranted = true;
    await signIn(admin, workspace);
    await button("Connection setup");
    await fill("Database", "rowframe_catalog");
    await fill("Approved schemas", ["rowframe_calendar", "rowframe_catalog", pagingSchema].join("\n"));
    await fill("Approved views", viewLabel);
    await button("Save connection");
    await visible("Connection saved and active for this workspace.");
    await button("Sign out");
    await signIn("fixture-analyst", workspace);
    await waitFor((label) => [...document.querySelectorAll(".dataset-link")].some((button) => button.textContent === label), viewLabel);
    assert.deepEqual(await evaluate(() => [...document.querySelectorAll(".dataset-group h4")].map((heading) => heading.textContent)),
      ["rowframe_calendar", "rowframe_catalog", pagingSchema, "rowframe_catalog_views"]);
    const labels = await datasetLabels();
    assert.equal(labels.filter((label) => label.startsWith(pagingSchema + ".")).length, 50);
    assert.ok(!labels.some((label) => /write_only|outside_location|table_in_view_list/.test(label)));
    assert.equal(await evaluate(() => [...document.querySelectorAll(".dataset-type")]
      .some((type) => type.textContent.includes("Shared definition"))), false);
    await fill("Search datasets", "nothing matches this");
    await visible("No datasets match your search.");
    await fill("Search datasets", "");
    await keyboardOpen("inspection_summary", viewLabel);
    await addMeasure("row-count");
    await run();
    await visible("Pivot results");
    assert.equal(await waitFor(() => document.querySelector(".pivot-results td.number-cell")?.title),
      sql("SELECT COUNT(*) FROM rowframe_catalog_views.inspection_summary"));
    await save(reportName("discovered view"));
    await button("Browse datasets");
    await fill("Search datasets", "");
    const search = "  READINGS recorded  ";
    await keyboardOpen(search, tableLabel);
    await addRow(field("reading"));
    await click("[aria-label='Remove reading from Rows']");
    await addRow(field("inspection_id"));
    await addMeasure(reading);
    await addMeasure("row-count");
    await displayIDs();
    await open("Field estimates");
    await choose("Choose fields to estimate", field("reference"));
    await button("Estimate fields");
    await visible("Sampled 3 of up to");
    await drag(library(field("reference")), zone("filters"));
    await fill("Search members by ID or label", "West");
    await waitFor(() => {
      const label = [...document.querySelectorAll(".member-choices label")].find((item) => item.textContent === "West");
      if (!label) return false;
      const checkbox = label.querySelector("input");
      if (!checkbox.checked) checkbox.click();
      return true;
    });
    await button("Apply filter");
    const filtered = await draft();
    await drag(`${chip("filters", field("reference"))} > span`, zone("columns"));
    assert.deepEqual((await draft()).filters, filtered.filters);
    await activate(swap);
    assert.deepEqual((await draft()).filters, filtered.filters);
    await activate('[aria-label="Remove reference from Rows"]');
    await activate(swap);
    assert.deepEqual(await draft(), filtered);
    await run();
    await compareGrid(inspectionSQL, 2, false);
    await fill("Report name", reportName("unsaved draft"));
    await evaluate(() => document.querySelector("#report-heading").focus());
    await tabTo("#report-heading", ".report-navigation button:first-child");
    await pressKey("Enter");
    await waitFor((search, label) => document.activeElement.matches(".dataset-link") && document.activeElement.textContent === label &&
      document.querySelector(".dataset-search input").value === search, search, tableLabel);
    assert.deepEqual(await datasetLabels(), [tableLabel]);
    await pressKey("Enter");
    await waitFor((name) => document.activeElement.id === "report-heading" && document.querySelector(".save-report input").value === name,
      reportName("unsaved draft"));
    await visible("reference · West");
    await compareGrid(inspectionSQL, 2, false);
    await save(reportName("discovered inspections"));
    let altered = false;
    let inspectionGranted = true;
    sql("INSERT INTO rowframe_catalog.inspections (inspection_id, location_id, site_id, reading, reference) " +
      "VALUES (18446744073709551025, 11, 7, 4.375, 'West')");
    try {
      sql("ALTER TABLE rowframe_catalog.inspections ADD COLUMN rf25_browser_group INT");
      altered = true;
      await reopen(reportName("discovered inspections"));
      await waitFor((id) => [...(document.querySelector("[aria-label='Add row field']")?.options ?? [])]
        .some(({ value }) => value === id), field("rf25_browser_group"));
      await visible("reference · West");
      await button("Refresh saved report");
      await compareGrid(inspectionSQL, 2, false);

      const removed = field("rf25_browser_group");
      const repairName = reportName("RF34 repair");
      await button("New report");
      await addRow(removed);
      await addMeasure("row-count");
      await addMeasure("sum." + encode("rf25_browser_group"));
      await select("[aria-label='Add filter field']", removed);
      await choose("Operator", "isNull");
      await button("Apply filter");
      await displayIDs();
      await save(repairName);
      const repairId = sql(`SELECT id FROM rowframe_reports.saved_reports WHERE workspace_id = '${workspace}' AND name = '${repairName}'`);
      assert.match(repairId, /^[a-f0-9-]{36}$/);
      sql("ALTER TABLE rowframe_catalog.inspections DROP COLUMN rf25_browser_group");
      altered = false;

      await reopen(repairName);
      await visible("Repair saved report");
      await visible("Measure Sum of rf25_browser_group");
      assert.equal(await evaluate(() => document.querySelector(".report-builder button[type=submit]").disabled), true);
      const replacement = '[aria-label="Replace Row field rf25_browser_group"]';
      assert.equal(await evaluate((selector, id) => [...document.querySelector(selector).options].some(({ value }) => value === id),
        replacement, removed), false);
      await select(replacement, field("inspection_id"));
      await click('[data-repair-reference="measures/1"] button');
      await click('[data-repair-reference="filters/0"] button');
      await save(repairName);
      assert.equal(sql(`SELECT id FROM rowframe_reports.saved_reports WHERE workspace_id = '${workspace}' AND name = '${repairName}'`), repairId);
      assert.equal(await evaluate(() => !!document.querySelector(".report-repair")), false);
      await button("Refresh saved report");
      await compareGrid("SELECT inspection_id, COUNT(*) FROM rowframe_catalog.inspections GROUP BY inspection_id", 1, false);
      await open("Report definition");
      await waitFor(() => document.querySelector(".report-definition[open]").innerText.includes("inspection_id"));

      sql("REVOKE SELECT ON rowframe_catalog.inspections FROM 'rowframe_query'@'127.0.0.1'");
      inspectionGranted = false;
      await button("Refresh saved report");
      await visible("Report or result access is unavailable.");
      assert.equal(await evaluate(() => !!document.querySelector(".pivot-results time, .pivot-results table")), false);
      await button("Browse datasets");
      await select(".report-pickers label select", repairId);
      await visible("The source is no longer available.");
      assert.equal(await evaluate(() => !!document.querySelector(".report-definition, .report-repair, .pivot-results table")), false);

      const grant = () => {
        sql("GRANT SELECT ON rowframe_catalog.inspections TO 'rowframe_query'@'127.0.0.1'");
        inspectionGranted = true;
      };
      const revoke = () => {
        sql("REVOKE SELECT ON rowframe_catalog.inspections FROM 'rowframe_query'@'127.0.0.1'");
        inspectionGranted = false;
      };
      const refreshInspections = async () => {
        await button("Refresh saved report");
        await compareGrid("SELECT inspection_id, COUNT(*) FROM rowframe_catalog.inspections GROUP BY inspection_id", 1, false);
      };
      grant();
      await reopen(repairName);
      await refreshInspections();
      await button("Browse datasets");
      revoke();
      await button("Resume report");
      await visible("The previous result could not be verified.");
      assert.equal(await evaluate(() => !!document.querySelector(".pivot-results time, .pivot-results table")), false);

      grant();
      await refreshInspections();
      revoke();
      await button("Rename report");
      await fill("New report name", reportName("denied rename"));
      await click(".report-action-dialog[open] button[type=submit]");
      await visible("The source is no longer available.");
      assert.equal(await evaluate(() => !!document.querySelector(".report-editor, .report-action-dialog[open]")), false);
      assert.equal(sql(`SELECT name FROM rowframe_reports.saved_reports WHERE id = '${repairId}'`), repairName);
      console.log("Verified same-ID repair and cleared content after source revocation on refresh, resume, and rename.");
    } finally {
      if (!inspectionGranted) sql("GRANT SELECT ON rowframe_catalog.inspections TO 'rowframe_query'@'127.0.0.1'");
      if (altered) sql("ALTER TABLE rowframe_catalog.inspections DROP COLUMN rf25_browser_group");
      sql("DELETE FROM rowframe_catalog.inspections WHERE inspection_id=18446744073709551025");
    }
    await button("Sign out");

    await signIn(admin, workspace);
    await button("Connection setup");
    await open("Shared dataset definitions");
    await select(".shared-datasets > label > select", source);
    await fill("Dataset label", sharedLabel);
    await open("Field labels");
    await fill("inspection_id", "Inspection identifier");
    await open("Shared measures");
    await button("Add percent of total");
    await fill("Percent-of-total label", shareLabel);
    await choose("Base measure", reading);
    await choose("Denominator group", "columnTotal");
    await choose("Denominator group", "grandTotal");
    await button("Publish shared definition");
    await visible("Shared definition published.");
    await select(".shared-datasets > label > select", calendar);
    await fill("Dataset label", rangeLabel);
    await open("Report inputs");
    await choose("Add input field", field("booked_on"));
    await choose("Input type for booked_on", "range");
    await waitFor(() => {
      const label = [...document.querySelectorAll(".shared-definition .shared-option label")].find((item) => item.textContent === "Required");
      if (!label) return false;
      if (label.control.checked) label.control.click();
      return true;
    });
    await button("Publish shared definition");
    await visible("Shared definition published.");
    await button("Sign out");
    await signIn("fixture-analyst", workspace);
    await keyboardOpen("shared inspections", sharedLabel);
    await waitFor((id) => [...(document.querySelector("[aria-label='Add row field']")?.options ?? [])]
      .find(({ value }) => value === id)?.textContent === "Inspection identifier", field("inspection_id"));
    await addRow(field("inspection_id"));
    await addMeasure(reading);
    await addMeasure("row-count");
    await displayIDs();
    await run();
    await compareGrid("SELECT inspection_id, SUM(reading), COUNT(*) FROM rowframe_catalog.inspections GROUP BY inspection_id", 2, false);
    await checkPercentOfTotalGrid();
    await button("Browse datasets");
    await fill("Search datasets", "");
    await keyboardOpen("booking ranges", rangeLabel);
    const booked = field("booked_on");
    const rangeInput = `[id="report-input-input.${encode("booked_on")}"]`;
    const applyInput = "#report-inputs .selection-editor button.run-pivot";
    const calendarSQL = "SELECT booked_on, COUNT(*) FROM rowframe_calendar.events";
    const dateScope = " WHERE booked_on BETWEEN '2024-03-01' AND '2024-04-01'";
    const grouped = " GROUP BY booked_on";
    await addRow(booked);
    await addMeasure("row-count");
    await displayIDs();
    await activate(rangeInput);
    await fill("Start", "2024-04-01");
    await fill("End", "2024-03-01");
    await activate(applyInput);
    await focusIs("input[type=date][aria-invalid=true]");
    await waitFor(() => document.getElementById(document.activeElement.getAttribute("aria-describedby"))?.textContent ===
      "Enter an end at or after the start.");
    assert.deepEqual((await draft()).inputs, []);
    await fill("Start", "2024-03-01");
    await fill("End", "2024-04-01");
    await activate(applyInput);
    await focusIs(rangeInput);
    await visible("2024-03-01 to 2024-04-01");
    const dated = await draft();
    await activate(rangeInput);
    await fill("End", "10000-01-01");
    await activate(runSelector);
    await compareGrid(calendarSQL + dateScope + grouped, 1, false);
    await button("Cancel input");
    await focusIs(rangeInput);
    assert.deepEqual(await draft(), dated);

    const eventId = field("id");
    await chooseByKeyboard("[aria-label='Add filter field']", "i");
    await visible("Filter id");
    await fill("Search members by ID or label", "11");
    await visible("No matching members.");
    await fill("Search members by ID or label", "2");
    await chooseMember("2", true);
    await button("Apply filter");
    await visible("id · 2");
    const combined = await draft();
    const combinedSQL = calendarSQL + dateScope + " AND id=2" + grouped;
    await evaluate(() => {
      document.querySelector(".report-builder").addEventListener("submit", () => {
        document.querySelector(".report-builder").dataset.submitted = String(Number(document.querySelector(".report-builder").dataset.submitted ?? 0) + 1);
      });
    });
    const beforeKeyboardRun = await resultTime();
    await activate(runSelector);
    await waitFor(() => document.querySelector(".report-builder").dataset.submitted === "1");
    const keyboardRun = await resultTime(beforeKeyboardRun);
    await compareGrid(combinedSQL, 1, false);
    await clickRunButton();
    await waitFor(() => document.querySelector(".report-builder").dataset.submitted === "2");
    await resultTime(keyboardRun);
    await compareGrid(combinedSQL, 1, false);
    assert.deepEqual(await draft(), combined);
    await arrange("filters", eventId, "edit");
    await button("Clear filter");
    assert.deepEqual((await draft()).filters, []);

    await arrange("rows", booked, "filters");
    await choose("Operator", "between");
    await fill("Start", "2024-03-10");
    await fill("End", "2024-04-01");
    await button("Apply filter");
    await run();
    await compareGrid(calendarSQL + dateScope + " AND booked_on >= '2024-03-10'" + grouped, 1, false);
    const filteredRange = await draft();
    await arrange("filters", booked, "edit");
    await choose("Operator", "isNull");
    await button("Cancel filter");
    assert.deepEqual(await draft(), filteredRange);
    await arrange("filters", booked, "edit");
    await button("Clear filter");

    await select("[aria-label='Add filter field']", eventId);
    await choose("Operator", "greaterThan");
    await fill("Value", "999999999999999999999999999999999999");
    await button("Apply filter");
    await run();
    await visible("Check the report inputs.");
    await click('.pivot-results a[href="#report-filter-0"]');
    await focusIs("#report-filter-0[aria-invalid=true]");
    await waitFor(() => document.getElementById(document.activeElement.getAttribute("aria-describedby"))?.textContent ===
      "The value cannot be represented by the dataset field.");
    await arrange("filters", eventId, "edit");
    await button("Clear filter");

    await select("[aria-label='Add filter field']", field("note"));
    await choose("Operator", "isBlank");
    await button("Apply filter");
    await visible("note · Is blank");
    await run();
    await compareGrid(calendarSQL + dateScope + " AND OCTET_LENGTH(note)=0" + grouped, 1, false);
    await arrange("filters", field("note"), "edit");
    await button("Clear filter");
    await activate(rangeInput);
    await button("Clear input");
    assert.deepEqual((await draft()).inputs, []);
    await run();
    await compareGrid(calendarSQL + grouped, 1, false);
    console.log(`Verified applied and pending typed controls, repeated member labels, validation focus, keyboard and ${browser === "safari" ? "DOM click" : "native pointer"} Run, and blank selection.`);
    await save(reportName("typed selections"));
    await checkQueryBudgetRecovery();
    await checkPivotNavigation();
    await checkHierarchyDisplay();
    await button("Switch workspace");
    await select("#sign-in-workspace", otherWorkspace);
    await click(".sign-in-form button");
    await finishSignIn("fixture-analyst");
    assert.equal(await evaluate(() => document.querySelector(".dataset-search input").value), "");
    await fill("Search datasets", pagingSchema);
    await visible("No datasets match your search.");
    if (workspace === "fixture") {
      await button("Sign out");
      await signIn("fixture-restricted", workspace);
      await visible("This account has no dataset access.");
      assert.deepEqual(await datasetLabels(), []);
    }
    console.log("Verified", workspace, "paged schema search, keyboard focus and draft recovery, workspace isolation, analyst-first discovery, and publication.");
  } catch (error) {
    const state = await evaluate(() => document.body?.innerText.slice(0, 1200)).catch(() => undefined);
    if (state) console.error(state);
    throw error;
  } finally {
    if (pagingGranted) sql(`REVOKE SELECT ON ${pagingSchema}.* FROM 'rowframe_query'@'127.0.0.1'`);
    if (pagingCreated) sql(`DROP SCHEMA ${pagingSchema}`);
  }
});
