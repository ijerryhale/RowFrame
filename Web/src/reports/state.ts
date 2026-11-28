import type { components } from "../api/v1.generated";

type Schemas = components["schemas"];
type PivotResult = Schemas["PivotResult"];

export type DraftValue =
  | { type: "text" | "integer" | "decimal" | "date"; text: string }
  | { type: "boolean"; selected: boolean | null }
  | { type: "member"; memberId: string | null };

export type DraftFilter =
  | { fieldId: string | null; operator: "equals" | "notEquals" | "lessThan" | "lessThanOrEqual" | "greaterThan" | "greaterThanOrEqual"; value: DraftValue | null }
  | { fieldId: string | null; operator: "oneOf"; values: readonly DraftValue[] }
  | { fieldId: string | null; operator: "between"; lower: DraftValue; upper: DraftValue }
  | { fieldId: string | null; operator: "isNull" | "isBlank" };

export type DraftInput = { inputId: string } & (
  | { value: DraftValue }
  | { values: readonly Extract<DraftValue, { type: "member" }>[] }
  | { lower: DraftValue; upper: DraftValue }
);

export interface ReportDraft {
  datasetId: string;
  rows: readonly string[];
  columns: readonly string[];
  measures: readonly string[];
  filters: readonly DraftFilter[];
  inputs: readonly DraftInput[];
  display: {
    memberLabels: "label" | "id" | "both";
    measureAxis: "rows" | "columns";
    excludeZeros: boolean;
  };
}

export function newDraft(datasetId: string): ReportDraft {
  return {
    datasetId,
    rows: [],
    columns: [],
    measures: [],
    filters: [],
    inputs: [],
    display: { memberLabels: "label", measureAxis: "columns", excludeZeros: false },
  };
}

export function restoreValue(value: Schemas["PivotValue"]): DraftValue {
  switch (value.type) {
    case "boolean": return { type: "boolean", selected: value.value };
    case "member": return { type: "member", memberId: value.value };
    default: return { type: value.type, text: value.value };
  }
}

export function restoreDraft({ pivot, display }: Schemas["ReportDefinition"]): ReportDraft {
  return {
    datasetId: pivot.datasetId,
    rows: pivot.rows,
    columns: pivot.columns,
    measures: pivot.measures,
    filters: pivot.filters.map((filter) => {
      if ("value" in filter) return { ...filter, value: restoreValue(filter.value) };
      if ("values" in filter) return { ...filter, values: filter.values.map(restoreValue) };
      if ("lower" in filter) return { ...filter, lower: restoreValue(filter.lower), upper: restoreValue(filter.upper) };
      return filter;
    }),
    inputs: pivot.inputs.map((input) => {
      if ("value" in input) return { ...input, value: restoreValue(input.value) };
      if ("values" in input) return { ...input, values: input.values.map(({ value }) => ({ type: "member", memberId: value })) };
      return { ...input, lower: restoreValue(input.lower), upper: restoreValue(input.upper) };
    }),
    display,
  };
}

export function pivotValue(value: DraftValue | null): Schemas["PivotValue"] {
  if (value) {
    switch (value.type) {
      case "boolean":
        if (value.selected !== null) return { type: "boolean", value: value.selected };
        break;
      case "member":
        if (value.memberId !== null) return { type: "member", value: value.memberId };
        break;
      default:
        return { type: value.type, value: value.text };
    }
  }
  throw new Error("Complete the filter and input values.");
}

export function pivotInputs(inputs: ReportDraft["inputs"]): Schemas["PivotInput"][] {
  return inputs.map((input) => {
    const { inputId } = input;
    if ("value" in input) return { inputId, value: pivotValue(input.value) };
    if ("values" in input) return { inputId, values: input.values.map(({ memberId }) => {
      if (memberId === null) throw new Error("Choose a member for each input value.");
      return { type: "member", value: memberId };
    }) };
    return { inputId, lower: orderedValue(input.lower), upper: orderedValue(input.upper) };
  });
}

function orderedValue(value: DraftValue | null): Schemas["OrderedPivotValue"] {
  const operand = pivotValue(value);
  if (operand.type === "integer" || operand.type === "decimal" || operand.type === "date") return operand;
  throw new Error("Use a date or number for ordered values.");
}

export function valueLabel(value: DraftValue | null): string {
  if (!value) return "";
  switch (value.type) {
    case "boolean": return String(value.selected ?? "");
    case "member": return value.memberId ?? "";
    default: return value.text;
  }
}

export function pivotDefinition(draft: ReportDraft): Schemas["PivotDefinition"] {
  if (draft.measures.length === 0) throw new Error("Add at least one measure to Values.");
  return {
    datasetId: draft.datasetId,
    rows: [...draft.rows],
    columns: [...draft.columns],
    measures: [...draft.measures],
    filters: draft.filters.map((filter) => {
      if (!filter.fieldId) throw new Error("Choose a field for each filter.");
      const { fieldId, operator } = filter;
      switch (operator) {
        case "equals": case "notEquals": return { fieldId, operator, value: pivotValue(filter.value) };
        case "oneOf": return { fieldId, operator, values: filter.values.map(pivotValue) };
        case "between": return { fieldId, operator, lower: orderedValue(filter.lower), upper: orderedValue(filter.upper) };
        case "isNull": case "isBlank": return { fieldId, operator };
        default: return { fieldId, operator, value: orderedValue(filter.value) };
      }
    }),
    inputs: pivotInputs(draft.inputs),
  };
}

interface GridHeader {
  key: string;
  members: readonly { fieldId: string; label: string; qualifier?: string }[];
}

type GridValue =
  | { type: "integer" | "decimal"; exact: string }
  | { type: "null" };

export interface GridCell {
  column: number;
  values: readonly GridValue[];
}

interface GridData {
  rows: readonly GridHeader[];
  columns: readonly GridHeader[];
  measures: PivotResult["measures"];
  cells: readonly (readonly GridCell[])[];
}

export type PivotGridState =
  | { status: "idle" }
  | { status: "loading" }
  | { status: "cancelled" }
  | { status: "ready"; result: PivotResult }
  | { status: "error"; message: string; details?: Schemas["ApiError"]["details"] };

function gridHeaders(tuples: readonly Schemas["AxisTuple"][], memberLabels: ReportDraft["display"]["memberLabels"]): GridHeader[] {
  const idsByLabel = new Map<string, Set<string | null>>();
  for (const { members } of tuples) {
    for (const { fieldId, label, memberId } of members) {
      const key = JSON.stringify([fieldId, label]);
      const ids = idsByLabel.get(key) ?? new Set<string | null>();
      ids.add(memberId);
      idsByLabel.set(key, ids);
    }
  }

  return tuples.map(({ members }) => ({
    key: JSON.stringify(members.map(({ fieldId, memberId }) => [fieldId, memberId])),
    members: members.map(({ fieldId, label, memberId }) => {
      const ids = idsByLabel.get(JSON.stringify([fieldId, label]));
      return {
        fieldId,
        label: memberLabels === "id" ? memberId ?? "NULL" : label,
        qualifier: memberLabels === "both" || (memberLabels === "label" && ids && ids.size > 1)
          ? memberId ?? "NULL" : undefined,
      };
    }),
  }));
}

export function toGrid(result: PivotResult, memberLabels: ReportDraft["display"]["memberLabels"] = "label"): GridData {
  const cells = result.rows.map((): GridCell[] => []);
  for (const { row, column, values } of result.cells) {
    cells[row].push({
      column,
      values: values.map((value) => value === null
        ? { type: "null" }
        : { type: value.type, exact: value.value }),
    });
  }
  for (const row of cells) row.sort((left, right) => left.column - right.column);

  return {
    rows: gridHeaders(result.rows, memberLabels),
    columns: gridHeaders(result.columns, memberLabels),
    measures: result.measures,
    cells,
  };
}
