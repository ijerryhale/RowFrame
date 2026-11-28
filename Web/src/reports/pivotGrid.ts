import type { components } from "../api/v1.generated";
import type { ReportDraft } from "./state";

type Schemas = components["schemas"];
export type PivotResult = Schemas["PivotResult"];
export type Rollups = readonly Schemas["MeasureRollups"][number][];
type AxisMember = Schemas["AxisMember"];
type Values = Schemas["PivotValues"];
export type Axis = "rows" | "columns";

export interface AxisPath {
  key: string;
  level: number;
  members: readonly AxisMember[];
  children: AxisPath[];
}

interface AxisTree {
  root: AxisPath;
  depth: number;
  detail: readonly AxisPath[];
  ambiguousLabels: ReadonlySet<string>;
}

export interface LevelLayout {
  measureId?: string;
  direction: "asc" | "desc";
  subtotal: boolean;
}

export interface AxisLayout {
  levels: ReadonlyMap<string, LevelLayout>;
  collapsed: ReadonlySet<string>;
  showTotal: boolean;
}

export interface GridLayout {
  rows: AxisLayout;
  columns: AxisLayout;
  showGrandTotal: boolean;
}

export const defaultLevel: LevelLayout = { direction: "asc", subtotal: true };

export function newGridLayout(): GridLayout {
  const axis = () => ({ levels: new Map(), collapsed: new Set<string>(), showTotal: true });
  return { rows: axis(), columns: axis(), showGrandTotal: true };
}

export interface VisiblePath {
  path: AxisPath;
  ancestors: readonly AxisPath[];
  kind: "detail" | "subtotal" | "group" | "collapsed" | "total";
  expandable?: boolean;
}

const zero = /^-?0+(?:\.0+)?$/;
const identity = (members: readonly AxisMember[]) =>
  JSON.stringify(members.map(({ fieldId, memberId }) => [fieldId, memberId]));
const labelKey = ({ fieldId, label }: AxisMember) => JSON.stringify([fieldId, label]);

function buildAxis(
  tuples: PivotResult["rows"],
  paths: readonly Schemas["PivotAxisPath"][] | undefined,
  depth: number,
): AxisTree {
  const keys = new Map(paths?.map(({ members, key }) => [identity(members), key]));
  const root: AxisPath = { key: keys.get("[]") ?? "[]", level: 0, members: [], children: [] };
  const prefixes = new Map([["[]", root]]);
  const firstLabelIDs = new Map<string, string | null>();
  const ambiguousLabels = new Set<string>();

  const detail = tuples.map(({ members }) => {
    let parent = root;
    for (const [index, member] of members.entries()) {
      const prefix = members.slice(0, index + 1);
      const id = identity(prefix);
      let path = prefixes.get(id);
      if (!path) {
        path = { key: keys.get(id) ?? id, level: index + 1, members: prefix, children: [] };
        prefixes.set(id, path);
        parent.children.push(path);
        const label = labelKey(member);
        if (!firstLabelIDs.has(label)) firstLabelIDs.set(label, member.memberId);
        else if (firstLabelIDs.get(label) !== member.memberId) ambiguousLabels.add(label);
      }
      parent = path;
    }
    return parent;
  });
  return { root, depth, detail, ambiguousLabels };
}

export function buildPivotGrid(
  result: PivotResult,
  rowDepth: number,
  columnDepth: number,
  declaredRollups: ReadonlyMap<string, Rollups> = new Map(),
) {
  const rows = buildAxis(result.rows, result.hierarchy?.rowPaths, rowDepth);
  const columns = buildAxis(result.columns, result.hierarchy?.columnPaths, columnDepth);
  const rollups = result.hierarchy?.measureRollups ?? result.measures.map(({ id }) => declaredRollups.get(id));
  const cells = new Map<string, Map<string, Values>>();
  const rowDetails = new Map<string, boolean>();
  const columnDetails = new Map<string, boolean>();

  function store(rowKey: string, columnKey: string, values: Values) {
    let row = cells.get(rowKey);
    if (!row) {
      row = new Map();
      cells.set(rowKey, row);
    }
    row.set(columnKey, values);
  }

  for (const { row, column, values } of result.cells) {
    const rowKey = rows.detail[row].key;
    const columnKey = columns.detail[column].key;
    store(rowKey, columnKey, values);
    const keep = values.some((value) => value === null || !zero.test(value.value));
    rowDetails.set(rowKey, rowDetails.get(rowKey) === true || keep);
    columnDetails.set(columnKey, columnDetails.get(columnKey) === true || keep);
  }

  for (const { row, column, values } of result.totals ?? []) {
    store(row === undefined ? rows.root.key : rows.detail[row].key,
      column === undefined ? columns.root.key : columns.detail[column].key, values);
  }
  for (const { rowKey, columnKey, values } of result.hierarchy?.subtotals ?? []) store(rowKey, columnKey, values);

  return {
    rows,
    columns,
    measures: result.measures,
    hasDetail: rows.detail.length > 0 && columns.detail.length > 0,
    values: (rowKey: string, columnKey: string) => cells.get(rowKey)?.get(columnKey),
    excludesDetail: (axis: Axis, key: string) => (axis === "rows" ? rowDetails : columnDetails).get(key) === false,
    supports: (measure: number, rowLevel: number, columnLevel: number) => {
      const valid = rollups[measure];
      if (!valid || (rowLevel === rowDepth && columnLevel === columnDepth)) return true;
      if (rowLevel === 0 && columnLevel === 0) return valid.includes("grandTotal");
      return (rowLevel === rowDepth || valid.includes("columnTotal")) &&
        (columnLevel === columnDepth || valid.includes("rowTotal"));
    },
  };
}

export type PivotGrid = ReturnType<typeof buildPivotGrid>;

export function memberDisplay(tree: AxisTree, member: AxisMember, mode: ReportDraft["display"]["memberLabels"]) {
  const id = member.memberId ?? "NULL";
  return {
    label: mode === "id" ? id : member.label || "(blank)",
    qualifier: mode === "both" || (mode === "label" && tree.ambiguousLabels.has(labelKey(member))) ? id : undefined,
  };
}

function compareIDs(left: string | null, right: string | null) {
  if (left === right) return 0;
  if (left === null || (right !== null && left < right)) return -1;
  return 1;
}

function compareExact(left: string, right: string) {
  const [leftWhole, leftFraction = ""] = left.split(".");
  const [rightWhole, rightFraction = ""] = right.split(".");
  const scale = Math.max(leftFraction.length, rightFraction.length);
  const a = BigInt(leftWhole + leftFraction.padEnd(scale, "0"));
  const b = BigInt(rightWhole + rightFraction.padEnd(scale, "0"));
  return a === b ? 0 : a < b ? -1 : 1;
}

export function sortableMeasures(grid: PivotGrid, axis: Axis, level: number) {
  return grid.measures.filter((_, index) => grid.supports(index, axis === "rows" ? level : 0, axis === "columns" ? level : 0));
}

const collator = new Intl.Collator();

export function visibleAxis(grid: PivotGrid, axis: Axis, layout: GridLayout, excludeZeros: boolean): VisiblePath[] {
  const other = axis === "rows" ? "columns" : "rows";
  const { root, depth } = grid[axis];
  const { levels, collapsed, showTotal } = layout[axis];
  const oppositeRoot = grid[other].root.key;

  function sorted(children: readonly AxisPath[]) {
    if (children.length < 2) return children;
    const first = children[0];
    const { measureId, direction } = levels.get(first.members[first.level - 1].fieldId) ?? defaultLevel;
    const measure = grid.measures.findIndex(({ id }, index) => id === measureId &&
      grid.supports(index, axis === "rows" ? first.level : 0, axis === "columns" ? first.level : 0));
    const score = (key: string) => (axis === "rows" ? grid.values(key, oppositeRoot) : grid.values(oppositeRoot, key))?.[measure];
    return [...children].sort((left, right) => {
      const a = left.members[left.level - 1];
      const b = right.members[right.level - 1];
      let order: number;
      if (measure === -1) {
        order = collator.compare(a.label, b.label);
      } else {
        const leftScore = score(left.key);
        const rightScore = score(right.key);
        if (leftScore == null && rightScore != null) return 1;
        if (rightScore == null && leftScore != null) return -1;
        order = leftScore && rightScore ? compareExact(leftScore.value, rightScore.value) : 0;
      }
      return (direction === "asc" ? order : -order) || compareIDs(a.memberId, b.memberId);
    });
  }

  function visit(path: AxisPath, ancestors: readonly AxisPath[]): VisiblePath[] {
    if (path.level === depth) {
      return excludeZeros && grid.excludesDetail(axis, path.key) ? [] : [{ path, ancestors, kind: "detail" }];
    }
    const field = path.members[path.level - 1].fieldId;
    const subtotal = levels.get(field)?.subtotal ?? defaultLevel.subtotal;
    const children = sorted(path.children).flatMap((child) => visit(child, [...ancestors, path]));
    if (children.length === 0) return subtotal ? [{ path, ancestors, kind: "subtotal" }] : [];
    if (collapsed.has(path.key)) return [{ path, ancestors, kind: "collapsed", expandable: true }];
    const branch: VisiblePath = { path, ancestors, kind: subtotal ? "subtotal" : "group", expandable: true };
    if (axis === "rows") return [branch, ...children];
    return subtotal ? [...children, branch] : children;
  }

  if (depth === 0) return [{ path: root, ancestors: [], kind: "detail" }];
  const paths = sorted(root.children).flatMap((path) => visit(path, []));
  if ((showTotal && grid[other].depth > 0) || layout.showGrandTotal) {
    paths.push({ path: root, ancestors: [], kind: "total" });
  }
  return paths;
}

export function visibleIntersection(grid: PivotGrid, layout: GridLayout, row: VisiblePath, column: VisiblePath) {
  if (row.kind === "group") return false;
  if (row.path.level === 0 && column.path.level === 0) return layout.showGrandTotal || (grid.rows.depth === 0 && grid.columns.depth === 0);
  if (row.kind === "total") return layout.rows.showTotal;
  if (column.kind === "total") return layout.columns.showTotal;
  return true;
}
