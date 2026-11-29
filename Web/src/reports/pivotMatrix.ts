//
//  pivotMatrix.ts
//  RowFrame
//
//  Copyright (c) 2026 Jerry Hale.
//
//  This file is part of RowFrame and is licensed under the GNU Affero
//  General Public License, version 3 only. See LICENSE for the full text.
//
//  SPDX-License-Identifier: AGPL-3.0-only
//

import type { GridLayout, PivotGrid, VisiblePath } from "./pivotGrid";

export interface CellKey {
  rowKey: string;
  columnKey: string;
  measureId: string;
}

export interface Position {
  row: number;
  column: number;
}

interface CellRange {
  top: number;
  bottom: number;
  left: number;
  right: number;
}

interface GridSlot {
  key: string;
  entry: VisiblePath;
  measure?: number;
  groupStart: number;
  groupSize: number;
}

const slotKey = (path: string, measure?: string) => JSON.stringify([path, measure ?? null]);
export const cellIdentity = ({ rowKey, columnKey, measureId }: CellKey) => JSON.stringify([rowKey, columnKey, measureId]);

function axisSlots(entries: readonly VisiblePath[], measures: PivotGrid["measures"], splitMeasures: boolean) {
  const slots: GridSlot[] = [];
  const indices = new Map<string, number>();
  const starts = new Map<string, number>();
  for (const entry of entries) {
    const groupStart = slots.length;
    const groupSize = splitMeasures && entry.kind !== "group" ? measures.length : 1;
    starts.set(entry.path.key, groupStart);
    for (let index = 0; index < groupSize; index += 1) {
      const measure = splitMeasures && entry.kind !== "group" ? index : undefined;
      const key = slotKey(entry.path.key, measure === undefined ? undefined : measures[measure].id);
      indices.set(key, slots.length);
      slots.push({ key, entry, measure, groupStart, groupSize });
    }
  }
  return { slots, indices, starts };
}

export function buildPivotMatrix(
  grid: PivotGrid, rows: readonly VisiblePath[], columns: readonly VisiblePath[], layout: GridLayout, measuresOnRows: boolean,
) {
  const rowAxis = axisSlots(rows, grid.measures, measuresOnRows);
  const columnAxis = axisSlots(columns, grid.measures, !measuresOnRows);
  const measureIndices = new Map(grid.measures.map(({ id }, index) => [id, index]));

  function cellAt({ row, column }: Position) {
    const rowSlot = rowAxis.slots[row];
    const columnSlot = columnAxis.slots[column];
    if (!rowSlot || !columnSlot || rowSlot.entry.kind === "group") return undefined;
    const measure = (measuresOnRows ? rowSlot.measure : columnSlot.measure)!;
    return { rowKey: rowSlot.entry.path.key, columnKey: columnSlot.entry.path.key, measureId: grid.measures[measure].id, measure };
  }

  function resolve({ rowKey, columnKey, measureId }: CellKey): Position | undefined {
    if (!measureIndices.has(measureId)) return undefined;
    const find = (axis: typeof rowAxis, path: string, parents: ReadonlyMap<string, string>, measure?: string) => {
      for (let key: string | undefined = path; key !== undefined; key = parents.get(key)) {
        const index = axis.indices.get(slotKey(key, measure));
        if (index !== undefined && axis.slots[index].entry.kind !== "group") return index;
      }
    };
    const row = find(rowAxis, rowKey, grid.rows.parents, measuresOnRows ? measureId : undefined);
    const column = find(columnAxis, columnKey, grid.columns.parents, measuresOnRows ? undefined : measureId);
    if (row !== undefined && column !== undefined) return { row, column };
  }

  function valueAt(position: Position) {
    const cell = cellAt(position);
    if (!cell) return { kind: "hidden" } as const;
    const row = rowAxis.slots[position.row].entry;
    const column = columnAxis.slots[position.column].entry;
    if (!visibleIntersection(grid, layout, row, column)) return { kind: "hidden" } as const;
    const group = grid.values(cell.rowKey, cell.columnKey);
    if (!group) return { kind: "missing" } as const;
    if (!grid.supports(cell.measure, row.path.level, column.path.level)) return { kind: "unsupported" } as const;
    const value = group[cell.measure];
    return value ? { kind: "number", exact: value.value } as const : { kind: "null" } as const;
  }

  const firstRow = rowAxis.slots.findIndex(({ entry }) => entry.kind !== "group");
  return {
    rows: rowAxis.slots, columns: columnAxis.slots, rowStarts: rowAxis.starts,
    first: firstRow < 0 || !columnAxis.slots.length ? undefined : { row: firstRow, column: 0 },
    cellAt, resolve, valueAt,
  };
}

export type PivotMatrix = ReturnType<typeof buildPivotMatrix>;

export function cellRange(anchor: Position, focus: Position): CellRange {
  return {
    top: Math.min(anchor.row, focus.row), bottom: Math.max(anchor.row, focus.row),
    left: Math.min(anchor.column, focus.column), right: Math.max(anchor.column, focus.column),
  };
}

export function selectionTSV(matrix: PivotMatrix, range: CellRange) {
  const lines: string[] = [];
  for (let row = range.top; row <= range.bottom; row += 1) {
    if (matrix.rows[row].entry.kind === "group") continue;
    const line: string[] = [];
    for (let column = range.left; column <= range.right; column += 1) {
      const value = matrix.valueAt({ row, column });
      line.push(value.kind === "number" ? value.exact : value.kind === "null" ? "NULL" : value.kind === "unsupported" ? "N/A" : "");
    }
    lines.push(line.join("\t"));
  }
  return lines.join("\n");
}

export function visibleIntersection(grid: PivotGrid, layout: GridLayout, row: VisiblePath, column: VisiblePath) {
  if (row.kind === "group") return false;
  if (row.path.level === 0 && column.path.level === 0) return layout.showGrandTotal || (grid.rows.depth === 0 && grid.columns.depth === 0);
  if (row.kind === "total") return layout.rows.showTotal;
  if (column.kind === "total") return layout.columns.showTotal;
  return true;
}
