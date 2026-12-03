//
//  check-mixed-browser.mjs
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
import { execFileSync } from "node:child_process";
import { readFileSync, writeFileSync } from "node:fs";
import { app } from "../Identity/fixture-browser.mjs";
import { until, withDesktop } from "./fixture-desktop.mjs";

const env = process.env;
assert.equal(env.ROWFRAME_TEST_MIXED_ENGINES, "1", "Use the disposable --postgres-browser workflow.");
const postgresDirectory = env.ROWFRAME_TEST_POSTGRES_FIXTURE;
const postgresPort = Number(env.ROWFRAME_TEST_POSTGRES_PORT);
const refs = { tlsTrust: "rf71-postgres-ca", secretRef: "rf71-postgres-reader" };
const network = JSON.parse(readFileSync(env.ROWFRAME_MYSQL_NETWORK_POLICY_FILE, "utf8"));
network.push({ engine: "postgresql", host: "localhost", address: "127.0.0.1", port: postgresPort,
  workspaceProfiles: { "fixture-test": [refs] } });
writeFileSync(env.ROWFRAME_MYSQL_NETWORK_POLICY_FILE, JSON.stringify(network));
const resources = JSON.parse(readFileSync(env.ROWFRAME_MYSQL_PROFILE_RESOURCES_FILE, "utf8"));
resources.trust[refs.tlsTrust] = `${postgresDirectory}/tls/ca.pem`;
resources.secrets[refs.secretRef] = { username: "rowframe_query", passwordFile: `${postgresDirectory}/reporting-password` };
writeFileSync(env.ROWFRAME_MYSQL_PROFILE_RESOURCES_FILE, JSON.stringify(resources));

function mysqlSQL(statement) {
  return execFileSync(env.MYSQL_BIN, [`--defaults-file=${env.ROWFRAME_MYSQL_TEST_ADMIN_CNF}`,
    "--batch", "--skip-column-names", "--execute", statement], { encoding: "utf8", timeout: 5000 }).trim();
}

function postgresSQL(statement) {
  return execFileSync(env.ROWFRAME_TEST_POSTGRES_PSQL, ["-XAtw", "-v", "ON_ERROR_STOP=1", "-h", postgresDirectory,
    "-p", String(postgresPort), "-U", "rowframe_fixture_admin", "-d", "rowframe_fixture", "-c", statement],
  { encoding: "utf8", timeout: 5000 }).trim();
}

const view = "rowframe_fixture.approved_order_details";
const reference = (sql) => sql(`SELECT SUM(line_amount) FROM ${view} WHERE quantity_ordered = 2`);
const development = { id: "fixture", account: "fixture-admin", display: "Fixture Development administrator" };
const test = { id: "fixture-test", account: "fixture-test-admin", display: "Fixture Test administrator" };
const mysql = { prefix: "RF71 MySQL", dataset: "Order details", column: "product-line", sql: mysqlSQL };
const postgres = { prefix: "RF71 PostgreSQL", dataset: "PostgreSQL order details", column: "sales-channel", sql: postgresSQL };
const names = ({ prefix }) => [prefix + " sales", prefix + " comparison"];
const picker = ".dataset-browser:not([hidden]) .report-pickers select";

await withDesktop(process.argv[2], env.ROWFRAME_TLS_CERT, async ({ evaluate, navigate }) => {
  const wait = (description, fn, ...values) => until(() => evaluate(fn, ...values), description);
  const visible = (text) => wait(text, (text) => document.body?.innerText.includes(text), text);
  const click = (selector) => wait(selector, (selector) => {
    const control = document.querySelector(selector);
    if (!control?.getClientRects().length || control.disabled) return false;
    control.click();
    return true;
  }, selector);
  const button = (label, selector = "button") => wait(label, (label, selector) => {
    const control = [...document.querySelectorAll(selector)].find((entry) =>
      entry.textContent.trim() === label && entry.getClientRects().length && !entry.disabled);
    if (!control) return false;
    control.click();
    return true;
  }, label, selector);
  const select = (selector, value) => wait(`${selector} = ${value}`, (selector, value) => {
    const control = document.querySelector(selector);
    if (!control || control.disabled || ![...control.options].some((option) => option.value === value)) return false;
    control.value = value;
    control.dispatchEvent(new Event("change", { bubbles: true }));
    return true;
  }, selector, value);
  const fill = (label, value) => wait(label, (label, value) => {
    const control = [...document.querySelectorAll("label")]
      .find((entry) => entry.firstChild?.textContent?.trim() === label && entry.control?.getClientRects().length)?.control;
    if (!control || control.disabled) return false;
    const prototype = control instanceof HTMLTextAreaElement ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype;
    Object.getOwnPropertyDescriptor(prototype, "value").set.call(control, value);
    control.dispatchEvent(new Event("input", { bubbles: true }));
    return true;
  }, label, value);

  async function enterWorkspace({ id, account, display }, switching = false) {
    if (switching) await button("Switch workspace");
    await select("#sign-in-workspace", id);
    await button(switching ? "Continue to sign in" : "Sign in");
    await click(`button[name="account"][value="${account}"]`);
    await wait(display, (display) => {
      const consent = document.querySelector('button[value="consent"]');
      if (consent) { consent.click(); return false; }
      return document.body?.innerText.includes("Signed in as " + display);
    }, display);
  }

  async function activate(engine, previous) {
    await button("Connection setup");
    await visible("Active reporting engine: " + previous);
    await select(".connection-form select", engine);
    await visible("Active reporting engine: " + previous);
    await fill("Database", "rowframe_fixture");
    if (engine === "postgresql") await fill("Schema", "rowframe_fixture");
    await fill("Approved views", engine === "postgresql" ? view : view + "\nrowframe_fixture.approved_orders");
    await button("Test connection");
    await visible("Connection test passed over TLS");
    await button("Save connection");
    await visible("Connection saved and active for this workspace.");
    await visible("Active reporting engine: " + (engine === "postgresql" ? "PostgreSQL" : "MySQL"));
    await button("Back to reports");
  }

  async function createReport(config, name) {
    await select('[aria-label="Add row field"]', "customer");
    await select('[aria-label="Add column field"]', config.column);
    await select('[aria-label="Add measure"]', "sum-line-amount");
    await select('[aria-label="Add filter field"]', "quantity-ordered");
    await wait("quantity filter operator", () => {
      const select = [...document.querySelectorAll("label")].find((label) => label.firstChild?.textContent?.trim() === "Operator")?.control;
      if (!select || ![...select.options].some((option) => option.value === "equals")) return false;
      select.value = "equals";
      select.dispatchEvent(new Event("change", { bubbles: true }));
      return true;
    });
    await fill("Value", "2");
    await button("Apply filter");
    await fill("Report name", name);
    await button("Save report");
    await visible("Report saved.");
  }

  async function assertBuilder(config) {
    const placements = await wait(`${config.dataset} placements and filter`, () => {
      const editor = document.querySelector(".report-editor:not([hidden])");
      const zones = [...(editor?.querySelectorAll("[data-placement-zone]") ?? [])];
      return zones.length && Object.fromEntries(zones.map((zone) => [zone.dataset.placementZone,
        [...zone.querySelectorAll("[data-placement-id]")].map((item) => [item.dataset.placementId, item.firstElementChild.textContent])]));
    });
    assert.deepEqual(placements.rows.map(([id]) => id), ["customer"]);
    assert.deepEqual(placements.columns.map(([id]) => id), [config.column]);
    assert.deepEqual(placements.measures.map(([id]) => id), ["sum-line-amount"]);
    assert.deepEqual(placements.filters, [["quantity-ordered", "Quantity ordered · 2"]]);
  }

  async function openSaved(name) {
    const id = await wait(name, (picker, name) => [...(document.querySelector(picker)?.options ?? [])]
      .find((option) => option.textContent === name)?.value, picker, name);
    await select(picker, id);
    await activeReport(name);
  }

  function activeReport(name) {
    return wait(name + " editor", (name) => document.querySelector('.report-editor:not([hidden]) .save-report input')?.value === name, name);
  }

  function gridTotal(expected) {
    return wait(`grid grand total ${expected}`, (expected) => {
      const grid = document.querySelector('.report-editor:not([hidden]) .pivot-results [role="grid"]');
      const totals = grid?.querySelectorAll('[data-row-kind="total"] td.number-cell') ?? [];
      if ([...totals].at(-1)?.title !== expected) return false;
      return [...grid.querySelectorAll("td.number-cell")].map((cell) => [cell.getAttribute("aria-label"), cell.title]);
    }, expected);
  }

  async function refreshAll(config, expected) {
    const labels = names(config);
    const before = await evaluate((labels) => labels.map((name) => [...document.querySelectorAll(".open-reports li")]
      .find((row) => row.querySelector("button")?.textContent === name)?.querySelector("time")?.dateTime ?? ""), labels);
    await button("Refresh All");
    await wait(`${config.prefix} two fresh results`, (labels, before) => labels.every((name, index) => {
      const row = [...document.querySelectorAll(".open-reports li")].find((row) => row.querySelector("button")?.textContent === name);
      return row?.querySelector('[role="status"]')?.textContent.includes("Succeeded") && row.querySelector("time")?.dateTime > before[index];
    }), labels, before);
    const results = [];
    for (const name of labels) {
      await button(name, ".open-reports button");
      await activeReport(name);
      await assertBuilder(config);
      results.push(await gridTotal(expected));
    }
    return results;
  }

  async function createAndReopen(config) {
    const [first, second] = names(config);
    await button(config.dataset, ".dataset-link");
    await createReport(config, first);
    await assertBuilder(config);
    await click(".report-builder button[type=submit]");
    const initial = reference(config.sql);
    const initialGrid = await gridTotal(initial);
    await button("New report");
    await createReport(config, second);
    await navigate(app + "/");
    await openSaved(first);
    await assertBuilder(config);
    await button("Browse datasets");
    await openSaved(second);
    assert.deepEqual(await refreshAll(config, initial), [initialGrid, initialGrid]);
    return initial;
  }

  async function assertWorkspaceIsolation(other) {
    const options = await wait("new workspace’s saved reports", (picker) => {
      const select = document.querySelector(picker);
      return select && !select.disabled && [...select.options].map((option) => option.textContent);
    }, picker);
    assert.ok(names(other).every((name) => !options.includes(name)));
    assert.equal(await evaluate(() => !!document.querySelector(".open-reports, .pivot-results")), false);
  }

  await navigate(app + "/");
  await enterWorkspace(development);
  const initialMySQLTotal = await createAndReopen(mysql);
  mysqlSQL(`INSERT INTO rowframe_fixture.sales_order_items (order_number, product_id, line_number, quantity_ordered, unit_price)
    VALUES (10001, 9, 4, 2, 0.35)`);
  const mysqlTotal = reference(mysqlSQL);
  assert.notEqual(mysqlTotal, initialMySQLTotal);
  await refreshAll(mysql, mysqlTotal);
  console.log("MySQL reports reopened and refreshed against live SQL.");

  await enterWorkspace(test, true);
  await assertWorkspaceIsolation(mysql);
  await activate("postgresql", "MySQL");
  const initialPostgresTotal = await createAndReopen(postgres);
  postgresSQL(`INSERT INTO rowframe_fixture.sales_order_items VALUES
    (71001, 'RF71_REFRESH', 124, 'Cedar & Coast Outfitters', 'USA', 12, 'Camping & Shelter', '2024-02-12', 2, 1.25, 'store')`);
  const postgresTotal = reference(postgresSQL);
  assert.notEqual(postgresTotal, initialPostgresTotal);
  await refreshAll(postgres, postgresTotal);
  console.log("PostgreSQL reports reopened and refreshed against live SQL.");

  await activate("mysql", "PostgreSQL");
  await visible("This report’s source is unavailable on the active connection.");
  await wait("inactive reports and cleared grids", (labels) => {
    const nav = document.querySelector(".open-reports");
    const refresh = [...(nav?.querySelectorAll("button") ?? [])].find((entry) => entry.textContent === "Refresh All");
    return refresh?.disabled && !document.querySelector(".pivot-results") && labels.every((name) =>
      [...nav.querySelectorAll("li")].some((row) => row.querySelector("button")?.textContent === name &&
        row.querySelector('[role="status"]')?.textContent === "Source unavailable"));
  }, names(postgres));
  await button("Browse datasets");
  await wait("unavailable saved reports", (picker, labels) => labels.every((name) =>
    [...(document.querySelector(picker)?.options ?? [])].some((option) => option.textContent === name + " (source unavailable)")),
  picker, names(postgres));
  await activate("postgresql", "MySQL");
  await refreshAll(postgres, postgresTotal);
  console.log("Activation hid the old grids and disabled Refresh All until the original connection was restored.");

  postgresSQL(`REVOKE SELECT ON ${view} FROM rowframe_query`);
  try {
    await button("Refresh All");
    await wait("revoked results cleared", () => {
      const rows = [...document.querySelectorAll(".open-reports li [role='status']")];
      return rows.length === 2 && rows.every((row) => row.textContent === "Report or result access is unavailable.") &&
        !document.querySelector('.report-editor:not([hidden]) .pivot-results td.number-cell');
    });
  } finally {
    postgresSQL(`GRANT SELECT ON ${view} TO rowframe_query`);
  }
  await refreshAll(postgres, postgresTotal);

  await enterWorkspace(development, true);
  await assertWorkspaceIsolation(postgres);
  await openSaved(names(mysql)[0]);
  await button("Refresh saved report");
  await gridTotal(mysqlTotal);
  console.log("Verified read-grant revocation and recovery, and workspace switches in both directions.");
});
