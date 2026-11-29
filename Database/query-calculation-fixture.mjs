//
//  query-calculation-fixture.mjs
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

const comparison = (fieldId, type, value) => ({ fieldId, operator: "greaterThanOrEqual", value: { type, value } });
const member = (value) => ({ type: "member", value });

export const orderLines = {
  datasetId: "order-details",
  rows: ["customer-country", "customer"],
  columns: ["order-date", "product-line"],
  measures: ["sum-line-amount", "average-line-amount", "distinct-count-customer", "percent.row-count"],
  filters: [comparison("line-amount", "decimal", "0.20")],
  inputs: [],
};

export const restrictedOrders = {
  datasetId: "orders",
  rows: ["customer", "order-number"],
  columns: ["status", "customer-name"],
  measures: ["row-count"],
  filters: [comparison("order-number", "integer", "2")],
  inputs: [{ inputId: "selected-customer", values: ["124", "141"].map(member) }],
};

export function orderLinesReference(sql) {
  const scope = "rowframe_fixture.approved_order_details WHERE line_amount >= 0.20";
  return {
    rows: ["BINARY customer_country", "customer_number"],
    columns: ["order_date", "product_line_id"],
    measures: ["SUM(line_amount)", "AVG(line_amount)", "COUNT(DISTINCT customer_number)",
      `ROUND(CAST(COUNT(*) AS DECIMAL(65,20)) / NULLIF((SELECT COUNT(*) FROM ${scope}), 0), 4)`],
    source: scope,
    sql: (statement) => sql("SET SESSION div_precision_increment=4; " + statement).split("\n").filter(Boolean),
  };
}

export function restrictedOrdersReference(sql, schema) {
  return {
    rows: ["customer_number", "order_number"],
    columns: ["status_id", "BINARY customer_name"],
    measures: ["COUNT(*)"],
    source: `${schema}.approved_orders WHERE customer_number IN (124, 141) AND order_number >= 2`,
    sql,
  };
}

function displayValue(exact, measure) {
  if (measure.format === "percentage") {
    // These shares divide fixture row counts and the API provides four decimal places.
    return (Number(exact) * 100).toFixed(2) + "%";
  }
  const [whole, fraction] = exact.split(".");
  const number = new Intl.NumberFormat("en-US").format(BigInt(whole));
  return (measure.currencyCode ? measure.currencyCode + " " : "") + number + (fraction ? "." + fraction : "");
}

export function calculationTSV(result, cells) {
  const { rowPaths, columnPaths, subtotals } = result.hierarchy;
  const key = (...parts) => JSON.stringify(parts);
  const pathKeys = (paths) => new Map(paths.flatMap(({ level, detailIndex, key }) =>
    level === 0 || detailIndex !== undefined ? [[detailIndex, key]] : []));
  const rows = pathKeys(rowPaths);
  const columns = pathKeys(columnPaths);
  const remaining = new Map();
  function add(row, column, values) {
    assert.ok(row && column, "Each result group must resolve to two path keys.");
    result.measures.forEach((measure, index) => {
      assert.notEqual(values[index], undefined);
      const identity = key(row, column, measure.id);
      assert.equal(remaining.has(identity), false);
      remaining.set(identity, { value: values[index], measure });
    });
  }
  for (const { row, column, values } of [...result.cells, ...result.totals]) add(rows.get(row), columns.get(column), values);
  for (const { rowKey, columnKey, values } of subtotals) add(rowKey, columnKey, values);

  const lines = [];
  for (const { row, column, rowKey, columnKey, measureId, display, exact, missing } of cells) {
    const identity = key(rowKey, columnKey, measureId);
    const expected = remaining.get(identity);
    assert.equal(missing, !expected, identity);
    assert.equal(exact, expected?.value?.value ?? null, identity);
    assert.equal(display, expected ? (expected.value === null ? "NULL" : displayValue(expected.value.value, expected.measure)) : "—", identity);
    remaining.delete(identity);
    const line = lines[row] ?? (lines[row] = []);
    assert.equal(column, line.length, "Grid must include every column in order.");
    line.push(expected ? expected.value?.value ?? "NULL" : "");
  }
  assert.deepEqual([...remaining.keys()], [], "Every API value must be visible in the expanded grid.");
  assert.equal(lines.filter(Boolean).length, rowPaths.length, "Grid must include every row path.");
  const width = columnPaths.length * result.measures.length;
  assert.ok(lines.every((line) => line.length === width), "Grid must include every column path and measure.");
  return lines.map((line) => line.join("\t")).join("\n");
}
