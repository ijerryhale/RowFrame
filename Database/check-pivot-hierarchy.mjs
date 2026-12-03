//
//  check-pivot-hierarchy.mjs
//  RowFrame
//
//  Copyright (c) 2026 Jerry Hale.
//
//  This file is part of RowFrame and is licensed under the GNU Affero
//  General Public License, version 3 only. See LICENSE for the full text.
//
//  SPDX-License-Identifier: AGPL-3.0-only
//

// Shared assertions for pivot axis paths, hierarchy depth, and detail positions.

import assert from "node:assert/strict";

function pathMembers(members) {
  return members.map(({ memberId }) => memberId?.startsWith("text.") ? Buffer.from(memberId.slice(5), "base64url").toString() : memberId);
}

function checkPaths(paths, detail, depth) {
  const byKey = new Map();
  const detailIndexes = [];
  for (const path of paths) {
    assert.equal(path.level, path.members.length);
    assert.ok(path.level >= 0 && path.level <= depth);
    assert.ok(!byKey.has(path.key), "An axis path key must be unique.");
    const identities = path.members.map(({ fieldId, memberId }) => [fieldId, memberId]);
    assert.deepEqual(JSON.parse(Buffer.from(path.key, "base64url").toString()), identities);
    byKey.set(path.key, path);
    if (path.detailIndex !== undefined) {
      assert.equal(path.level, depth);
      assert.deepEqual(detail[path.detailIndex].members, path.members);
      detailIndexes.push(path.detailIndex);
    }
  }
  assert.equal(paths.filter(({ level }) => level === 0).length, 1);
  assert.deepEqual(detailIndexes.sort((a, b) => a - b), detail.map((_, index) => index));
  return byKey;
}

export function compareHierarchy(result, { rows, columns, measures, source, sql, engine = "mysql" }) {
  const hierarchy = result.hierarchy;
  assert.equal(Boolean(hierarchy), rows.length > 1 || columns.length > 1);
  const rowPaths = hierarchy && checkPaths(hierarchy.rowPaths, result.rows, rows.length);
  const columnPaths = hierarchy && checkPaths(hierarchy.columnPaths, result.columns, columns.length);
  if (hierarchy) assert.equal(hierarchy.measureRollups.length, measures.length);

  const expected = [];
  for (let rowLevel = 0; rowLevel <= rows.length; rowLevel++) {
    for (let columnLevel = 0; columnLevel <= columns.length; columnLevel++) {
      const rowAliases = rows.slice(0, rowLevel).map((_, index) => `r${index}`);
      const colAliases = columns.slice(0, columnLevel).map((_, index) => `c${index}`);
      const measureAliases = measures.map((_, index) => `m${index}`);
      const group = [...rowAliases, ...colAliases];
      // Serialize aggregates before their derived columns can narrow decimal precision.
      const postgres = engine === "postgresql";
      const exactMeasures = measures.map((measure) => postgres ? `CAST(${measure} AS text)` : `CAST(${measure} AS CHAR(90) CHARACTER SET ascii)`);
      const expressions = [...rows.slice(0, rowLevel), ...columns.slice(0, columnLevel), ...exactMeasures];
      const projection = [...group, ...measureAliases].map((alias, index) => `${expressions[index]} AS ${alias}`).join(", ");
      const selectGroups = group.length && !postgres ? "SELECT SQL_BIG_RESULT" : "SELECT";
      const groupBy = group.length ? " GROUP BY " + group.join(", ") : "";
      const array = postgres ? "json_build_array" : "JSON_ARRAY";
      const json = (aliases) => `${array}(${aliases.map((alias) => `CAST(${alias} AS ${postgres ? "text" : "CHAR"})`).join(", ")})`;
      const select = `SELECT ${array}(${rowLevel}, ${columnLevel}, ${json(rowAliases)}, ${json(colAliases)}, ${array}(${measureAliases.join(", ")}))`;
      const scopedSource = typeof source === "function" ? source(rowLevel, columnLevel) : source;
      expected.push(...sql(`${select} FROM (${selectGroups} ${projection} FROM ${scopedSource}${groupBy}) reference`).map((line) =>
        JSON.stringify(JSON.parse(line))));
    }
  }
  const observed = [];
  const add = (rowLevel, columnLevel, row, column, values) => {
    assert.equal(row.length, rowLevel);
    assert.equal(column.length, columnLevel);
    observed.push(JSON.stringify([rowLevel, columnLevel, pathMembers(row), pathMembers(column), values.map((value) => value?.value ?? null)]));
  };
  for (const { row, column, values } of result.cells) {
    add(rows.length, columns.length, result.rows[row].members, result.columns[column].members, values);
  }
  for (const { rowLevel, columnLevel, row, column, values } of result.totals) {
    assert.ok(rowLevel === 0 || rowLevel === rows.length);
    assert.ok(columnLevel === 0 || columnLevel === columns.length);
    add(rowLevel, columnLevel, row === undefined ? [] : result.rows[row].members,
      column === undefined ? [] : result.columns[column].members, values);
  }
  for (const cell of hierarchy?.subtotals ?? []) {
    const { rowLevel, columnLevel, rowKey, columnKey, values } = cell;
    const row = rowPaths.get(rowKey);
    const column = columnPaths.get(columnKey);
    assert.equal(row?.level, rowLevel);
    assert.equal(column?.level, columnLevel);
    assert.ok((rowLevel > 0 && rowLevel < rows.length) || (columnLevel > 0 && columnLevel < columns.length));
    add(rowLevel, columnLevel, row.members, column.members, values);
  }
  assert.equal(new Set(observed).size, observed.length, "Each grouping and pair of paths must have one cell.");
  assert.deepEqual(observed.sort(), expected.sort());
}
