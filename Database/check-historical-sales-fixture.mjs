import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { setTimeout } from "node:timers/promises";
import { app, FixtureBrowser, signIn } from "../Identity/fixture-browser.mjs";

const admin = process.env.ROWFRAME_MYSQL_TEST_ADMIN_CNF;
assert.ok(admin, "Use the disposable MySQL fixture.");
const sql = (statement) => execFileSync(process.env.MYSQL_BIN ?? "mysql", [
  `--defaults-file=${admin}`, "--batch", "--skip-column-names", "--connect-timeout=3", "--execute", statement,
], { encoding: "utf8", timeout: 5_000 }).trim().split("\t");

async function body(response, status) {
  const value = await response.json();
  assert.equal(response.status, status, JSON.stringify(value));
  return value;
}

async function analyst(account) {
  const browser = new FixtureBrowser();
  await signIn(browser, account, "fixture");
  const { csrfToken } = await body(await browser.request("/api/v1/session"), 200);
  return {
    get: (path) => browser.request(path),
    post: (definition) => browser.request("/api/v1/pivots", {
      method: "POST",
      headers: { Origin: app, "X-CSRF-Token": csrfToken, "Content-Type": "application/json" },
      body: JSON.stringify({ rows: [], columns: [], filters: [], inputs: [], ...definition }),
    }),
  };
}

async function values(caller, definition) {
  const { queryId } = await body(await caller.post(definition), 202);
  for (let attempt = 0; attempt < 80; attempt++) {
    const pivot = await body(await caller.get(`/api/v1/pivots/${queryId}`), 200);
    if (pivot.status === "completed") return pivot.result.cells[0].values.map(({ value }) => value);
    assert.ok(["queued", "running"].includes(pivot.status), JSON.stringify(pivot));
    await setTimeout(100);
  }
  assert.fail("The historical sales sample pivot did not finish.");
}

const broad = await analyst("fixture-analyst");
const restricted = await analyst("fixture-restricted");
const totals = sql(`
  SELECT COUNT(*), SUM(quantityOrdered * priceEach), SUM(quantityOrdered)
  FROM rowframe_fixture.orderdetails
`);
assert.deepEqual(totals, ["2996", "9604190.61", "105516"]);
assert.deepEqual(await values(broad, {
  datasetId: "order-details", measures: ["row-count", "sum-line-amount", "sum-quantity-ordered"],
}), totals);

assert.deepEqual(sql("SELECT COUNT(*) FROM rowframe_fixture.orders"), ["326"]);
const orders = {
  datasetId: "orders", measures: ["row-count"],
  inputs: [{ inputId: "selected-customer", value: { type: "member", value: "124" } }],
  filters: [{ fieldId: "order-date", operator: "greaterThanOrEqual", value: { type: "date", value: "2004-01-01" } }],
};
assert.deepEqual(await values(broad, orders), sql(`
  SELECT COUNT(*) FROM rowframe_fixture.orders WHERE customerNumber = 124 AND orderDate >= '2004-01-01'
`));

const { members } = await body(await restricted.get("/api/v1/datasets/order-details/fields/customer/members"), 200);
assert.deepEqual(members.map(({ id }) => id), ["124", "141"]);
assert.deepEqual(await values(restricted, { datasetId: "order-details", measures: ["row-count"] }), sql(`
  SELECT COUNT(*) FROM rowframe_fixture.orderdetails AS details
  JOIN rowframe_fixture.orders AS orders USING (orderNumber)
  WHERE customerNumber IN (124, 141)
`));
console.log("Verified historical sales sample report grains, exact totals, date filters, and restricted customer scope.");
