import assert from "node:assert/strict";
import { execFileSync, spawn } from "node:child_process";
import { once } from "node:events";
import { app } from "../Identity/fixture-browser.mjs";
import { until, withDesktop } from "./fixture-desktop.mjs";

const browser = process.argv[2];
const workspace = browser === "safari" ? "fixture-test" : "fixture";
const admin = workspace === "fixture" ? "fixture-admin" : "fixture-test-admin";
const cnf = process.env.ROWFRAME_MYSQL_TEST_ADMIN_CNF;
const certificate = process.env.ROWFRAME_TLS_CERT;
assert.ok(cnf && certificate && process.env.ROWFRAME_MYSQL_PROFILE_DIR, "Use the disposable workspace workflow.");
const mysql = process.env.MYSQL_BIN ?? "mysql";
const mysqlArgs = ["--defaults-file=" + cnf, "--batch", "--skip-column-names", "--connect-timeout=5"];
const encode = (name) => Buffer.from(name).toString("base64url");
const inspections = encode("rowframe_catalog") + "." + encode("inspections");
const source = "source." + inspections;
const curated = "curated." + inspections;
const view = "source." + encode("rowframe_catalog_views") + "." + encode("inspection_summary");
const field = (name) => "field." + encode(name);
const reading = "sum." + encode("reading");
const reportName = (suffix) => "RF25 " + browser + " " + suffix;

function sql(query) {
  return execFileSync(mysql, [...mysqlArgs, "--execute", query], { encoding: "utf8", timeout: 5000 }).trimEnd();
}

async function withLockedLines(exercise) {
  const locker = spawn(mysql, [...mysqlArgs, "--unbuffered"], { stdio: ["pipe", "pipe", "ignore"] });
  const closed = once(locker, "close");
  let output = "";
  locker.stdout.on("data", (bytes) => { output += bytes; });
  locker.stdin.on("error", () => {}); // The exit status is checked separately.
  locker.stdin.write("SET SESSION lock_wait_timeout=5; LOCK TABLES rowframe_fixture.order_lines WRITE; SELECT 'Locked';\n");
  try {
    await until(() => output.includes("Locked"), "MySQL did not lock the order lines.");
    await exercise();
  } finally {
    locker.stdin.end("UNLOCK TABLES;\n");
    const [code] = await closed;
    assert.equal(code, 0, "MySQL lock session failed.");
  }
}

await withDesktop(browser, certificate, async ({ evaluate, navigate }) => {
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
  const select = (selector, value) => waitFor((selector, value) => {
    const control = document.querySelector(selector);
    if (!control || control.disabled || ![...control.options].some((option) => option.value === value)) return false;
    control.value = value;
    control.dispatchEvent(new Event("change", { bubbles: true }));
    return true;
  }, selector, value);
  async function choose(label, value) {
    await waitFor((label, value) => {
      const control = [...document.querySelectorAll("label")].find((item) => item.firstChild?.textContent?.trim() === label)
        ?.querySelector("select");
      if (!control || control.disabled || ![...control.options].some((option) => option.value === value)) return false;
      control.value = value;
      control.dispatchEvent(new Event("change", { bubbles: true }));
      return true;
    }, label, value);
  }
  const fill = (label, value) => waitFor((label, value) => {
    const element = [...document.querySelectorAll("label")].find((item) => item.firstChild?.textContent?.trim() === label)
      ?.querySelector("input, textarea");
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

  async function signIn(account, scope) {
    const names = {
      "fixture-analyst": "Fixture analyst", "fixture-restricted": "Fixture restricted analyst",
      "fixture-admin": "Fixture Development administrator", "fixture-test-admin": "Fixture Test administrator",
    };
    await select("#sign-in-workspace", scope);
    await click(".sign-in-form button");
    await click(`button[name=account][value='${account}']`);
    await waitFor((name) => {
      const consent = document.querySelector('button[value="consent"]');
      if (consent) { consent.click(); return false; }
      return document.body?.innerText.includes("Signed in as " + name) && !!document.querySelector("#dataset");
    }, names[account]);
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

  function displayIDs() {
    return open("Display options").then(() => choose("Member labels", "both"));
  }

  async function compareGrid(query, measureCount, hasColumns) {
    const expected = sql(query).split("\n").sort();
    const actual = await waitFor((measureCount, hasColumns) => {
      const table = document.querySelector(".pivot-results table");
      if (!table) return false;
      const columnIDs = hasColumns
        ? [...table.tHead.rows[0].querySelectorAll(".member-id")].map((id) => id.textContent) : [];
      return [...table.tBodies[0].rows].flatMap((row) => {
        const rowID = row.querySelector(".member-id")?.textContent ?? "";
        const groups = [];
        let column = 0, values = [];
        for (const cell of row.querySelectorAll("td")) {
          if (cell.classList.contains("missing-cell")) { column += cell.colSpan / measureCount; continue; }
          values.push(cell.title || cell.textContent);
          if (values.length === measureCount) {
            groups.push([rowID, ...(hasColumns ? [columnIDs[column++]] : []), ...values].join("\t"));
            values = [];
          }
        }
        return groups;
      }).sort();
    }, measureCount, hasColumns);
    assert.deepEqual(actual, expected);
  }

  const addRow = (id) => select("[aria-label='Add row field']", id);
  const addMeasure = (id) => select("[aria-label='Add measure']", id);
  const run = () => click(".run-pivot");
  const legacySQL = "SELECT region_id, channel_id, SUM(line_amount), COUNT(*) FROM rowframe_fixture.approved_order_lines " +
    "GROUP BY region_id, channel_id";
  const inspectionSQL = "SELECT inspection_id, SUM(reading), COUNT(*) FROM rowframe_catalog.inspections " +
    "WHERE BINARY reference = 'West' GROUP BY inspection_id";

  try {
    await navigate(app + "/");
    await signIn("fixture-restricted", "fixture");
    await select("#dataset", "order-lines");
    await addRow("region");
    const values = await waitFor(() => [...(document.querySelector("[aria-label='Add measure']")?.options ?? [])]
      .map(({ value }) => value).filter(Boolean));
    assert.deepEqual(values, ["row-count", "distinct-count-region"]);
    await addMeasure("row-count");
    await displayIDs();
    await run();
    await compareGrid("SELECT region_id, COUNT(*) FROM rowframe_fixture.approved_order_lines " +
      "WHERE region_id IN (9007199254740993, 9007199254740994) GROUP BY region_id", 1, false);
    await button("Sign out");

    await signIn("fixture-analyst", workspace);
    await select("#dataset", "order-lines");
    await addRow("region");
    await select("[aria-label='Add column field']", "channel");
    await addMeasure("sum-line-amount");
    await addMeasure("row-count");
    await displayIDs();
    await run();
    await compareGrid(legacySQL, 2, true);
    await save(reportName("order lines"));
    await reopen(reportName("order lines"));
    sql("INSERT INTO rowframe_fixture.order_lines VALUES (18446744073709551024, 9007199254740993, 12, 0.05)");
    try {
      await button("Refresh saved report");
      await compareGrid(legacySQL, 2, true);
    } finally {
      sql("DELETE FROM rowframe_fixture.order_lines WHERE order_line_id=18446744073709551024");
    }
    await withLockedLines(async () => {
      await button("Refresh saved report");
      await button("Cancel");
      await visible("Pivot cancelled.");
    });
    assert.equal(await evaluate(() => !!document.querySelector(".pivot-results table")), false);
    await button("Refresh saved report");
    await compareGrid(legacySQL, 2, true);
    await button("Sign out");
    console.log("Verified the legacy grid, restricted role, save, live refresh, and cancellation.");

    await signIn(admin, workspace);
    await button("Connection setup");
    await fill("Database", "rowframe_catalog");
    await fill("Approved schemas", "rowframe_catalog");
    await fill("Approved views", "rowframe_catalog_views.inspection_summary");
    await button("Save connection");
    await visible("Connection saved and active for this workspace.");
    await button("Sign out");
    await signIn("fixture-analyst", workspace);
    assert.equal(await evaluate(() => [...document.querySelector("#dataset").options]
      .some(({ value }) => value.startsWith("curated."))), false);
    await select("#dataset", view);
    await addMeasure("row-count");
    await run();
    await visible("Pivot results");
    assert.equal(await waitFor(() => document.querySelector(".pivot-results td.number-cell")?.title),
      sql("SELECT COUNT(*) FROM rowframe_catalog_views.inspection_summary"));
    await select("#dataset", source);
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
    await open("Filters");
    await choose("Add filter field", field("reference"));
    await fill("Search members by ID or label", "West");
    await waitFor(() => {
      const label = [...document.querySelectorAll(".member-choices label")].find((item) => item.textContent === "West");
      if (!label) return false;
      const checkbox = label.querySelector("input");
      if (!checkbox.checked) checkbox.click();
      return true;
    });
    await button("Apply filter");
    await run();
    await compareGrid(inspectionSQL, 2, false);
    await save(reportName("discovered inspections"));
    let altered = false;
    sql("INSERT INTO rowframe_catalog.inspections (inspection_id, location_id, site_id, reading, reference) " +
      "VALUES (18446744073709551025, 11, 7, 4.375, 'West')");
    try {
      sql("ALTER TABLE rowframe_catalog.inspections ADD COLUMN rf25_browser_group INT");
      altered = true;
      await reopen(reportName("discovered inspections"));
      await waitFor((id) => [...(document.querySelector("[aria-label='Add row field']")?.options ?? [])]
        .some(({ value }) => value === id), field("rf25_browser_group"));
      await open("Filters (1)");
      await visible("reference · West");
      await button("Refresh saved report");
      await compareGrid(inspectionSQL, 2, false);
    } finally {
      if (altered) sql("ALTER TABLE rowframe_catalog.inspections DROP COLUMN rf25_browser_group");
      sql("DELETE FROM rowframe_catalog.inspections WHERE inspection_id=18446744073709551025");
    }
    await button("Sign out");

    await signIn(admin, workspace);
    await button("Connection setup");
    await open("Shared dataset definitions");
    await select(".shared-datasets > label > select", source);
    await fill("Dataset label", "RF25 shared inspections");
    await open("Field labels");
    await fill("inspection_id", "Inspection identifier");
    await button("Publish shared definition");
    await visible("Shared definition published.");
    await button("Sign out");
    await signIn("fixture-analyst", workspace);
    await select("#dataset", curated);
    await waitFor((id) => [...(document.querySelector("[aria-label='Add row field']")?.options ?? [])]
      .find(({ value }) => value === id)?.textContent === "Inspection identifier", field("inspection_id"));
    await addRow(field("inspection_id"));
    await addMeasure(reading);
    await addMeasure("row-count");
    await displayIDs();
    await run();
    await compareGrid("SELECT inspection_id, SUM(reading), COUNT(*) FROM rowframe_catalog.inspections GROUP BY inspection_id", 2, false);
    console.log("Verified", workspace, "analyst-first discovery, field override, profile, filter, save, reopen, live refresh, and publication.");
  } catch (error) {
    const state = await evaluate(() => document.body?.innerText.slice(0, 1200)).catch(() => undefined);
    if (state) console.error(state);
    throw error;
  }
});
