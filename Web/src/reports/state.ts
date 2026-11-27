import type { components } from "../api/v1.generated";

type Schemas = components["schemas"];
type PivotResult = Schemas["PivotResult"];

export type DraftValue =
  | { type: "text" | "integer" | "decimal" | "date"; text: string }
  | { type: "boolean"; selected: boolean | null }
  | { type: "member"; memberId: string | null };

type DraftFilter =
  | { fieldId: string | null; operator: "equals"; value: DraftValue | null }
  | { fieldId: string | null; operator: "oneOf"; values: readonly DraftValue[] };

export interface ReportDraft {
  datasetId: string | null;
  rows: readonly string[];
  columns: readonly string[];
  measures: readonly string[];
  filters: readonly DraftFilter[];
  inputs: Readonly<Record<string, DraftValue | undefined>>;
  display: {
    memberLabels: "label" | "id" | "both";
    measureAxis: "rows" | "columns";
    excludeZeros: boolean;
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

function gridHeaders(tuples: readonly Schemas["AxisTuple"][]): GridHeader[] {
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
        label,
        qualifier: ids && ids.size > 1 ? memberId ?? "NULL" : undefined,
      };
    }),
  }));
}

export function toGrid(result: PivotResult): GridData {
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
    rows: gridHeaders(result.rows),
    columns: gridHeaders(result.columns),
    measures: result.measures,
    cells,
  };
}
