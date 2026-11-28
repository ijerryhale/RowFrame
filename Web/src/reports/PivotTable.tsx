import { Fragment, useId, useLayoutEffect, useMemo, useRef, type CSSProperties } from "react";
import { formatMeasureValue } from "./measureDisplay";
import {
  buildPivotGrid, defaultLevel, memberDisplay, sortableMeasures, visibleAxis, visibleIntersection,
  type Axis, type AxisPath, type GridLayout, type LevelLayout, type PivotGrid, type PivotResult, type Rollups,
  type VisiblePath,
} from "./pivotGrid";
import type { ReportDraft } from "./state";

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
  onLayoutChange: (layout: GridLayout) => void;
}

function ResultLayout({ grid, layout, rowFields, columnFields, measureLabels, onChange }: {
  grid: PivotGrid;
  layout: GridLayout;
  rowFields: Props["rowFields"];
  columnFields: Props["columnFields"];
  measureLabels: Props["measureLabels"];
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
        <fieldset key={axis}>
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
      <fieldset>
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

interface ColumnHeader {
  path: AxisPath;
  slot: "branch" | "value";
  expandable?: boolean;
  span: number;
  rowSpan: number;
  total?: "subtotal" | "total";
  collapsed?: boolean;
}

function columnHeaders(columns: readonly VisiblePath[], depth: number, valueSpan: number) {
  const headers = Array.from({ length: depth }, (): ColumnHeader[] => []);
  const ids = new Map<string, ColumnHeader[]>();
  const expanded = new Set(columns.flatMap(({ ancestors }) => ancestors.map(({ key }) => key)));
  for (const { path, ancestors, kind, expandable } of columns) {
    const lineage: ColumnHeader[] = ancestors.map((path) =>
      ({ path, slot: "branch", expandable: true, span: valueSpan, rowSpan: 1 }));
    if (kind === "subtotal") lineage.push({ path, slot: "branch", expandable: expanded.has(path.key), span: valueSpan, rowSpan: 1 });
    lineage.push({
      path,
      slot: kind === "collapsed" ? "branch" : "value",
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

export function PivotTable({
  result, rowFields, columnFields, display, measureLabels, measureRollups, layout, onLayoutChange,
}: Props) {
  const grid = useMemo(() => buildPivotGrid(result, rowFields.length, columnFields.length, measureRollups),
    [result, rowFields.length, columnFields.length, measureRollups]);
  const rows = visibleAxis(grid, "rows", layout, display.excludeZeros);
  const columns = visibleAxis(grid, "columns", layout, display.excludeZeros);
  const measuresOnRows = display.measureAxis === "rows";
  const rowHeaderCount = measuresOnRows ? 2 : 1;
  const columnDepth = Math.max(1, grid.columns.depth);
  const { headers, lineage } = columnHeaders(columns, columnDepth, measuresOnRows ? 1 : grid.measures.length);
  const hasTable = grid.hasDetail && rows.length > 0 && columns.length > 0;
  const baseId = useId();
  const scroll = useRef<HTMLDivElement>(null);
  const corner = useRef<HTMLTableCellElement>(null);

  useLayoutEffect(() => {
    const container = scroll.current;
    const header = corner.current;
    if (!container || !header || !measuresOnRows) return;
    const setOffset = () => container.style.setProperty("--row-header-width", `${header.getBoundingClientRect().width}px`);
    setOffset();
    const observer = new ResizeObserver(setOffset);
    observer.observe(header);
    return () => observer.disconnect();
  }, [hasTable, measuresOnRows]);

  const heading = (fields: readonly ResultField[], fallback: string) =>
    fields.map(({ label }) => label).join(" / ") || fallback;
  const rowAxis = heading(rowFields, "All rows");
  const columnAxis = heading(columnFields, "All columns");
  const headerId = (axis: Axis, slot: string, key: string) => `${baseId}-${axis}-${slot}-${encodeURIComponent(key)}`;
  const rowID = (path: AxisPath) => headerId("rows", "value", path.key);
  const columnID = ({ slot, path }: ColumnHeader) => headerId("columns", slot, path.key);
  const measureName = ({ id, label }: PivotGrid["measures"][number]) => measureLabels.get(id)?.label ?? label;
  const measureHeaderID = (axis: Axis, path: AxisPath, measureId: string) => headerId(axis, `measure-${measureId}`, path.key);

  function toggle(axis: Axis, key: string) {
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
        data-path-key={path.key} onClick={() => toggle(axis, path.key)}>
        <span aria-hidden="true">{collapsed ? "▸" : "▾"}</span><span className="tuple-member">{member}</span>
      </button>
    );
  }

  function totalLabel(axis: Axis) {
    return grid[axis].depth > 0 && layout.showGrandTotal &&
      (axis === "rows" || !layout[axis].showTotal || grid.rows.depth === 0) ? "Grand total" : "Total";
  }

  function cells(row: VisiblePath, measureIndex?: number) {
    const measures = measureIndex === undefined ? grid.measures.map((_, index) => index) : [measureIndex];
    return columns.map((column) => {
      const visible = visibleIntersection(grid, layout, row, column);
      const values = visible ? grid.values(row.path.key, column.path.key) : undefined;
      const columnIDs = lineage.get(column.path.key)?.map(columnID) ?? [];
      const rowIDs = [...row.ancestors, row.path].map(rowID);
      return measures.map((index) => {
        const measure = grid.measures[index];
        const headers = [...rowIDs, ...columnIDs, measureHeaderID(measuresOnRows ? "rows" : "columns",
          measuresOnRows ? row.path : column.path, measure.id)].join(" ");
        const value = values?.[index];
        const key = JSON.stringify([column.path.key, measure.id]);
        const data = { "data-column-key": column.path.key, "data-measure-id": measure.id };
        if (!visible) return <td key={key} headers={headers} className="hidden-pivot-value" {...data} />;
        if (values === undefined) {
          return <td key={key} headers={headers} className="missing-cell" {...data}>
            <span aria-hidden="true">—</span><span className="visually-hidden">No data</span>
          </td>;
        }
        if (!grid.supports(index, row.path.level, column.path.level)) {
          return <td key={key} headers={headers} className="unsupported-cell" title="Rollup unavailable" {...data}>
            <span aria-hidden="true">N/A</span><span className="visually-hidden">Rollup unavailable</span>
          </td>;
        }
        return (
          <td key={key} headers={headers} className="number-cell" title={value?.value} {...data}>
            {value ? formatMeasureValue(value.value, measure) : <span className="null-value">NULL</span>}
          </td>
        );
      });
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
          measureLabels={measureLabels} onChange={onLayoutChange} />}
      {hasTable ? (
        <div className="table-scroll" role="region" aria-label="Pivot result table" tabIndex={0} ref={scroll}>
          <table>
            <caption className="visually-hidden">Pivot results by {rowAxis} and {columnAxis}</caption>
            <thead>
              {headers.map((cells, index) => (
                <tr key={index}>
                  {index === 0 && (
                    <>
                      <th ref={corner} className="axis-corner pivot-row-label" rowSpan={columnDepth + (measuresOnRows ? 0 : 1)} scope="col">
                        {rowAxis}<span className="column-axis">{columnAxis} →</span>
                      </th>
                      {measuresOnRows && <th className="measure-heading" scope="col" rowSpan={columnDepth}>Measure</th>}
                    </>
                  )}
                  {cells.map((header) => (
                    <th key={columnID(header)} id={columnID(header)} data-path-key={header.path.key}
                      data-column-header={header.slot === "value" || header.collapsed ? "value" : "branch"}
                      className={header.total || header.collapsed ? "pivot-total-column" : undefined}
                      colSpan={header.span} rowSpan={header.rowSpan}
                      scope={(header.slot === "value" || header.collapsed) && header.span === 1 ? "col" : undefined}>
                      {header.total === "subtotal" ? "Subtotal" : header.path.level === 0 ? totalLabel("columns")
                        : memberHeader("columns", header.path, header.expandable, header.collapsed)}
                    </th>
                  ))}
                </tr>
              ))}
              {!measuresOnRows && (
                <tr>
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
              const measureRows = measuresOnRows && entry.kind !== "group";
              const rowMeasures = measureRows ? grid.measures : [undefined];
              return (
                <tbody key={entry.path.key} data-row-key={entry.path.key} data-row-kind={entry.kind}>
                  {rowMeasures.map((measure, index) => (
                    <tr key={index === 0 ? "first" : `measure-${measure?.id}`}>
                      {index === 0 && rowHeading(entry, rowMeasures.length)}
                      {measure && <th id={measureHeaderID("rows", entry.path, measure.id)} scope="row"
                        className="measure-row-label">{measureName(measure)}</th>}
                      {entry.kind === "group" ? <td colSpan={columns.length * (measuresOnRows ? 1 : grid.measures.length)} />
                        : cells(entry, measure ? index : undefined)}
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
