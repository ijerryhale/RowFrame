//
//  selections.ts
//  RowFrame
//
//  Copyright (c) 2026 Jerry Hale.
//
//  This file is part of RowFrame and is licensed under the GNU Affero
//  General Public License, version 3 only. See LICENSE for the full text.
//
//  SPDX-License-Identifier: AGPL-3.0-only
//

import type { Dataset } from "../api/client";
import type { DraftInput, DraftValue, ReportDraft } from "./state";

export type ValueType = Dataset["fields"][number]["valueType"];
export type ScalarType = Exclude<ValueType, "member">;
type OrderedType = "integer" | "decimal" | "date";

export function isOrderedType(type?: ValueType): type is OrderedType {
  return type === "integer" || type === "decimal" || type === "date";
}

export function scalarValue(type: ScalarType, value: string): DraftValue | string {
  switch (type) {
    case "text": return { type, text: value };
    case "boolean":
      return value === "true" || value === "false" ? { type, selected: value === "true" } : "Choose True or False.";
    case "integer":
      return /^-?[0-9]+$/.test(value) ? { type, text: value } : "Enter a whole number.";
    case "decimal":
      return /^-?[0-9]+(?:\.[0-9]+)?$/.test(value) ? { type, text: value } : "Enter a number using a decimal point.";
    case "date": {
      if (/^[0-9]{4}-[0-9]{2}-[0-9]{2}$/.test(value) && !value.startsWith("0000")) {
        const date = new Date(`${value}T00:00:00Z`);
        if (!Number.isNaN(date.getTime()) && date.toISOString().slice(0, 10) === value) return { type, text: value };
      }
      return "Enter a valid date.";
    }
  }
}

export function reversedRange(type: OrderedType, lower: string, upper: string): boolean {
  if (type === "date") return lower > upper;
  const scale = Math.max(lower.split(".")[1]?.length ?? 0, upper.split(".")[1]?.length ?? 0);
  function scaled(value: string) {
    const [whole, fraction = ""] = value.split(".");
    return BigInt(whole + fraction.padEnd(scale, "0"));
  }
  return scaled(lower) > scaled(upper);
}

export function inputOperandCount(input: DraftInput) {
  return "values" in input ? input.values.length : "lower" in input ? 2 : 1;
}

export function inputControlId(inputId: string) { return `report-input-${inputId}`; }
export function filterControlId(index: number) { return `report-filter-${index}`; }

export function selectionControlId(path: string, draft: ReportDraft): string | undefined {
  if (path === "/inputs" || path === "/filters") return `report-${path.slice(1)}`;
  const match = /^\/(inputs|filters)\/(\d+)(?:\/|$)/.exec(path);
  if (!match) return;
  const index = Number(match[2]);
  if (match[1] === "filters") return draft.filters[index] && filterControlId(index);
  const input = draft.inputs[index];
  return input && inputControlId(input.inputId);
}
