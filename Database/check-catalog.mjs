//
//  check-catalog.mjs
//  RowFrame
//
//  Copyright (c) 2026 Jerry Hale.
//
//  This file is part of RowFrame and is licensed under the GNU Affero
//  General Public License, version 3 only. See LICENSE for the full text.
//
//  SPDX-License-Identifier: AGPL-3.0-only
//

// Check which tables, columns, and composite keys MySQL discovery exposes under each workspace’s grants.

import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { existsSync, rmSync } from "node:fs";
import { join } from "node:path";
import { app, FixtureBrowser, signIn } from "../Identity/fixture-browser.mjs";

const directory = process.env.ROWFRAME_MYSQL_PROFILE_DIR;
const adminCnf = process.env.ROWFRAME_MYSQL_TEST_ADMIN_CNF;
assert.ok(directory && adminCnf, "Use the disposable workspace fixture.");
const workspace = "fixture-test";
const profileFile = join(directory, workspace + ".json");
assert.ok(!existsSync(profileFile), "Use a Test workspace with no saved profile.");
const catalog = (id = workspace) => `/api/v1/workspaces/${id}/catalog`;
const connection = `/api/v1/workspaces/${workspace}/connection`;
const details = (schema, source) => catalog() + "?" + new URLSearchParams({ schema, source });

function sql(statement) {
  return execFileSync(process.env.MYSQL_BIN ?? "mysql", [
    `--defaults-file=${adminCnf}`, "--batch", "--skip-column-names", "--execute", statement,
  ], { encoding: "utf8", timeout: 5_000 }).trim().split("\n").map((row) => row.split("\t"));
}

async function client(account, id) {
  const browser = new FixtureBrowser();
  await signIn(browser, account, id);
  const { csrfToken } = await (await browser.request("/api/v1/session")).json();
  return {
    get: (path) => browser.request(path),
    setProfile: (profile) => browser.request(connection, {
      method: "PUT", headers: { Origin: app, "X-CSRF-Token": csrfToken, "Content-Type": "application/json" },
      body: JSON.stringify(profile),
    }),
  };
}

async function json(response, status, code) {
  assert.equal(response.headers.get("cache-control"), "no-store");
  const data = await response.json();
  assert.equal(response.status, status, JSON.stringify(data));
  if (code) assert.equal(data.code, code);
  return data;
}

try {
  const signedOut = new FixtureBrowser();
  await json(await signedOut.request(catalog()), 401, "authentication_required");
  const operator = await client("fixture-test-admin", workspace);
  const analyst = await client("fixture-analyst", workspace);
  const otherOperator = await client("fixture-admin", "fixture");
  await json(await analyst.get(catalog()), 403, "connection_setup_forbidden");
  await json(await otherOperator.get(catalog()), 403, "connection_setup_forbidden");
  await json(await operator.get(catalog("fixture")), 403, "connection_setup_forbidden");
  assert.deepEqual(await json(await operator.get(catalog() + "?schema=rowframe_catalog"), 200), { sources: [] });
  assert.deepEqual((await json(await operator.get(catalog()), 200)).sources.map(({ schema, name }) => [schema, name]), [
    ["rowframe_fixture", "approved_order_details"], ["rowframe_fixture", "approved_orders"],
  ]);

  const { profile } = await json(await operator.get(connection), 200);
  await json(await operator.setProfile({
    ...profile,
    name: "Catalog verification",
    database: "rowframe_fixture_test",
    allowedSchemas: ["rowframe_fixture_test", "rowframe_catalog", "rowframe_catalog_targets"],
    allowedViews: [
      { schema: "rowframe_catalog_views", view: "inspection_summary" },
      { schema: "rowframe_catalog_views", view: "table_in_view_list" },
    ],
  }), 200);

  const all = await json(await operator.get(catalog()), 200);
  assert.deepEqual(all.sources.map(({ schema, name, kind }) => [schema, name, kind]), [
    ["rowframe_catalog", "column_scope", "table"],
    ["rowframe_catalog", "inspections", "table"],
    ["rowframe_catalog_targets", "locations", "table"],
    ["rowframe_catalog_views", "inspection_summary", "view"],
    ["rowframe_fixture_test", "approved_order_details", "view"],
    ["rowframe_fixture_test", "approved_orders", "view"],
  ]);
  assert.equal(all.nextCursor, undefined);
  const [columnScope, inspections, location, summary] = all.sources;
  assert.deepEqual(columnScope.columns.map(({ name }) => name), ["visible_id"]);
  assert.deepEqual(columnScope.primaryKey.parts.map(({ column }) => column), ["visible_id"]);
  assert.deepEqual(columnScope.uniqueIndexes, []);
  assert.equal(columnScope.keyEvidence, "partial");
  assert.deepEqual(summary.columns.map(({ name }) => name), ["site_id", "reading"]);
  assert.equal(summary.primaryKey, undefined);
  assert.equal(summary.keyEvidence, "unavailable");
  assert.deepEqual(summary.foreignKeys, []);
  assert.deepEqual(summary.uniqueIndexes, []);
  assert.equal(location.keyEvidence, "available");
  assert.deepEqual(location.primaryKey.parts.map(({ column, position }) => [column, String(position)]),
    sql(`SELECT COLUMN_NAME, SEQ_IN_INDEX FROM information_schema.STATISTICS
      WHERE TABLE_SCHEMA = 'rowframe_catalog_targets' AND TABLE_NAME = 'locations' AND INDEX_NAME = 'PRIMARY'
      ORDER BY SEQ_IN_INDEX`));
  assert.deepEqual(location.uniqueIndexes, [{
    name: "location_code", parts: [{ column: "code", position: 1 }, { column: "site_id", position: 2 }],
  }]);
  assert.deepEqual(inspections.columns.find(({ name }) => name === "reading"), {
    name: "reading", dataType: "decimal", columnType: "decimal(12,3)", nullable: true, position: 6,
  });
  assert.equal(inspections.keyEvidence, "partial");
  assert.deepEqual(inspections.uniqueIndexes, [{
    name: "reading_reference", parts: [{ column: "reference", position: 1, prefixLength: 5 }, { column: "location_id", position: 2 }],
  }]);
  assert.equal(inspections.foreignKeys.length, 1);
  const [relationship] = inspections.foreignKeys;
  assert.equal(relationship.name, "inspection_location");
  assert.deepEqual(relationship.references, { schema: "rowframe_catalog_targets", name: "locations" });
  assert.deepEqual(relationship.parts.map(({ column, position, referencedColumn, referencedPosition }) =>
    [column, String(position), referencedColumn, String(referencedPosition)]), sql(`
      SELECT COLUMN_NAME, ORDINAL_POSITION, REFERENCED_COLUMN_NAME, POSITION_IN_UNIQUE_CONSTRAINT
      FROM information_schema.KEY_COLUMN_USAGE
      WHERE TABLE_SCHEMA = 'rowframe_catalog' AND TABLE_NAME = 'inspections' AND CONSTRAINT_NAME = 'inspection_location'
      ORDER BY ORDINAL_POSITION`));
  assert.ok(!JSON.stringify(all).match(/outside_location|hidden_location|inspection_outside|inspection_hidden|write_only|table_in_view_list|hidden_text/));
  assert.deepEqual(await json(await operator.get(details("rowframe_catalog", "inspections")), 200), { sources: [inspections] });
  assert.deepEqual(await json(await operator.get(details("rowframe_catalog_outside", "outside_location")), 200), { sources: [] });
  assert.deepEqual(await json(await operator.get(details("rowframe_catalog_targets", "hidden_location")), 200), { sources: [] });

  const first = await json(await operator.get(catalog() + "?schema=rowframe_catalog&limit=1"), 200);
  assert.deepEqual(first.sources, [columnScope]);
  assert.ok(first.nextCursor);
  const cursor = encodeURIComponent(first.nextCursor);
  const last = await json(await operator.get(catalog() + "?schema=rowframe_catalog&limit=1&cursor=" + cursor), 200);
  assert.deepEqual(last, { sources: [inspections] });
  for (const suffix of ["?limit=0", "?limit=51", "?cursor=invalid", "?schema=rowframe_catalog_views&cursor=" + cursor]) {
    await json(await operator.get(catalog() + suffix), 400, "invalid_catalog_request");
  }
  const developmentRead = await json(await otherOperator.get(catalog("fixture")), 200);
  assert.ok(developmentRead.sources.every(({ schema }) => schema === "rowframe_fixture"));

  sql("REVOKE SELECT ON rowframe_catalog_targets.locations FROM 'rowframe_query'@'127.0.0.1'");
  try {
    assert.deepEqual(await json(await operator.get(details("rowframe_catalog_targets", "locations")), 200), { sources: [] });
    const { sources: [afterRevoke] } = await json(await operator.get(details("rowframe_catalog", "inspections")), 200);
    assert.deepEqual(afterRevoke.foreignKeys, []);
    assert.equal(afterRevoke.keyEvidence, "partial");
  } finally {
    sql("GRANT SELECT ON rowframe_catalog_targets.locations TO 'rowframe_query'@'127.0.0.1'");
  }

  const wideColumns = Array.from({ length: 700 }, (_, index) => `value_${index + 1} TINYINT`).join(", ");
  const wideTables = ["wide_a", "wide_b", "wide_c"];
  try {
    sql(wideTables.map((table) => `
      CREATE TABLE rowframe_catalog.${table} (${wideColumns}) ENGINE = InnoDB;
      GRANT SELECT ON rowframe_catalog.${table} TO 'rowframe_query'@'127.0.0.1';
    `).join("\n"));
    await json(await operator.get(catalog() + "?schema=rowframe_catalog"), 422, "catalog_limit_exceeded");
    const narrowed = await json(await operator.get(details("rowframe_catalog", "wide_a")), 200);
    assert.equal(narrowed.sources[0].columns.length, 700);
    assert.equal(narrowed.sources[0].keyEvidence, "unavailable");
  } finally {
    for (const table of wideTables) sql(`DROP TABLE IF EXISTS rowframe_catalog.${table}`);
  }

  console.log("Verified workspace-scoped MySQL discovery, ordered composite keys, column grants, withheld references, and catalog paging.");
} finally {
  rmSync(profileFile, { force: true });
}
