//
//  check-configured-workspaces.mjs
//  RowFrame
//
//  Copyright (c) 2026 Jerry Hale.
//
//  This file is part of RowFrame and is licensed under the GNU Affero
//  General Public License, version 3 only. See LICENSE for the full text.
//
//  SPDX-License-Identifier: AGPL-3.0-only
//

// Exercise workspace isolation by running and refreshing reports before and after narrowing a grant.

import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { setTimeout as pause } from "node:timers/promises";
import { signIn } from "../Identity/fixture-browser.mjs";
import { compareHierarchy } from "./check-pivot-hierarchy.mjs";
import { savedDefinition } from "./report-fixture.mjs";

const encode = (value) => Buffer.from(value).toString("base64url");
const source = (schema, name) => `source.${encode(schema)}.${encode(name)}`;
const field = (name) => "field." + encode(name);
const table = "rowframe_fixture.approved_order_details";
const bound = source("rowframe_fixture", "approved_order_details");
const unbound = source("rowframe_catalog", "inspections");
const datasets = "/api/v1/datasets";
const pivots = "/api/v1/pivots";
const reports = "/api/v1/reports";
const customer = field("customer_number");
const members = `${datasets}/${bound}/fields/${customer}/members`;
const pivot = {
  datasetId: bound, rows: [customer], columns: [field("product_line")],
  measures: ["sum." + encode("quantity_ordered"), "row-count"], filters: [], inputs: [],
};

export function configureWorkspaceDatabases(work, ids, allowedSchemas = ["rowframe_catalog"]) {
  const { ROWFRAME_MYSQL_TEST_ADMIN_CNF, ROWFRAME_MYSQL_QUERY_PASSWORD_FILE, ROWFRAME_MYSQL_CA, ROWFRAME_MYSQL_PORT } = process.env;
  const port = Number(ROWFRAME_MYSQL_PORT);
  assert.ok(ROWFRAME_MYSQL_TEST_ADMIN_CNF && ROWFRAME_MYSQL_QUERY_PASSWORD_FILE && ROWFRAME_MYSQL_CA &&
    Number.isInteger(port) && port > 0, "Use the disposable workspace workflow for --mysql.");
  const directory = join(work, "profiles");
  const resources = join(work, "mysql-resources.json");
  const network = join(work, "mysql-network.json");
  const write = (path, value) => writeFileSync(path, JSON.stringify(value), { mode: 0o600 });
  const references = { secretRef: "sales-reader", tlsTrust: "sales-ca" };
  mkdirSync(directory, { mode: 0o700 });
  write(resources, {
    secrets: { "sales-reader": { username: "rowframe_query", passwordFile: ROWFRAME_MYSQL_QUERY_PASSWORD_FILE } },
    trust: { "sales-ca": ROWFRAME_MYSQL_CA },
  });
  write(network, [{
    host: "127.0.0.1", address: "127.0.0.1", port,
    workspaceProfiles: Object.fromEntries(ids.map((id) => [id, [references]])),
  }]);
  for (const id of ids) {
    write(join(directory, id + ".json"), {
      name: "Disposable sales", host: "127.0.0.1", port, database: "rowframe_fixture", ...references,
      allowedSchemas,
      allowedViews: [{ schema: "rowframe_fixture", view: "approved_order_details" }],
    });
  }
  return { ROWFRAME_MYSQL_PROFILE_DIR: directory, ROWFRAME_MYSQL_PROFILE_RESOURCES_FILE: resources,
    ROWFRAME_MYSQL_NETWORK_POLICY_FILE: network };
}

function sql(statement) {
  return execFileSync(process.env.MYSQL_BIN ?? "mysql", [
    `--defaults-file=${process.env.ROWFRAME_MYSQL_TEST_ADMIN_CNF}`, "--batch", "--skip-column-names",
    "--execute", statement,
  ], { encoding: "utf8", timeout: 5000 }).trimEnd().split("\n");
}

async function json(response, expected, code) {
  const body = await response.json();
  assert.equal(response.status, expected, JSON.stringify(body));
  if (code) assert.equal(body.code, code);
  return body;
}

async function session(browser, subject, workspace) {
  const client = browser();
  await signIn(client, subject, workspace);
  const status = await json(await client.request("/api/v1/session"), 200);
  assert.equal(status.user.id, subject);
  assert.equal(status.workspace.id, workspace);
  return {
    get: (path) => client.request(path),
    post: (path, body) => client.request(path, {
      method: "POST", headers: { Origin: client.origin, "X-CSRF-Token": status.csrfToken, "Content-Type": "application/json" },
      ...(body === undefined ? {} : { body: JSON.stringify(body) }),
    }),
  };
}

async function result(client, accepted, where = "TRUE") {
  for (let attempt = 0; attempt < 60; attempt++) {
    const state = await json(await client.get(pivots + "/" + accepted.queryId), 200);
    if (state.status === "completed") {
      compareHierarchy(state.result, {
        rows: ["customer_number"], columns: ["BINARY product_line"], measures: ["SUM(quantity_ordered)", "COUNT(*)"],
        source: table + " WHERE " + where, sql,
      });
      return;
    }
    assert.ok(state.status === "running" || state.status === "queued", JSON.stringify(state));
    await pause(75);
  }
  assert.fail("Configured workspace pivot did not complete.");
}

export async function checkConfiguredWorkspaces({ browser, workspace, review, analyst, restricted, roster, writeRoster }) {
  const broad = await session(browser, analyst, workspace);
  const limited = await session(browser, restricted, workspace);
  const administrator = await session(browser, "sales-admin", workspace);
  const peer = await session(browser, analyst.toUpperCase(), workspace);
  const other = await session(browser, analyst, review);
  const ownConnection = `/api/v1/workspaces/${workspace}/connection`;
  await json(await administrator.get(ownConnection), 200);
  await json(await administrator.get(`/api/v1/workspaces/${review}/connection`), 403, "connection_setup_forbidden");
  await json(await broad.get(ownConnection), 403, "connection_setup_forbidden");

  const broadList = await json(await broad.get(datasets), 200);
  assert.ok(broadList.datasets.some(({ id }) => id === bound));
  assert.ok(broadList.datasets.some(({ id }) => id === unbound));
  const limitedList = await json(await limited.get(datasets), 200);
  assert.deepEqual(limitedList.datasets.map(({ id }) => id), [bound]);
  await json(await limited.get(datasets + "/" + unbound), 404, "dataset_source_unavailable");
  await json(await limited.post(pivots, { ...pivot, datasetId: unbound }), 404, "dataset_source_unavailable");

  const metadata = await json(await limited.get(datasets + "/" + bound), 200);
  assert.deepEqual(metadata.fields.map(({ id }) => id).sort(),
    [customer, field("product_line"), field("quantity_ordered")].sort());
  await json(await limited.get(`${datasets}/${bound}/fields/${field("customer_name")}/members`), 404);
  await json(await limited.post(pivots, { ...pivot, rows: [field("customer_name")] }), 422, "invalid_pivot");
  const broadMembers = await json(await broad.get(members + "?limit=4"), 200);
  assert.ok(broadMembers.members.some(({ id }) => id === "145"));
  const restrictedMembers = await json(await limited.get(members), 200);
  assert.deepEqual(restrictedMembers.members.map(({ id }) => id), ["124", "141"]);
  const firstMemberPage = await json(await limited.get(members + "?limit=1"), 200);
  assert.ok(firstMemberPage.nextCursor);

  await result(broad, await json(await broad.post(pivots, pivot), 202));
  const prior = await json(await limited.post(pivots, pivot), 202);
  await result(limited, prior, "customer_number IN (124, 141)");
  const save = async (client, name, definition) =>
    json(await client.post(reports, { name, definition: savedDefinition(definition) }), 201);
  const broadReport = await save(broad, "Broad sales totals", pivot);
  const limitedReport = await save(limited, "Restricted sales totals", pivot);
  const pinned = await save(limited, "Customer 141", { ...pivot, filters: [
    { fieldId: customer, operator: "equals", value: { type: "integer", value: "141" } },
  ] });
  assert.deepEqual(sql(`SELECT workspace_id, owner_issuer, owner_id FROM rowframe_reports.saved_reports WHERE id = '${broadReport.id}'`),
    [`${workspace}\t${roster.find((entry) => entry.subject === analyst).issuer}\t${analyst}`]);

  const broadPath = reports + "/" + broadReport.id;
  await result(broad, await json(await broad.post(broadPath + "/refresh"), 202));
  await result(limited, await json(await limited.post(reports + "/" + limitedReport.id + "/refresh"), 202),
    "customer_number IN (124, 141)");
  for (const isolated of [peer, other]) {
    assert.deepEqual(await json(await isolated.get(reports), 200), { reports: [] });
    await json(await isolated.get(broadPath), 404, "report_not_found");
    await json(await isolated.post(broadPath + "/refresh"), 404, "report_not_found");
  }

  writeRoster(roster.map((member) => member.subject === restricted ? { ...member, customerIDs: ["124"] } : member));
  try {
    await json(await limited.get(pivots + "/" + prior.queryId), 404, "query_not_found");
    await json(await limited.get(members + "?limit=1&cursor=" + encodeURIComponent(firstMemberPage.nextCursor)),
      400, "invalid_member_search");
    const narrowed = await json(await limited.get(members), 200);
    assert.deepEqual(narrowed.members.map(({ id }) => id), ["124"]);
    await json(await limited.post(reports + "/" + pinned.id + "/refresh"), 403, "filter_forbidden");
    await result(limited, await json(await limited.post(reports + "/" + limitedReport.id + "/refresh"), 202), "customer_number = 124");
    writeRoster(roster.filter(({ subject }) => subject !== restricted));
    await json(await limited.get(datasets), 401, "authentication_required");
  } finally {
    writeRoster(roster);
  }
  console.log("Verified configured workspace access, SQL totals on Run and Refresh, isolated reports, and live grant narrowing.");
}
