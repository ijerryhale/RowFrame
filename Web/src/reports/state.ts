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
  members: readonly { memberId: string | null; label: string }[];
}

type GridValue =
  | { type: "integer" | "decimal"; exact: string; displayText: string }
  | { type: "null" };

interface GridData {
  rows: readonly GridHeader[];
  columns: readonly GridHeader[];
  measures: readonly { id: string; label: string }[];
  cells: ReadonlyMap<string, readonly GridValue[]>;
}

export type PivotGridState =
  | { status: "idle" }
  | { status: "loading"; queryId: string }
  | { status: "ready"; grid: GridData }
  | { status: "error"; message: string };
