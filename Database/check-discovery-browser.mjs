import assert from "node:assert/strict";
import { execFileSync, spawn } from "node:child_process";
import { once } from "node:events";
import { app } from "../Identity/fixture-browser.mjs";
import { until, withDesktop } from "./fixture-desktop.mjs";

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

await withDesktop(browser, certificate, async ({ evaluate, navigate, pressKey, typeText, clickAt, dragBetween }) => {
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

  async function finishSignIn(account) {
    const names = {
      "fixture-analyst": "Fixture analyst", "fixture-restricted": "Fixture restricted analyst",
      "fixture-admin": "Fixture Development administrator", "fixture-test-admin": "Fixture Test administrator",
    };
    await click(`button[name=account][value='${account}']`);
    await waitFor((name) => {
      const consent = document.querySelector('button[value="consent"]');
      if (consent) { consent.click(); return false; }
      const browser = document.querySelector(".dataset-browser:not([hidden])");
      return document.body?.innerText.includes("Signed in as " + name) && browser &&
        (!!browser.querySelector(".dataset-link") || browser.innerText.includes("This account has no dataset access."));
    }, names[account]);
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
  const runSelector = ".report-builder button[type=submit]";
  const run = () => click(runSelector);
  const zone = (name) => `[data-placement-zone="${name}"]`;
  const library = (id) => `[data-library-id="${id}"] > span`;
  const chip = (name, id) => `${zone(name)} [data-placement-id="${id}"]`;
  const arrange = (name, id, action) => select(`${chip(name, id)} select`, action);
  const focusIs = (selector) => waitFor((selector) => document.activeElement.matches(selector), selector);
  const draft = () => evaluate(() => JSON.parse(sessionStorage.getItem("rowframe:unsaved-report:v1")).draft);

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

  async function chooseByKeyboard(selector, key) {
    await focus(selector);
    await pressKey(key);
  }

  async function pointerClick(selector) {
    const point = await waitFor((selector) => {
      const element = document.querySelector(selector);
      if (!element || element.disabled) return false;
      element.scrollIntoView({ block: "center", inline: "nearest" });
      const box = element.getBoundingClientRect();
      return { x: Math.round(box.x + box.width / 2), y: Math.round(box.y + box.height / 2) };
    }, selector);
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

  const legacySQL = "SELECT region_id, channel_id, SUM(line_amount), COUNT(*) FROM rowframe_fixture.approved_order_lines " +
    "GROUP BY region_id, channel_id";
  const inspectionSQL = "SELECT inspection_id, SUM(reading), COUNT(*) FROM rowframe_catalog.inspections " +
    "WHERE BINARY reference = 'West' GROUP BY inspection_id";

  let pagingCreated = false;
  let pagingGranted = false;
  try {
    await navigate(app + "/");
    await signIn("fixture-restricted", "fixture");
    await keyboardOpen("order lines", "Order lines");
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
    await button("Order lines");
    const searchFields = "[aria-labelledby='field-library-heading'] input";
    await focus(searchFields);
    await typeText("region");
    await waitFor(() => document.querySelector('[data-library-id="region"]') &&
      document.querySelector('[data-library-id="distinct-count-region"]') && !document.querySelector('[data-library-id="channel"]'));
    await chooseByKeyboard("[aria-label='Place Region']", "r");
    await focusIs(`${chip("rows", "region")} select`);
    await fill("Search fields and measures", "");
    await addRow("channel");
    await chooseByKeyboard(`${chip("rows", "channel")} select`, "m");
    assert.deepEqual((await draft()).rows, ["channel", "region"]);
    await arrange("rows", "channel", "columns");
    await focusIs(`${chip("columns", "channel")} select`);
    await addMeasure("row-count");
    await addMeasure("sum-line-amount");
    await chooseByKeyboard(`${chip("measures", "sum-line-amount")} select`, "m");
    const keyboardDraft = await draft();
    assert.deepEqual([keyboardDraft.rows, keyboardDraft.columns, keyboardDraft.measures],
      [["region"], ["channel"], ["sum-line-amount", "row-count"]]);
    await drag(library("line-amount"), zone("rows"));
    await visible("Line amount can’t be placed in Rows.");
    assert.deepEqual(await draft(), keyboardDraft);
    await activate('[aria-label="Remove Region from Rows"]');
    await activate('[aria-label="Remove Channel from Columns"]');
    await activate('[aria-label="Remove Sum of line amount from Values"]');
    await activate('[aria-label="Remove Row count from Values"]');
    await drag(library("channel"), zone("rows"));
    await drag(library("region"), chip("rows", "channel"), true);
    assert.deepEqual((await draft()).rows, ["region", "channel"]);
    await drag(`${chip("rows", "channel")} > span`, zone("columns"));
    await drag(library("row-count"), zone("measures"));
    await drag(library("sum-line-amount"), `${zone("measures")} [data-placement-add]`);
    await drag(`${chip("measures", "sum-line-amount")} > span`, chip("measures", "row-count"), true);
    assert.deepEqual(await draft(), keyboardDraft);
    await displayIDs();
    await run();
    await compareGrid(legacySQL, 2, true);
    const swap = ".field-arrangement > div > .report-actions button";
    await activate(swap);
    await focusIs(swap);
    await run();
    await compareGrid("SELECT channel_id, region_id, SUM(line_amount), COUNT(*) FROM rowframe_fixture.approved_order_lines " +
      "GROUP BY channel_id, region_id", 2, true);
    await activate(swap);
    assert.deepEqual([(await draft()).rows, (await draft()).columns], [["region"], ["channel"]]);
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
    await button("Browse datasets");
    await keyboardOpen("order events", "Order events");
    await addRow("region");
    await addMeasure("row-count");
    await activate(runSelector);
    await focusIs("#report-input-selected-region[aria-invalid='true']");
    await visible("Apply a selection for this required input.");
    await activate("#report-input-selected-region");
    await fill("Search members by ID or label", "West");
    await chooseMember("West (9007199254740993)", true);
    await chooseMember("West (9007199254740994)");
    await button("Apply input");
    await focusIs("#report-input-selected-region[aria-invalid='false']");
    assert.deepEqual((await draft()).inputs[0].values.map(({ memberId }) => memberId), ["9007199254740993", "9007199254740994"]);
    await displayIDs();
    await run();
    await compareGrid("SELECT territory_id, COUNT(*) FROM rowframe_fixture.approved_order_events " +
      "WHERE territory_id IN (9007199254740993, 9007199254740994) GROUP BY territory_id", 1, false);
    await arrange("rows", "region", "filters");
    await choose("Operator", "equals");
    await chooseMember("West (9007199254740994)", true);
    await button("Apply filter");
    assert.equal((await draft()).filters[0].value.memberId, "9007199254740994");
    await run();
    await compareGrid("SELECT territory_id, COUNT(*) FROM rowframe_fixture.approved_order_events " +
      "WHERE territory_id=9007199254740994 GROUP BY territory_id", 1, false);
    await button("Sign out");
    console.log("Verified ordered keyboard and drag placements, rejected moves, focus, the SQL transpose, and the legacy report workflow.");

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
    } finally {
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
    await save(reportName("shared inspections"));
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
    await activate(runSelector);
    await compareGrid(combinedSQL, 1, false);
    await pointerClick(runSelector);
    await waitFor(() => document.querySelector(".report-builder").dataset.submitted === "2");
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
    console.log("Verified applied and pending typed controls, repeated member labels, validation focus, keyboard and mouse Run, and blank selection.");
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
