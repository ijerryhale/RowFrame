//
//  check-joins.mjs
//  RowFrame
//
//  Copyright (c) 2026 Jerry Hale.
//
//  This file is part of RowFrame and is licensed under the GNU Affero
//  General Public License, version 3 only. See LICENSE for the full text.
//
//  SPDX-License-Identifier: AGPL-3.0-only
//

// Check how composite keys, cardinality evidence, and administrator approval determine which joins are usable.

import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { existsSync, rmSync } from "node:fs";
import { join } from "node:path";
import { app, FixtureBrowser, signIn } from "../Identity/fixture-browser.mjs";

const directory = process.env.ROWFRAME_MYSQL_PROFILE_DIR;
const cnf = process.env.ROWFRAME_MYSQL_TEST_ADMIN_CNF;
assert.ok(directory && cnf, "Use the disposable workspace fixture.");
const workspace = "fixture-test";
const profileFile = join(directory, workspace + ".json");
const approvalsDirectory = join(directory, "joins");
assert.ok(!existsSync(profileFile) && !existsSync(approvalsDirectory));
const connection = "/api/v1/workspaces/" + workspace + "/connection";
const encode = (text) => Buffer.from(text).toString("base64url");
const sourceId = (schema, name) => "source." + encode(schema) + "." + encode(name);
const source = sourceId("rowframe_catalog", "inspections");
const details = sourceId("rowframe_catalog_targets", "location_details");
const locations = sourceId("rowframe_catalog_targets", "locations");
const joins = (id = source) => "/api/v1/workspaces/" + workspace + "/dataset-definitions/" + id + "/join-paths";
const mapping = (schema, name, columns = ["site_id", "location_id"]) => ({
  target: { schema, name }, pairs: columns.map((column) => ({ baseColumn: column, targetColumn: column })),
});
const proposal = (candidate, changes = {}) => ({
  path: candidate.path, direction: candidate.direction, relationship: candidate.relationship, joinType: "left",
  baseGrain: "One row per inspection", evidenceRevision: candidate.evidenceRevision, ...changes,
});

function sql(statement) {
  return execFileSync(process.env.MYSQL_BIN ?? "mysql", [
    "--defaults-file=" + cnf, "--batch", "--skip-column-names", "--execute", statement,
  ], { encoding: "utf8", timeout: 5000 }).trim();
}

async function client(account, scope = workspace) {
  const browser = new FixtureBrowser();
  await signIn(browser, account, scope);
  const { csrfToken } = await (await browser.request("/api/v1/session")).json();
  return {
    get: (path) => browser.request(path),
    write: (method, path, body, token = csrfToken) => browser.request(path, {
      method, headers: { Origin: app, "X-CSRF-Token": token, "Content-Type": "application/json" }, body: JSON.stringify(body),
    }),
  };
}

async function json(response, status, code) {
  const body = await response.json();
  assert.equal(response.status, status, JSON.stringify(body));
  if (code) assert.equal(body.code, code, JSON.stringify(body));
  return body;
}

try {
  const operator = await client("fixture-test-admin");
  const analyst = await client("fixture-analyst");
  const otherOperator = await client("fixture-admin", "fixture");
  const { profile } = await json(await operator.get(connection), 200);
  const allowedViews = ["unique_locations", "repeated_locations", "unverified_locations"].map((view) =>
    ({ schema: "rowframe_catalog_views", view }));
  await json(await operator.write("PUT", connection, {
    ...profile, allowedSchemas: ["rowframe_catalog", "rowframe_catalog_targets"], allowedViews,
  }), 200);
  await json(await analyst.get(joins()), 403, "dataset_publication_forbidden");
  await json(await otherOperator.get(joins()), 403, "dataset_publication_forbidden");

  const initial = await json(await operator.get(joins()), 200);
  assert.deepEqual(initial.approvals, []);
  assert.equal(initial.candidates.length, 1);
  const [candidate] = initial.candidates;
  assert.deepEqual(candidate.base, { schema: "rowframe_catalog", name: "inspections" });
  assert.equal(candidate.relationship, "manyToOne");
  assert.equal(candidate.direction, "baseToTarget");
  assert.deepEqual(candidate.evidence, { method: "uniqueIndex", foreignKey: "inspection_location", targetUniqueKey: "PRIMARY" });
  const pairs = sql("SELECT COLUMN_NAME, REFERENCED_COLUMN_NAME FROM information_schema.KEY_COLUMN_USAGE " +
    "WHERE TABLE_SCHEMA='rowframe_catalog' AND TABLE_NAME='inspections' AND CONSTRAINT_NAME='inspection_location' " +
    "ORDER BY COLUMN_NAME").split("\n").map((row) => row.split("\t"));
  assert.deepEqual(candidate.path.pairs.map(({ baseColumn, targetColumn }) => [baseColumn, targetColumn]), pairs);

  const approve = (request, id = source, user = operator) => user.write("PUT", joins(id), request);
  const verify = (path, id = source) => operator.write("POST", joins(id) + "/verify", path);
  await json(await approve(proposal(candidate), source, analyst), 403, "dataset_publication_forbidden");
  await json(await operator.write("PUT", joins(), proposal(candidate), "invalid"), 403, "csrf_invalid");
  for (const setting of ["direction", "joinType", "baseGrain"]) {
    const incomplete = proposal(candidate);
    delete incomplete[setting];
    await json(await approve(incomplete), 422, "invalid_join_path");
  }
  await json(await verify(mapping("rowframe_catalog_targets", "locations", ["site_id"])), 422, "join_key_unverified");
  await json(await verify(mapping("rowframe_catalog", "inspections"), locations), 422, "join_key_unverified");
  await json(await verify(mapping("rowframe_catalog_targets", "hidden_location", ["hidden_id"])), 422, "join_target_unavailable");
  await json(await verify(mapping("rowframe_catalog_outside", "outside_location", ["outside_id"])), 422, "join_target_unavailable");
  await json(await approve(proposal(candidate, { relationship: "oneToOne" })), 422, "join_relationship_unverified");
  await json(await approve(proposal(candidate, { evidenceRevision: "0".repeat(64) })), 409, "join_evidence_changed");
  const approved = await json(await approve(proposal(candidate)), 200);
  assert.deepEqual(approved.candidate, candidate);
  assert.equal(approved.status, "approved");
  assert.equal(approved.baseGrain, "One row per inspection");
  assert.equal(approved.joinType, "left");
  assert.equal(approved.preserveUnmatched, true);
  await json(await approve(proposal(candidate)), 409, "join_approval_changed");

  const detailPaths = await json(await operator.get(joins(details)), 200);
  const [oneToOne] = detailPaths.candidates;
  assert.equal(oneToOne.relationship, "oneToOne");
  assert.equal(oneToOne.evidence.baseUniqueKey, "location_details_key");
  const inner = await json(await approve(proposal(oneToOne, {
    joinType: "inner", baseGrain: "One row per location detail",
  }), details), 200);
  assert.equal(inner.preserveUnmatched, false);
  assert.deepEqual((await json(await operator.get(joins(details)), 200)).approvals, [inner]);

  await json(await verify(mapping("rowframe_catalog_views", "unverified_locations")), 422, "join_view_unverified");
  await json(await verify(mapping("rowframe_catalog_views", "repeated_locations")), 422, "join_fanout");
  const viewPath = mapping("rowframe_catalog_views", "unique_locations");
  const verifiedView = await json(await verify(viewPath), 200);
  assert.deepEqual(verifiedView.evidence, { method: "viewScan" });
  const view = await json(await approve(proposal(verifiedView)), 200);
  assert.equal(view.status, "approved");
  assert.deepEqual((await json(await operator.get(joins()), 200)).approvals, [approved, view]);

  // The pivot metadata still comes from the selected base after approval.
  const selected = await json(await analyst.get("/api/v1/datasets/" + source), 200);
  const targetCode = "field." + encode("code");
  assert.ok(!selected.fields.some(({ id }) => id === targetCode));
  await json(await analyst.write("POST", "/api/v1/pivots", {
    datasetId: source, rows: [targetCode], columns: [], measures: ["row-count"], filters: [], inputs: [],
  }), 422, "invalid_pivot");

  const alterForeignKey = (old, replacement) => sql("ALTER TABLE rowframe_catalog.inspections DROP FOREIGN KEY " + old +
    ", ADD CONSTRAINT " + replacement + " FOREIGN KEY (site_id, location_id) " +
    "REFERENCES rowframe_catalog_targets.locations (site_id, location_id)");
  alterForeignKey("inspection_location", "inspection_location_reviewed");
  await json(await approve(proposal(candidate, { expectedRevision: approved.revision })), 409, "join_evidence_changed");
  const changed = await json(await operator.get(joins()), 200);
  assert.equal(changed.candidates[0].evidence.foreignKey, "inspection_location_reviewed");
  assert.equal(changed.approvals[0].status, "needsReview");
  assert.equal(changed.approvals[1].status, "approved");
  alterForeignKey("inspection_location_reviewed", "inspection_location");
  const restored = await json(await operator.get(joins()), 200);
  assert.equal(restored.candidates[0].evidenceRevision, candidate.evidenceRevision);
  assert.equal(restored.approvals[0].status, "needsReview");
  const reapproved = await json(await approve(proposal(restored.candidates[0], {
    expectedRevision: restored.approvals[0].revision,
  })), 200);
  assert.equal(reapproved.status, "approved");

  sql("ALTER TABLE rowframe_catalog_targets.location_details RENAME INDEX location_details_key TO location_details_key_v2");
  const newKey = await json(await operator.get(joins(details)), 200);
  assert.equal(newKey.candidates[0].evidence.baseUniqueKey, "location_details_key_v2");
  assert.equal(newKey.approvals[0].status, "needsReview");
  sql("CREATE OR REPLACE SQL SECURITY DEFINER VIEW rowframe_catalog_views.unique_locations AS " +
    "SELECT site_id, location_id FROM rowframe_catalog.inspections");
  const staleView = await json(await operator.get(joins()), 200);
  assert.equal(staleView.approvals.find(({ candidate }) => candidate.id === view.candidate.id).status, "needsReview");
  await json(await verify(viewPath), 422, "join_fanout");
  sql("CREATE OR REPLACE SQL SECURITY DEFINER VIEW rowframe_catalog_views.unique_locations AS " +
    "SELECT site_id, location_id FROM rowframe_catalog_targets.locations");
  console.log("Verified exact composite pairs, one-to-one and view evidence, admin approval, fan-out rejection, and persistent key invalidation.");
} finally {
  rmSync(profileFile, { force: true });
  rmSync(approvalsDirectory, { recursive: true, force: true });
}
