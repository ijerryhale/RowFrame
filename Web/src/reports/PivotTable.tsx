import { Fragment, useMemo, type ReactNode } from "react";
import { formatMeasureValue } from "./measureDisplay";
import { toGrid, type GridCell, type ReportDraft } from "./state";

type Grid = ReturnType<typeof toGrid>;

function HeaderLabel({ header, total }: { header: Grid["rows"][number]; total: string }) {
  if (header.members.length === 0) return total;
  return header.members.map(({ fieldId, label, qualifier }, index) => (
    <Fragment key={fieldId}>
      {index > 0 && <span className="tuple-divider"> / </span>}
      <span className="tuple-member">
        {label}
        {qualifier !== undefined && <small className="member-id">{qualifier}</small>}
      </span>
    </Fragment>
  ));
}

function resultCells(grid: Grid, cells: readonly GridCell[], excludeZeros: boolean, measureIndex?: number) {
  const count = measureIndex === undefined ? grid.measures.length : 1;
  const entries: ReactNode[] = [];
  let nextColumn = 0;

  function addGap(end: number) {
    if (nextColumn < end) {
      entries.push(
        <td className="missing-cell" key={`gap-${nextColumn}`} colSpan={(end - nextColumn) * count}>
          <span aria-hidden="true">—</span><span className="visually-hidden">No data</span>
        </td>,
      );
    }
  }

  for (const { column, values } of cells) {
    addGap(column);
    for (const [index, value] of values.entries()) {
      if (measureIndex !== undefined && index !== measureIndex) continue;
      const measure = grid.measures[index];
      const hidden = value.type !== "null" && excludeZeros && /^-?0+(?:\.0+)?$/.test(value.exact);
      entries.push(
        <td key={`${grid.columns[column].key}-${measure.id}`} className="number-cell"
          title={value.type !== "null" && !hidden ? value.exact : undefined}>
          {value.type === "null"
            ? <span className="null-value">NULL</span>
            : hidden ? "" : formatMeasureValue(value.exact, measure)}
        </td>,
      );
    }
    nextColumn = column + 1;
  }
  addGap(grid.columns.length);
  return entries;
}

export function PivotTable({ result, rowAxis, columnAxis, display, measureLabels }: {
  result: Parameters<typeof toGrid>[0];
  rowAxis: string;
  columnAxis: string;
  display: ReportDraft["display"];
  measureLabels: ReadonlyMap<string, { label: string }>;
}) {
  const grid = useMemo(() => toGrid(result, display.memberLabels), [result, display.memberLabels]);
  if (grid.rows.length === 0 || grid.columns.length === 0) return <p role="status">No matching data.</p>;

  const measuresOnRows = display.measureAxis === "rows";
  return (
    <div className="table-scroll" role="region" aria-label="Pivot result table" tabIndex={0}>
      <table>
        <caption className="visually-hidden">Pivot results by {rowAxis} and {columnAxis}</caption>
        <colgroup span={1} />
        {measuresOnRows && <colgroup span={1} />}
        {grid.columns.map((column) => <colgroup key={column.key} span={measuresOnRows ? 1 : grid.measures.length} />)}
        <thead>
          <tr>
            <th className="axis-corner" rowSpan={measuresOnRows ? undefined : 2} scope="col">
              {rowAxis}
              <span className="column-axis">{columnAxis} →</span>
            </th>
            {measuresOnRows && <th scope="col">Measure</th>}
            {grid.columns.map((column) => (
              <th key={column.key} scope={measuresOnRows ? "col" : "colgroup"} colSpan={measuresOnRows ? 1 : grid.measures.length}>
                <HeaderLabel header={column} total="Total" />
              </th>
            ))}
          </tr>
          {!measuresOnRows && <tr>
            {grid.columns.map((column) => (
              <Fragment key={column.key}>
                {grid.measures.map((measure) => <th key={measure.id} scope="col">{measureLabels.get(measure.id)?.label ?? measure.label}</th>)}
              </Fragment>
            ))}
          </tr>}
        </thead>
        {measuresOnRows
          ? grid.rows.map((row, index) => (
            <tbody key={row.key}>
              {grid.measures.map((measure, measureIndex) => (
                <tr key={measure.id}>
                  {measureIndex === 0 && (
                    <th scope="rowgroup" rowSpan={grid.measures.length}><HeaderLabel header={row} total="Total" /></th>
                  )}
                  <th scope="row" className="measure-row-label">{measureLabels.get(measure.id)?.label ?? measure.label}</th>
                  {resultCells(grid, grid.cells[index], display.excludeZeros, measureIndex)}
                </tr>
              ))}
            </tbody>
          ))
          : <tbody>
            {grid.rows.map((row, index) => (
              <tr key={row.key}>
                <th scope="row"><HeaderLabel header={row} total="Total" /></th>
                {resultCells(grid, grid.cells[index], display.excludeZeros)}
              </tr>
            ))}
          </tbody>}
      </table>
    </div>
  );
}
