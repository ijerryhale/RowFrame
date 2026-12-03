//
//  postgres-grouping-benchmark.mjs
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

export function postgresBenchmarkSQL(statement) {
  const env = process.env;
  return execFileSync(env.ROWFRAME_TEST_POSTGRES_PSQL, ["-XqAtw", "-v", "ON_ERROR_STOP=1", "-h",
    env.ROWFRAME_TEST_POSTGRES_FIXTURE, "-p", env.ROWFRAME_TEST_POSTGRES_PORT,
    "-U", "rowframe_fixture_admin", "-d", "rowframe_fixture", "-c", statement],
  { encoding: "utf8", timeout: 10000 }).trimEnd().split("\n");
}

const median = (values) => [...values].sort((a, b) => a - b)[Math.floor(values.length / 2)];
const axes = (depth) => depth === 1 ? [["row_leaf"], ["column_leaf"]] :
  [["row_parent", "row_leaf"], ["column_parent", "column_leaf"]];

function statements(sample, predicate, depth) {
  const [rows, columns] = axes(depth);
  const scope = `scoped_rows AS MATERIALIZED (SELECT * FROM rowframe_grouping.samples WHERE sample = ${sample} AND (${predicate}))`;
  const prefixes = (axis) => [[], ...axis.map((_, index) => axis.slice(0, index + 1))];
  const combinations = prefixes(rows).flatMap((row) => prefixes(columns).map((column) => ({ row, column })));
  const values = "jsonb_build_array(count(*)::text, sum(amount)::text, count(amount)::text, count(DISTINCT customer)::text)";
  const tags = (axis) => axis.map((field) => `(1 - GROUPING(${field}))`).join(" + ");
  const dimensions = [...rows, ...columns];
  const packed = (keys, conditional) => dimensions.map((field) => conditional
    ? `CASE WHEN GROUPING(${field}) = 0 THEN jsonb_build_array(${field}::text, min(${field})) ELSE '[]'::jsonb END`
    : keys.includes(field) ? `jsonb_build_array(${field}::text, min(${field}))` : `'[]'::jsonb`).join(" || ");
  const union = combinations.map(({ row, column }) => {
    const keys = row.concat(column);
    return `SELECT ${row.length} AS r, ${column.length} AS c, ${packed(keys, false)} AS dimensions, ${values} AS values
      FROM scoped_rows ${keys.length ? "GROUP BY " + keys.join(", ") : "HAVING count(*) >= 0"}`;
  }).join(" UNION ALL ");
  const sets = combinations.map(({ row, column }) => `(${row.concat(column).join(", ")})`).join(", ");
  const grouping = `SELECT ${tags(rows)}, ${tags(columns)}, ${packed([], true)}, ${values}
    FROM scoped_rows GROUP BY GROUPING SETS (${sets})`;
  return { scope, union, grouping };
}

export function benchmarkPostgresGrouping(sql) {
  const query = (statement) => sql(`SET ROLE rowframe_query; ${statement}`);
  for (const [role, predicate] of [["broad", "TRUE"], ["restricted", "customer IN (124, 141)"]]) {
    for (const [shape, sample, depth] of [["wide", 3, 1], ["sparse", 4, 2], ["null and case", 2, 2], ["empty", 0, 2]]) {
      const { scope, union, grouping } = statements(sample, predicate, depth);
      assert.equal(query(`WITH ${scope}, tagged AS (${union}), candidate AS (${grouping})
        SELECT NOT EXISTS ((SELECT * FROM tagged EXCEPT ALL SELECT * FROM candidate)
          UNION ALL (SELECT * FROM candidate EXCEPT ALL SELECT * FROM tagged))`)[0], "t", `${role} ${shape} groups differ`);
      if (sample !== 3 && sample !== 4) continue;
      const samples = { union: [], grouping: [] };
      for (let attempt = 0; attempt < 6; attempt++) {
        for (const plan of attempt % 2 === 0 ? ["union", "grouping"] : ["grouping", "union"]) {
          const statement = plan === "union" ? union : grouping;
          const [explain] = JSON.parse(query(`EXPLAIN (ANALYZE, TIMING OFF, FORMAT JSON) WITH ${scope} ${statement}`).join("\n"));
          const elapsed = explain["Execution Time"];
          assert.ok(Number.isFinite(elapsed) && elapsed > 0);
          if (attempt > 0) samples[plan].push(elapsed);
        }
      }
      const result = { role, shape, unionMs: median(samples.union), groupingSetsMs: median(samples.grouping), samples };
      console.log("RF73 PostgreSQL grouping", JSON.stringify(result));
    }
  }
  console.log("RF73 PostgreSQL grouping parity passed in both row scopes.");
}
