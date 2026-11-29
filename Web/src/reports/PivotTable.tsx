//
//  PivotTable.tsx
//  RowFrame
//
//  Copyright (c) 2026 Jerry Hale.
//
//  This file is part of RowFrame and is licensed under the GNU Affero
//  General Public License, version 3 only. See LICENSE for the full text.
//
//  SPDX-License-Identifier: AGPL-3.0-only
//

import { Fragment, useId, useLayoutEffect, useMemo, useRef, type CSSProperties, type ReactNode } from "react";
import { formatMeasureValue } from "./measureDisplay";
import {
  buildPivotGrid, defaultLevel, memberDisplay, sortableMeasures, visibleAxis,
  type Axis, type AxisPath, type GridLayout, type LevelLayout, type PivotGrid, type PivotResult, type Rollups,
  type VisiblePath,
} from "./pivotGrid";
import type { ReportDraft } from "./state";
import { buildPivotMatrix } from "./pivotMatrix";
import { frozenHeadOverhang, usePivotNavigation } from "./usePivotNavigation";
import { VirtualPivotGrid } from "./VirtualPivotGrid";

const semanticCellLimit = 1400;


interface ResultField {
  id: string;
  label: string;
}

interface Props {
  result: PivotResult;
  rowFields: readonly ResultField[];
  columnFields: readonly ResultField[];
  display: ReportDraft["display"];
  measureLabels: ReadonlyMap<string, { label: string }>;
  measureRollups: ReadonlyMap<string, Rollups>;
  layout: GridLayout;
  layoutDisabled: boolean;
  onLayoutChange: (layout: GridLayout) => void;
}

function ResultLayout({ grid, layout, rowFields, columnFields, measureLabels, disabled, onChange }: {
  grid: PivotGrid;
  layout: GridLayout;
  rowFields: Props["rowFields"];
  columnFields: Props["columnFields"];
  measureLabels: Props["measureLabels"];
  disabled: boolean;
  onChange: Props["onLayoutChange"];
}) {
  function setLevel(axis: Axis, id: string, level: LevelLayout) {
    const levels = new Map(layout[axis].levels).set(id, level);
    onChange({ ...layout, [axis]: { ...layout[axis], levels } });
  }

  const axes = [
    { axis: "rows", label: "Rows", fields: rowFields },
    { axis: "columns", label: "Columns", fields: columnFields },
  ] as const;

  return (
    <details className="report-display result-layout">
      <summary>Sort and totals</summary>
      {axes.filter(({ fields }) => fields.length > 0).map(({ axis, fields, label }) => (
        <fieldset key={axis} disabled={disabled}>
          <legend>{label}</legend>
          {fields.map(({ id, label }, index) => {
            const level = layout[axis].levels.get(id) ?? defaultLevel;
            const measures = sortableMeasures(grid, axis, index + 1);
            const measure = measures.some(({ id }) => id === level.measureId) ? level.measureId : undefined;
            return (
              <div className="result-level" key={id}>
                <label>
                  Sort {label}
                  <select value={`${level.direction}:${measure ?? ""}`} onChange={(event) => {
                    const value = event.target.value;
                    setLevel(axis, id, { ...level, direction: value.startsWith("asc:") ? "asc" : "desc",
                      measureId: value.slice(value.indexOf(":") + 1) || undefined });
                  }}>
                    <option value="asc:">Label (A to Z)</option>
                    <option value="desc:">Label (Z to A)</option>
                    {measures.length > 0 && (
                      <optgroup label="Measure totals">
                        {measures.map(({ id, label }) => {
                          const name = measureLabels.get(id)?.label ?? label;
                          return (
                            <Fragment key={id}>
                              <option value={`desc:${id}`}>{name} (highest to lowest)</option>
                              <option value={`asc:${id}`}>{name} (lowest to highest)</option>
                            </Fragment>
                          );
                        })}
                      </optgroup>
                    )}
                  </select>
                </label>
                {index < fields.length - 1 && (
                  <label className="checkbox-label">
                    <input type="checkbox" checked={level.subtotal} onChange={(event) => {
                      setLevel(axis, id, { ...level, subtotal: event.target.checked });
                    }} />
                    {label} subtotals
                  </label>
                )}
              </div>
            );
          })}
        </fieldset>
      ))}
      <fieldset disabled={disabled}>
        <legend>Totals</legend>
        {grid.rows.depth > 0 && grid.columns.depth > 0 && (
          <>
            <label className="checkbox-label">
              <input type="checkbox" checked={layout.columns.showTotal} onChange={(event) => {
                onChange({ ...layout, columns: { ...layout.columns, showTotal: event.target.checked } });
              }} />
              Row totals
            </label>
            <label className="checkbox-label">
              <input type="checkbox" checked={layout.rows.showTotal} onChange={(event) => {
                onChange({ ...layout, rows: { ...layout.rows, showTotal: event.target.checked } });
              }} />
              Column totals
            </label>
          </>
        )}
        <label className="checkbox-label">
          <input type="checkbox" checked={layout.showGrandTotal} onChange={(event) => {
            onChange({ ...layout, showGrandTotal: event.target.checked });
          }} />
          Grand total
        </label>
      </fieldset>
    </details>
  );
}

export interface ColumnHeader {
  path: AxisPath;
  slot: "branch" | "value";
  expandable?: boolean;
  start: number;
  span: number;
  rowSpan: number;
  total?: "subtotal" | "total";
  collapsed?: boolean;
}

function columnHeaders(columns: readonly VisiblePath[], depth: number, valueSpan: number) {
  const headers = Array.from({ length: depth }, (): ColumnHeader[] => []);
  const ids = new Map<string, ColumnHeader[]>();
  const expanded = new Set(columns.flatMap(({ ancestors }) => ancestors.map(({ key }) => key)));
  for (const [index, { path, ancestors, kind, expandable }] of columns.entries()) {
    const start = index * valueSpan;
    const lineage: ColumnHeader[] = ancestors.map((path) =>
      ({ path, slot: "branch", expandable: true, start, span: valueSpan, rowSpan: 1 }));
    if (kind === "subtotal") lineage.push({ path, slot: "branch", expandable: expanded.has(path.key), start, span: valueSpan, rowSpan: 1 });
    lineage.push({
      path,
      slot: kind === "collapsed" ? "branch" : "value",
      start,
      span: valueSpan,
      rowSpan: depth - lineage.length,
      expandable,
      total: kind === "total" || kind === "subtotal" ? kind : undefined,
      collapsed: kind === "collapsed",
    });
    ids.set(path.key, lineage);
    for (const [level, header] of lineage.entries()) {
      const row = headers[level];
      const previous = row.at(-1);
      if (header.slot === "branch" && previous?.slot === "branch" && header.path.key === previous.path.key) {
        previous.span += header.span;
      } else {
        row.push({ ...header });
      }
    }
  }
  return { headers, lineage: ids };
}

export type PivotCellPresentation = ReturnType<ReturnType<typeof usePivotNavigation>["cellProps"]> & {
  className: string;
  title?: string;
  content?: ReactNode;
};

export function PivotTable({
  result, rowFields, columnFields, display, measureLabels, measureRollups, layout, layoutDisabled, onLayoutChange,
}: Props) {
  const grid = useMemo(() => buildPivotGrid(result, rowFields.length, columnFields.length, measureRollups),
    [result, rowFields.length, columnFields.length, measureRollups]);
  const rows = useMemo(() => visibleAxis(grid, "rows", layout, display.excludeZeros), [grid, layout, display.excludeZeros]);
  const columns = useMemo(() => visibleAxis(grid, "columns", layout, display.excludeZeros), [grid, layout, display.excludeZeros]);
  const measuresOnRows = display.measureAxis === "rows";
  const rowHeaderCount = measuresOnRows ? 2 : 1;
  const columnDepth = Math.max(1, grid.columns.depth);
  const headingRows = columnDepth + (measuresOnRows ? 0 : 1);
  const { headers, lineage } = useMemo(() => columnHeaders(columns, columnDepth, measuresOnRows ? 1 : grid.measures.length),
    [columns, columnDepth, measuresOnRows, grid.measures.length]);
  const matrix = useMemo(() => buildPivotMatrix(grid, rows, columns, layout, measuresOnRows),
    [grid, rows, columns, layout, measuresOnRows]);
  const hasTable = grid.hasDetail && !!matrix.first;
  const mode = matrix.rows.length * matrix.columns.length > semanticCellLimit ? "virtual" : "table";
  const baseId = useId();
  const navigation = usePivotNavigation(matrix, baseId, mode);
  const corner = useRef<HTMLTableCellElement>(null);
  const pointerCellFocus = useRef<HTMLButtonElement | null>(null);

  useLayoutEffect(() => {
    const container = navigation.scroll.current;
    const label = corner.current;
    const head = label?.closest("thead");
    if (!container || !label || !head) return;
    const update = () => {
      const overhang = frozenHeadOverhang(container, head);
      container.style.setProperty("--pivot-head-overhang", `${overhang}px`);
      container.style.setProperty("--pivot-frozen-height", `${head.offsetHeight - overhang}px`);
      if (measuresOnRows) container.style.setProperty("--row-header-width", `${label.getBoundingClientRect().width}px`);
    };
    update();
    const observer = new ResizeObserver(update);
    observer.observe(container);
    observer.observe(head);
    if (measuresOnRows) observer.observe(label);
    return () => observer.disconnect();
  }, [hasTable, measuresOnRows, mode, navigation.scroll]);

  const heading = (fields: readonly ResultField[], fallback: string) =>
    fields.map(({ label }) => label).join(" / ") || fallback;
  const rowAxis = heading(rowFields, "All rows");
  const columnAxis = heading(columnFields, "All columns");
  const headerId = (axis: Axis, slot: string, key: string) => `${baseId}-${axis}-${slot}-${encodeURIComponent(key)}`;
  const label = `Pivot results by ${rowAxis} and ${columnAxis}`;
  const rowID = (path: AxisPath) => headerId("rows", "value", path.key);
  const columnID = ({ slot, path }: ColumnHeader) => headerId("columns", slot, path.key);
  const measureName = ({ id, label }: PivotGrid["measures"][number]) => measureLabels.get(id)?.label ?? label;
  const measureHeaderID = (axis: Axis, path: AxisPath, measureId: string) => headerId(axis, `measure-${measureId}`, path.key);

  function toggle(axis: Axis, key: string, button: HTMLButtonElement) {
    navigation.preserveFocus(pointerCellFocus.current === button);
    pointerCellFocus.current = null;
    const collapsed = new Set(layout[axis].collapsed);
    if (collapsed.has(key)) collapsed.delete(key);
    else collapsed.add(key);
    onLayoutChange({ ...layout, [axis]: { ...layout[axis], collapsed } });
  }

  function memberHeader(axis: Axis, path: AxisPath, expandable = false, collapsed = false) {
    const { label, qualifier } = memberDisplay(grid[axis], path.members[path.level - 1], display.memberLabels);
    const member = <><span className="member-label">{label}</span>{qualifier !== undefined && <small className="member-id">{qualifier}</small>}</>;
    if (!expandable) return <span className="tuple-member">{member}</span>;
    return (
      <button type="button" className="pivot-toggle" aria-expanded={!collapsed}
        aria-label={`${collapsed ? "Expand" : "Collapse"} ${label}${qualifier === undefined ? "" : ` (${qualifier})`}`}
        data-axis={axis} data-path-key={path.key}
        onPointerDown={(event) => {
          const focused = document.activeElement;
          const keepCell = event.isPrimary && event.button === 0 && !collapsed &&
            navigation.scroll.current?.contains(focused) && focused?.hasAttribute("data-cell-row");
          pointerCellFocus.current = keepCell ? event.currentTarget : null;
          if (keepCell) event.preventDefault();
        }}
        onPointerCancel={() => { pointerCellFocus.current = null; }}
        onKeyDown={() => { pointerCellFocus.current = null; }}
        onClick={(event) => toggle(axis, path.key, event.currentTarget)}>
        <span aria-hidden="true">{collapsed ? "▸" : "▾"}</span><span className="tuple-member">{member}</span>
      </button>
    );
  }

  function totalLabel(axis: Axis) {
    return grid[axis].depth > 0 && layout.showGrandTotal &&
      (axis === "rows" || !layout[axis].showTotal || grid.rows.depth === 0) ? "Grand total" : "Total";
  }

  function describePath(axis: Axis, entry: VisiblePath) {
    if (!entry.path.level) return totalLabel(axis);
    const fields = axis === "rows" ? rowFields : columnFields;
    const path = entry.path.members.map((member, index) => {
      const { label, qualifier } = memberDisplay(grid[axis], member, display.memberLabels);
      return `${fields[index]?.label ?? member.fieldId} ${label}${qualifier === undefined ? "" : ` (${qualifier})`}`;
    }).join(", ");
    return entry.kind === "subtotal" || entry.kind === "collapsed" ? `${path}, subtotal` : path;
  }

  const rowDescriptions = new Map(rows.map((row) => [row.path.key, describePath("rows", row)]));
  const columnDescriptions = new Map(columns.map((column) => [column.path.key, describePath("columns", column)]));

  function presentCell(row: number, column: number): PivotCellPresentation {
    const position = { row, column };
    const cell = matrix.cellAt(position)!;
    const measure = grid.measures[cell.measure];
    const value = matrix.valueAt(position);
    let content: ReactNode;
    let valueLabel: string;
    let className: string;
    let title: string | undefined;
    switch (value.kind) {
      case "number":
        className = "number-cell";
        title = value.exact;
        valueLabel = formatMeasureValue(value.exact, measure);
        content = valueLabel;
        break;
      case "null":
        className = "number-cell";
        valueLabel = "NULL";
        content = <span className="null-value">NULL</span>;
        break;
      case "missing":
        className = "missing-cell";
        valueLabel = "No data";
        content = <span aria-hidden="true">—</span>;
        break;
      case "unsupported":
        className = "unsupported-cell";
        title = valueLabel = "Rollup unavailable";
        content = <span aria-hidden="true">N/A</span>;
        break;
      case "hidden":
        className = "hidden-pivot-value";
        valueLabel = "Blank";
        break;
    }
    const label = `Row ${row + 1} of ${matrix.rows.length}, ${rowDescriptions.get(cell.rowKey)}. ` +
      `Column ${column + 1} of ${matrix.columns.length}, ${columnDescriptions.get(cell.columnKey)}. ${measureName(measure)}: ${valueLabel}`;
    return { ...navigation.cellProps(row, column, label), className, title, content };
  }

  function columnLabel(header: ColumnHeader) {
    if (header.total === "subtotal") return "Subtotal";
    if (header.path.level === 0) return totalLabel("columns");
    return memberHeader("columns", header.path, header.expandable, header.collapsed);
  }

  function cells(row: number) {
    const rowSlot = matrix.rows[row];
    const rowIDs = [...rowSlot.entry.ancestors, rowSlot.entry.path].map(rowID);
    return matrix.columns.map(({ key, entry }, column) => {
      const { content, ...cell } = presentCell(row, column);
      const measurePath = measuresOnRows ? rowSlot.entry.path : entry.path;
      const headers = [...rowIDs, ...(lineage.get(entry.path.key)?.map(columnID) ?? []),
        measureHeaderID(measuresOnRows ? "rows" : "columns", measurePath, cell["data-measure-id"])].join(" ");
      return <td key={key} {...cell} headers={headers} aria-colindex={column + rowHeaderCount + 1}>{content}</td>;
    });
  }

  function rowLabel(entry: VisiblePath) {
    if (entry.path.level === 0) return totalLabel("rows");
    return (
      <>
        {memberHeader("rows", entry.path, entry.expandable, entry.kind === "collapsed")}
        {entry.kind === "subtotal" && <small className="subtotal-label">Subtotal</small>}
      </>
    );
  }

  function rowHeading(entry: VisiblePath, rowSpan: number) {
    return <th id={rowID(entry.path)} headers={entry.ancestors.map(rowID).join(" ") || undefined}
      className="pivot-row-label" scope={rowSpan > 1 ? "rowgroup" : "row"} rowSpan={rowSpan}
      colSpan={entry.kind === "group" ? rowHeaderCount : 1}
      style={{ "--pivot-indent": Math.max(0, entry.path.level - 1) } as CSSProperties}>{rowLabel(entry)}</th>;
  }

  if (!grid.hasDetail) return <p role="status">No matching data.</p>;

  return (
    <>
      {(grid.rows.depth > 0 || grid.columns.depth > 0) &&
        <ResultLayout grid={grid} layout={layout} rowFields={rowFields} columnFields={columnFields}
          measureLabels={measureLabels} disabled={layoutDisabled} onChange={onLayoutChange} />}
      {hasTable && (
        <div className="pivot-grid-tools">
          <button type="button" onClick={() => void navigation.copySelection()}>Copy selection</button>
          <span className="pivot-keyboard-help">Arrow keys move between cells. Hold Shift to select a range.</span>
          <span role="status">{navigation.copyMessage}</span>
        </div>
      )}
      {hasTable ? mode === "virtual" ? (
        <VirtualPivotGrid matrix={matrix} navigation={navigation} headers={headers} label={label} rowAxis={rowAxis} columnAxis={columnAxis}
          measuresOnRows={measuresOnRows} rowLabel={rowLabel} columnLabel={columnLabel} columnID={columnID}
          measureName={(index) => measureName(grid.measures[index])} presentCell={presentCell} />
      ) : (
        <div className="table-scroll" data-pivot-renderer="table" ref={navigation.scroll} {...navigation.events}>
          <table role="grid" aria-multiselectable="true"
            aria-rowcount={matrix.rows.length + headingRows} aria-colcount={matrix.columns.length + rowHeaderCount}>
            <caption className="visually-hidden">{label}</caption>
            <thead data-frozen-head>
              {headers.map((cells, index) => (
                <tr key={index} aria-rowindex={index + 1}>
                  {index === 0 && (
                    <>
                      <th ref={corner} data-frozen-left className="axis-corner pivot-row-label" rowSpan={columnDepth + (measuresOnRows ? 0 : 1)} scope="col">
                        {rowAxis}<span className="column-axis">{columnAxis} →</span>
                      </th>
                      {measuresOnRows && <th className="measure-heading" data-frozen-left scope="col" rowSpan={columnDepth}>Measure</th>}
                    </>
                  )}
                  {cells.map((header) => (
                    <th key={columnID(header)} id={columnID(header)} data-path-key={header.path.key}
                      data-column-header={header.slot === "value" || header.collapsed ? "value" : "branch"}
                      className={header.total || header.collapsed ? "pivot-total-column" : undefined}
                      colSpan={header.span} rowSpan={header.rowSpan} aria-colindex={header.start + rowHeaderCount + 1}
                      scope={(header.slot === "value" || header.collapsed) && header.span === 1 ? "col" : undefined}>
                      {columnLabel(header)}
                    </th>
                  ))}
                </tr>
              ))}
              {!measuresOnRows && (
                <tr aria-rowindex={headingRows}>
                  {columns.map(({ path, kind }) => (
                    <Fragment key={path.key}>
                      {grid.measures.map((measure) => (
                        <th key={measure.id} id={measureHeaderID("columns", path, measure.id)} scope="col"
                          className={kind !== "detail" ? "pivot-total-column" : undefined}>{measureName(measure)}</th>
                      ))}
                    </Fragment>
                  ))}
                </tr>
              )}
            </thead>
            {rows.map((entry) => {
              const start = matrix.rowStarts.get(entry.path.key)!;
              const groupSize = matrix.rows[start].groupSize;
              return (
                <tbody key={entry.path.key} data-row-key={entry.path.key} data-row-kind={entry.kind}>
                  {matrix.rows.slice(start, start + groupSize).map(({ measure, key }, index) => (
                    <tr key={index === 0 ? "first" : key} aria-rowindex={start + index + headingRows + 1}>
                      {index === 0 && rowHeading(entry, groupSize)}
                      {measure !== undefined && <th id={measureHeaderID("rows", entry.path, grid.measures[measure].id)} scope="row"
                        className="measure-row-label">{measureName(grid.measures[measure])}</th>}
                      {entry.kind === "group" ? <td colSpan={matrix.columns.length} /> : cells(start + index)}
                    </tr>
                  ))}
                </tbody>
              );
            })}
          </table>
        </div>
      ) : <p role="status">No detail paths or totals are visible.</p>}
    </>
  );
}
