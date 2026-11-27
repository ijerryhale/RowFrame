import { Fragment, useMemo, type ReactNode } from "react";
import { toGrid, type GridCell } from "./state";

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

function resultCells(grid: Grid, cells: readonly GridCell[]) {
  const count = grid.measures.length;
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
      entries.push(
        <td key={`${grid.columns[column].key}-${grid.measures[index].id}`} className="number-cell">
          {value.type === "null" ? <span className="null-value">NULL</span> : value.exact}
        </td>,
      );
    }
    nextColumn = column + 1;
  }
  addGap(grid.columns.length);
  return entries;
}

export function PivotTable({ result, rowAxis, columnAxis }: {
  result: Parameters<typeof toGrid>[0];
  rowAxis: string;
  columnAxis: string;
}) {
  const grid = useMemo(() => toGrid(result), [result]);
  if (grid.rows.length === 0 || grid.columns.length === 0) return <p role="status">No matching data.</p>;

  return (
    <div className="table-scroll" role="region" aria-label="Pivot result table" tabIndex={0}>
      <table>
        <caption className="visually-hidden">Pivot results by {rowAxis} and {columnAxis}</caption>
        <colgroup span={1} />
        {grid.columns.map((column) => <colgroup key={column.key} span={grid.measures.length} />)}
        <thead>
          <tr>
            <th rowSpan={2} scope="col">
              {rowAxis}
              <span className="column-axis">{columnAxis} →</span>
            </th>
            {grid.columns.map((column) => (
              <th key={column.key} scope="colgroup" colSpan={grid.measures.length}>
                <HeaderLabel header={column} total="Total" />
              </th>
            ))}
          </tr>
          <tr>
            {grid.columns.map((column) => (
              <Fragment key={column.key}>
                {grid.measures.map((measure) => <th key={measure.id} scope="col">{measure.label}</th>)}
              </Fragment>
            ))}
          </tr>
        </thead>
        <tbody>
          {grid.rows.map((row, index) => (
            <tr key={row.key}>
              <th scope="row"><HeaderLabel header={row} total="Total" /></th>
              {resultCells(grid, grid.cells[index])}
            </tr>
          ))}
        </tbody>
      </table>
    </div>
  );
}
