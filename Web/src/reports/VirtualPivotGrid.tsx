//
//  VirtualPivotGrid.tsx
//  RowFrame
//
//  Copyright (c) 2026 Jerry Hale.
//
//  This file is part of RowFrame and is licensed under the GNU Affero
//  General Public License, version 3 only. See LICENSE for the full text.
//
//  SPDX-License-Identifier: AGPL-3.0-only
//

import { useCallback, type CSSProperties, type ReactNode } from "react";
import { defaultRangeExtractor, observeElementOffset, useVirtualizer, type Range, type Virtualizer } from "@tanstack/react-virtual";
import type { VisiblePath } from "./pivotGrid";
import type { PivotMatrix } from "./pivotMatrix";
import { frozenHeadOverhang, type PivotNavigation } from "./usePivotNavigation";
import type { ColumnHeader, PivotCellPresentation } from "./PivotTable";

const rowHeight = 52;
const columnWidth = 184;
const headerRowHeight = 48;
const rowOverscan = 4;
const columnOverscan = 2;

interface Props {
  matrix: PivotMatrix;
  navigation: PivotNavigation;
  headers: readonly ColumnHeader[][];
  label: string;
  rowAxis: string;
  columnAxis: string;
  measuresOnRows: boolean;
  rowLabel: (entry: VisiblePath) => ReactNode;
  columnLabel: (header: ColumnHeader) => ReactNode;
  columnID: (header: ColumnHeader) => string;
  measureName: (index: number) => string;
  presentCell: (row: number, column: number) => PivotCellPresentation;
}

function observeBody(instance: Virtualizer<HTMLDivElement, HTMLElement>, update: (rect: { width: number; height: number }) => void) {
  const scroll = instance.scrollElement;
  const corner = scroll?.querySelector<HTMLElement>("[data-frozen-left]");
  if (!scroll || !corner) return;
  const measure = () => {
    const overhang = frozenHeadOverhang(scroll, corner);
    scroll.style.setProperty("--pivot-head-overhang", `${overhang}px`);
    scroll.style.setProperty("--pivot-frozen-height", `${corner.offsetHeight - overhang}px`);
    update({
      width: Math.max(1, scroll.clientWidth - corner.offsetWidth),
      height: Math.max(1, scroll.clientHeight - corner.offsetHeight + overhang),
    });
  };
  measure();
  const observer = new ResizeObserver(measure);
  observer.observe(scroll);
  observer.observe(corner);
  return () => observer.disconnect();
}

function observeRows(instance: Virtualizer<HTMLDivElement, HTMLElement>, update: (offset: number, active: boolean) => void) {
  const scroll = instance.scrollElement;
  const head = scroll?.querySelector<HTMLElement>("[data-frozen-head]");
  if (!scroll || !head) return;
  const report = (offset: number, active: boolean) => update(Math.max(0, offset - frozenHeadOverhang(scroll, head)), active);
  const stop = observeElementOffset(instance, report);
  const observer = new ResizeObserver(() => report(scroll.scrollTop, false));
  observer.observe(scroll);
  observer.observe(head);
  return () => { observer.disconnect(); stop?.(); };
}

function withPinned(indices: number[], extra: readonly (number | undefined)[]) {
  const included = new Set(indices);
  for (const index of extra) {
    if (index !== undefined) included.add(index);
  }
  return [...included].sort((left, right) => left - right);
}

export function VirtualPivotGrid({
  matrix, navigation, headers, label, rowAxis, columnAxis, measuresOnRows,
  rowLabel, columnLabel, columnID, measureName, presentCell,
}: Props) {
  const { active, focusedHeader, scroll } = navigation;
  const activeRow = active?.row;
  const activeColumn = active?.column;
  const getScrollElement = useCallback(() => scroll.current, [scroll]);
  const headerRow = focusedHeader?.axis === "rows" ? matrix.rowStarts.get(focusedHeader.path) : undefined;
  const headerColumn = focusedHeader?.axis === "columns"
    ? headers.flat().find(({ path, slot }) => path.key === focusedHeader.path && slot === "branch")?.start : undefined;

  const rows = useVirtualizer({
    count: matrix.rows.length, getScrollElement, estimateSize: () => rowHeight, observeElementRect: observeBody,
    observeElementOffset: observeRows,
    getItemKey: useCallback((index: number) => matrix.rows[index].key, [matrix.rows]), overscan: rowOverscan,
    rangeExtractor: useCallback((range: Range) => {
      const indices = defaultRangeExtractor(range);
      return withPinned(indices, [
        matrix.rows[indices[0]]?.groupStart,
        activeRow === undefined ? undefined : matrix.rows[activeRow]?.groupStart,
        activeRow, headerRow,
      ]);
    }, [activeRow, headerRow, matrix.rows]),
  });
  const columns = useVirtualizer({
    count: matrix.columns.length, getScrollElement, horizontal: true,
    estimateSize: () => columnWidth, observeElementRect: observeBody,
    getItemKey: useCallback((index: number) => matrix.columns[index].key, [matrix.columns]), overscan: columnOverscan,
    rangeExtractor: useCallback((range: Range) => withPinned(defaultRangeExtractor(range), [activeColumn, headerColumn]),
      [activeColumn, headerColumn]),
  });

  const visibleRows = rows.getVirtualItems();
  const visibleColumns = columns.getVirtualItems();
  const headingRows = headers.length + (measuresOnRows ? 0 : 1);
  const headingHeight = headingRows * headerRowHeight;
  const gutterColumns = measuresOnRows ? 2 : 1;
  const left = (offset: number) => `calc(var(--pivot-gutter) + ${offset}px)`;

  return (
    <div className={`table-scroll virtual-pivot${measuresOnRows ? " virtual-measures-on-rows" : ""}`}
      ref={scroll} data-pivot-renderer="virtual" {...navigation.events}>
      <div className="virtual-pivot-grid" role="grid" aria-label={label} aria-multiselectable="true"
        aria-rowcount={matrix.rows.length + headingRows} aria-colcount={matrix.columns.length + gutterColumns}
        style={{ width: left(columns.getTotalSize()), height: headingHeight + rows.getTotalSize() }}>
        <div className="virtual-pivot-head" role="rowgroup" data-frozen-head style={{ height: headingHeight }}>
          {headers.map((level, index) => (
            <div key={index} role="row" aria-rowindex={index + 1} className="virtual-pivot-heading"
              style={{ top: index * headerRowHeight, height: headerRowHeight }}>
              {index === 0 && (
                <div role="columnheader" aria-colindex={1} aria-colspan={gutterColumns} aria-rowspan={headingRows}
                  className="virtual-pivot-corner" data-frozen-left style={{ height: headingHeight }}>
                  <div className="virtual-corner-label">
                    {rowAxis}<span className="column-axis">{columnAxis} →</span>
                  </div>
                  {measuresOnRows && <div className="virtual-corner-measure">Measure</div>}
                </div>
              )}
              {level.filter(({ start, span }) => visibleColumns.some(({ index }) => index >= start && index < start + span))
                .map((header) => (
                  <div key={columnID(header)} role="columnheader" aria-colindex={header.start + gutterColumns + 1}
                    aria-colspan={header.span} aria-rowspan={header.rowSpan} id={columnID(header)}
                    className={`virtual-column-label${header.total || header.collapsed ? " pivot-total-column" : ""}`}
                    data-column-header={header.slot === "value" || header.collapsed ? "value" : "branch"} data-path-key={header.path.key}
                    style={{ insetInlineStart: left(header.start * columnWidth), width: header.span * columnWidth,
                      height: header.rowSpan * headerRowHeight }}>
                    <span className="virtual-column-text">{columnLabel(header)}</span>
                  </div>
                ))}
            </div>
          ))}
          {!measuresOnRows && (
            <div role="row" aria-rowindex={headingRows} className="virtual-pivot-heading"
              style={{ top: headers.length * headerRowHeight, height: headerRowHeight }}>
              {visibleColumns.map(({ index, start, size, key }) => {
                const title = measureName(matrix.columns[index].measure!);
                return (
                  <div key={key} role="columnheader" aria-colindex={index + gutterColumns + 1} title={title}
                    className="virtual-column-label virtual-column-measure"
                    style={{ insetInlineStart: left(start), width: size, height: headerRowHeight }}>{title}</div>
                );
              })}
            </div>
          )}
        </div>
        <div role="rowgroup">
          {visibleRows.map(({ index, start, size, key }) => {
            const slot = matrix.rows[index];
            const { entry, groupStart, groupSize, measure } = slot;
            return (
              <div role="row" key={key} aria-rowindex={index + headingRows + 1} className="virtual-pivot-row"
                data-row-key={entry.path.key} data-row-kind={entry.kind} style={{ top: headingHeight + start, height: size }}>
                {groupStart === index && (
                  <div role="rowheader" aria-colindex={1} aria-rowspan={groupSize}
                    aria-colspan={entry.kind === "group" ? gutterColumns : 1} className="pivot-row-label virtual-row-label"
                    style={{ "--pivot-indent": Math.max(0, entry.path.level - 1), height: groupSize * size } as CSSProperties}>
                    {rowLabel(entry)}
                  </div>
                )}
                {measure !== undefined && (
                  <div role="rowheader" aria-colindex={2} className="virtual-measure-row" title={measureName(measure)}>
                    {measureName(measure)}
                  </div>
                )}
                {entry.kind !== "group" && visibleColumns.map((column) => {
                  const { content, ...cell } = presentCell(index, column.index);
                  return (
                    <div key={column.key} {...cell} aria-colindex={column.index + gutterColumns + 1}
                      style={{ insetInlineStart: left(column.start), width: column.size }}>{content}</div>
                  );
                })}
              </div>
            );
          })}
        </div>
      </div>
    </div>
  );
}
