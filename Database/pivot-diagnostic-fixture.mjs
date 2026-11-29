//
//  pivot-diagnostic-fixture.mjs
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
import { readFileSync } from "node:fs";

export const diagnosticLog = process.env.ROWFRAME_TEST_SERVICE_LOG;
export const serverID = /^[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$/;

export function pivotDiagnostics(log = readFileSync(diagnosticLog, "utf8")) {
  const marker = "Pivot diagnostics ";
  return log.split("\n").filter((line) => line.includes(marker)).map((line) => {
    const payload = line.slice(line.indexOf(marker) + marker.length, line.lastIndexOf("}") + 1);
    return JSON.parse(payload);
  });
}

export function assertTerminal(events, queryId, status, reason) {
  const scoped = events.filter((event) => event.query_id === queryId);
  const accepted = scoped.find((event) => event.event === "accepted");
  assert.ok(accepted, "The query needs a planning record.");
  assert.ok(Number.isInteger(accepted.planning_ms) && accepted.planning_ms >= 0);
  const terminal = scoped.filter((event) => event.event === "terminal");
  assert.equal(terminal.length, 1, "The query needs exactly one terminal record.");
  const [outcome] = terminal;
  assert.equal(outcome.request_id, accepted.request_id);
  assert.equal(outcome.operation, accepted.operation);
  assert.equal(outcome.status, status);
  assert.equal(outcome.reason, reason);
  assert.ok(Number.isInteger(outcome.execution_ms) && outcome.execution_ms >= 0);
  return { accepted, outcome, scoped };
}
