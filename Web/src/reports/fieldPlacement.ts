//
//  fieldPlacement.ts
//  RowFrame
//
//  Copyright (c) 2026 Jerry Hale.
//
//  This file is part of RowFrame and is licensed under the GNU Affero
//  General Public License, version 3 only. See LICENSE for the full text.
//
//  SPDX-License-Identifier: AGPL-3.0-only
//

import type { DraftFilter, DraftValue, ReportDraft } from "./state";
import type { Dataset } from "../api/client";

export type Axis = "rows" | "columns";
export type Zone = Axis | "measures" | "filters";
export type Item = { placement: Axis | "measures" | "field" | "measure"; id: string } |
  { placement: "filters"; index: number };
export type Position = { zone: Zone; index: number };
export type PlacementCommand =
  | { type: "place"; item: Item; to: Zone; at?: number }
  | { type: "remove"; position: Position }
  | { type: "replace-axis-field"; axis: Axis; from: string; id: string }
  | { type: "swap" };

export type PlacementOption = { id: string; label: string; suggested?: boolean };
export type Dimension = PlacementOption & { allowedPlacements: readonly (Axis | "filters")[] };
export type Measure = PlacementOption & { blocked: boolean };
type Catalog = { fields: ReadonlyMap<string, Dimension>; measures: ReadonlyMap<string, Measure> };
type ArrangementResult =
  | { status: "changed"; draft: ReportDraft; focus?: Position }
  | { status: "filter"; id: string; index: number; existing: boolean }
  | { status: "invalid"; message: string }
  | { status: "unchanged" };

export const zoneLabels: Record<Zone, string> = { rows: "Rows", columns: "Columns", measures: "Values", filters: "Filters" };

const periodMonths = { month: 1, quarter: 3, year: 12, fiscalMonth: 1, fiscalQuarter: 3, fiscalYear: 12 };

export function coarserDateBucket(fields: Dataset["fields"], sourceId: string, axis: Axis, used: ReadonlySet<string>) {
  const source = fields.find(({ id }) => id === sourceId)?.dateBucket;
  const size = source ? periodMonths[source.period] : 0;
  return fields.filter(({ id, allowedPlacements, dateBucket: bucket }) => {
    if (!bucket || used.has(id) || !allowedPlacements.includes(axis) || periodMonths[bucket.period] <= size) return false;
    return source ? bucket.sourceColumn === source.sourceColumn && bucket.sourceType === source.sourceType &&
      bucket.timeZone === source.timeZone && bucket.fiscalYearStartMonth === source.fiscalYearStartMonth
      : bucket.sourceFieldId === sourceId && bucket.fiscalYearStartMonth === undefined;
  }).sort((left, right) => periodMonths[left.dateBucket!.period] - periodMonths[right.dateBucket!.period])[0];
}

export function filterValues(filter: DraftFilter): readonly DraftValue[] {
  if ("values" in filter) return filter.values;
  if ("lower" in filter) return [filter.lower, filter.upper];
  return "value" in filter && filter.value ? [filter.value] : [];
}

export function remainingFilterValues(filters: readonly DraftFilter[], editingIndex?: number): number {
  return 128 - filters.reduce((total, filter, index) => total + (index === editingIndex ? 0 : filterValues(filter).length), 0);
}

function invalidPlacement(label: string, zone: Zone): ArrangementResult {
  return { status: "invalid", message: `${label} can’t be placed in ${zoneLabels[zone]}.` };
}

function insert<T>(items: readonly T[], value: T, from: number, at: number = items.length) {
  // The drop slot refers to the list before the source item is removed.
  const next = items.filter((_, index) => index !== from);
  const index = Math.max(0, Math.min(at - (from >= 0 && from < at ? 1 : 0), next.length));
  next.splice(index, 0, value);
  return { next, index };
}

export function arrangeFields(draft: ReportDraft, catalog: Catalog, command: PlacementCommand): ArrangementResult {
  if (command.type === "swap") {
    for (const axis of ["rows", "columns"] as const) {
      const from = axis === "rows" ? "columns" : "rows";
      for (const id of draft[from]) {
        const field = catalog.fields.get(id);
        if (!field?.allowedPlacements.includes(axis)) return invalidPlacement(field?.label ?? id, axis);
      }
    }
    if (!draft.rows.length && !draft.columns.length) return { status: "unchanged" };
    return { status: "changed", draft: { ...draft, rows: draft.columns, columns: draft.rows } };
  }

  if (command.type === "remove") {
    const { zone, index } = command.position;
    if (index < 0 || index >= draft[zone].length) return { status: "unchanged" };
    const next = draft[zone].filter((_, position) => position !== index);
    return { status: "changed", draft: { ...draft, [zone]: next }, focus: { zone, index: Math.min(index, next.length - 1) } };
  }

  if (command.type === "replace-axis-field") {
    const { axis, from, id } = command;
    const index = draft[axis].indexOf(from);
    if (index < 0 || [...draft.rows, ...draft.columns].includes(id)) return { status: "unchanged" };
    const field = catalog.fields.get(id);
    if (!field?.allowedPlacements.includes(axis)) return invalidPlacement(field?.label ?? id, axis);
    return { status: "changed", draft: { ...draft, [axis]: draft[axis].map((value) => value === from ? id : value) },
      focus: { zone: axis, index } };
  }

  const { item, to, at } = command;
  if (item.placement === "measure" || item.placement === "measures") {
    const measure = catalog.measures.get(item.id);
    if (to !== "measures" || !measure) return invalidPlacement(measure?.label ?? item.id, to);
    if (measure.blocked) return { status: "invalid", message: `${measure.label} requires a currency policy before it can be used in Values.` };
    const from = draft.measures.indexOf(item.id);
    const { next, index } = insert(draft.measures, item.id, from, at);
    return index === from ? { status: "unchanged" } :
      { status: "changed", draft: { ...draft, measures: next }, focus: { zone: to, index } };
  }

  const filter = item.placement === "filters" ? draft.filters[item.index] : undefined;
  const id = item.placement === "filters" ? filter?.fieldId : item.id;
  const field = id ? catalog.fields.get(id) : undefined;
  if (to === "measures" || !field?.allowedPlacements.includes(to)) return invalidPlacement(field?.label ?? id ?? "This filter", to);

  if (to === "filters") {
    if (item.placement === "filters" && filter) {
      const { next, index } = insert(draft.filters, filter, item.index, at);
      return index === item.index ? { status: "unchanged" } :
        { status: "changed", draft: { ...draft, filters: next }, focus: { zone: to, index } };
    }
    const existing = draft.filters.findIndex(({ fieldId }) => fieldId === field.id);
    if (existing >= 0) return { status: "filter", id: field.id, index: existing, existing: true };
    if (draft.filters.length >= 16) {
      return { status: "invalid", message: `Remove a filter before adding ${field.label} to Filters.` };
    }
    const index = Math.max(0, Math.min(at ?? draft.filters.length, draft.filters.length));
    return { status: "filter", id: field.id, index, existing: false };
  }

  const from = draft[to].indexOf(field.id);
  const other = to === "rows" ? "columns" : "rows";
  const { next, index } = insert(draft[to], field.id, from, at);
  if (index === from) return { status: "unchanged" };
  return { status: "changed", draft: { ...draft, [to]: next, [other]: draft[other].filter((id) => id !== field.id) },
    focus: { zone: to, index } };
}
