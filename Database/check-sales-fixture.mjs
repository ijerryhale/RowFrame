//
//  check-sales-fixture.mjs
//  RowFrame
//
//  Copyright (c) 2026 Jerry Hale.
//
//  This file is part of RowFrame and is licensed under the GNU Affero
//  General Public License, version 3 only. See LICENSE for the full text.
//
//  SPDX-License-Identifier: AGPL-3.0-only
//

// Check the seed data at order and line-item level, including totals, date filters, and customer scope.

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
  assert.fail("The sales fixture pivot did not finish.");
}

const broad = await analyst("fixture-analyst");
const restricted = await analyst("fixture-restricted");
const totals = sql(`
  SELECT COUNT(*), SUM(quantity_ordered * unit_price), SUM(quantity_ordered)
  FROM rowframe_fixture.sales_order_items
`);
assert.deepEqual(totals, ["921", "359364.51", "5994"]);
assert.deepEqual(await values(broad, {
  datasetId: "order-details", measures: ["row-count", "sum-line-amount", "sum-quantity-ordered"],
}), totals);

assert.deepEqual(sql("SELECT COUNT(*), COUNT(DISTINCT customer_number) FROM rowframe_fixture.sales_orders"), ["307", "51"]);
for (const customer of ["124", "1047"]) {
  const orders = {
    datasetId: "orders", measures: ["row-count"],
    inputs: [{ inputId: "selected-customer", value: { type: "member", value: customer } }],
    filters: [{ fieldId: "order-date", operator: "greaterThanOrEqual", value: { type: "date", value: "2024-07-01" } }],
  };
  const filtered = sql(`
    SELECT COUNT(*) FROM rowframe_fixture.sales_orders WHERE customer_number = ${customer} AND order_date >= '2024-07-01'
  `);
  assert.ok(Number(filtered[0]) > 0 && Number(filtered[0]) < 6, "The date filter should keep a subset of the basket history.");
  assert.deepEqual(await values(broad, orders), filtered);
}

const { members } = await body(await restricted.get("/api/v1/datasets/order-details/fields/customer/members"), 200);
assert.deepEqual(members.map(({ id, label }) => [id, label]), [
  ["124", "Cedar & Coast Outfitters"], ["141", "Harbor Trail Supply"],
]);
assert.deepEqual(await values(restricted, { datasetId: "order-details", measures: ["row-count"] }), sql(`
  SELECT COUNT(*) FROM rowframe_fixture.sales_order_items AS items
  JOIN rowframe_fixture.sales_orders AS orders USING (order_number)
  WHERE customer_number IN (124, 141)
`));
console.log("Verified the sales fixture's order and item grains, exact totals, date filters, and restricted customer scope.");
