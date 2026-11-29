//
//  usePivotNavigation.ts
//  RowFrame
//
//  Copyright (c) 2026 Jerry Hale.
//
//  This file is part of RowFrame and is licensed under the GNU Affero
//  General Public License, version 3 only. See LICENSE for the full text.
//
//  SPDX-License-Identifier: AGPL-3.0-only
//

import { useLayoutEffect, useRef, useState, type ClipboardEvent, type FocusEvent, type KeyboardEvent, type MouseEvent } from "react";
import type { Axis } from "./pivotGrid";
import { cellIdentity, cellRange, selectionTSV, type CellKey, type PivotMatrix, type Position } from "./pivotMatrix";

interface Selection {
  anchor: CellKey;
  focus: CellKey;
}

interface HeaderKey {
  axis: Axis;
  path: string;
}

type FocusTarget = "cell" | HeaderKey;

function positionOf(element: EventTarget | null): Position | undefined {
  if (!(element instanceof HTMLElement) || element.dataset.cellRow === undefined) return;
  return { row: Number(element.dataset.cellRow), column: Number(element.dataset.cellColumn) };
}

function headerOf(element: EventTarget | null): HeaderKey | undefined {
  if (!(element instanceof HTMLElement) || !element.classList.contains("pivot-toggle")) return;
  return { axis: element.dataset.axis as Axis, path: element.dataset.pathKey! };
}

export function frozenHeadOverhang(scroll: HTMLElement, head: HTMLElement) {
  return Math.max(0, head.offsetHeight - Math.max(0, scroll.clientHeight - 52));
}

function frozenArea(container: HTMLElement) {
  const head = container.querySelector<HTMLElement>("[data-frozen-head]");
  const top = head ? head.offsetHeight - frozenHeadOverhang(container, head) : 0;
  const left = Array.from(container.querySelectorAll<HTMLElement>("[data-frozen-left]"))
    .reduce((width, header) => width + header.getBoundingClientRect().width, 0);
  return { top, left };
}

function reveal(container: HTMLElement, element: HTMLElement) {
  const bounds = container.getBoundingClientRect();
  const item = element.getBoundingClientRect();
  const frozen = frozenArea(container);
  const top = bounds.top + container.clientTop;
  const left = bounds.left + container.clientLeft;
  const offset = (start: number, size: number, edge: number, viewport: number) => {
    if (edge >= viewport) return 0;
    if (start < edge || size > viewport - edge) return start - edge;
    return Math.max(0, start + size - viewport);
  };
  container.scrollTop += offset(item.top - top, item.height, frozen.top, container.clientHeight);
  container.scrollLeft += offset(item.left - left, item.width, frozen.left, container.clientWidth);
}

export function usePivotNavigation(matrix: PivotMatrix, id: string, mode: "table" | "virtual") {
  const scroll = useRef<HTMLDivElement>(null);
  const pendingFocus = useRef<FocusTarget | undefined>(undefined);
  const [selection, setSelection] = useState<Selection>();
  const [focusedHeader, setFocusedHeader] = useState<HeaderKey>();
  const [copyMessage, setCopyMessage] = useState("");
  const active = (selection && matrix.resolve(selection.focus)) ?? matrix.first;
  const anchor = (selection && matrix.resolve(selection.anchor)) ?? active;
  const range = active && anchor ? cellRange(anchor, active) : undefined;

  const idFor = (cell: CellKey) => `${id}-cell-${encodeURIComponent(cellIdentity(cell))}`;
  const activeCell = active && matrix.cellAt(active);
  const activeId = activeCell && idFor(activeCell);

  function preserveFocus(keepCell = false) {
    if (keepCell) {
      pendingFocus.current = "cell";
      return;
    }
    const element = document.activeElement;
    if (!scroll.current?.contains(element)) return;
    pendingFocus.current = positionOf(element) ? "cell" : headerOf(element);
  }

  useLayoutEffect(() => {
    if (!pendingFocus.current) return;
    let frame = 0;
    let tries = 0;
    const focus = () => {
      const container = scroll.current;
      const target = pendingFocus.current;
      if (!container || !target) return;
      const cell = activeId ? document.getElementById(activeId) : null;
      const element = target === "cell" ? cell :
        Array.from(container.querySelectorAll<HTMLButtonElement>(".pivot-toggle")).find(({ dataset }) =>
          dataset.axis === target.axis && dataset.pathKey === target.path);
      if (element) {
        if (target === "cell") reveal(container, element);
        if (document.activeElement !== element) element.focus({ preventScroll: target === "cell" });
        pendingFocus.current = undefined;
      } else if (tries++ < 3) {
        frame = requestAnimationFrame(focus);
      } else {
        pendingFocus.current = undefined;
      }
    };
    focus();
    return () => cancelAnimationFrame(frame);
  }, [activeId, matrix, mode, selection]);

  function select(position: Position, extend: boolean, origin?: Position) {
    const cell = matrix.cellAt(position);
    if (!cell) return;
    const start = origin && matrix.cellAt(origin);
    pendingFocus.current = "cell";
    setCopyMessage("");
    setSelection({ anchor: extend ? selection?.anchor ?? start ?? cell : cell, focus: cell });
  }

  function onKeyDown(event: KeyboardEvent<HTMLDivElement>) {
    const origin = positionOf(event.target);
    if (!origin || !matrix.first || event.altKey) return;

    let { row, column } = origin;
    const lastRow = matrix.rows.length - 1;
    const lastColumn = matrix.columns.length - 1;
    const edge = event.ctrlKey || event.metaKey;
    const container = event.currentTarget;
    // WebKit can send a control character as the key for Shift+Arrow.
    const key = event.code.startsWith("Arrow") ? event.code : event.key;
    switch (key) {
      case "ArrowUp": row = edge ? 0 : row - 1; break;
      case "ArrowDown": row = edge ? lastRow : row + 1; break;
      case "ArrowLeft": column = edge ? 0 : column - 1; break;
      case "ArrowRight": column = edge ? lastColumn : column + 1; break;
      case "Home": column = 0; if (edge) row = 0; break;
      case "End": column = lastColumn; if (edge) row = lastRow; break;
      case "PageUp": case "PageDown": {
        const height = (event.target as HTMLElement).offsetHeight;
        const page = Math.max(1, Math.floor((container.clientHeight - frozenArea(container).top) / Math.max(1, height)));
        row += key === "PageUp" ? -page : page;
        break;
      }
      default: return;
    }
    event.preventDefault();
    row = Math.max(0, Math.min(lastRow, row));
    column = Math.max(0, Math.min(lastColumn, column));
    const step = row < origin.row ? -1 : 1;
    while (row >= 0 && row <= lastRow && matrix.rows[row].entry.kind === "group") row += step;
    if (row < 0) row = matrix.first.row;
    if (row > lastRow) row = origin.row;
    select({ row, column }, event.shiftKey, origin);
  }

  function onCopy(event: ClipboardEvent<HTMLDivElement>) {
    if (!range || !positionOf(event.target)) return;
    event.preventDefault();
    event.clipboardData.setData("text/plain", selectionTSV(matrix, range));
    setCopyMessage("Copied selection.");
  }

  async function copySelection() {
    if (!range) return;
    try {
      await navigator.clipboard.writeText(selectionTSV(matrix, range));
      setCopyMessage("Copied selection.");
    } catch {
      setCopyMessage("Clipboard access failed. Focus a cell and use your copy shortcut.");
    }
  }

  function onFocusCapture(event: FocusEvent<HTMLDivElement>) {
    setFocusedHeader(headerOf(event.target));
    if (positionOf(event.target) && !pendingFocus.current) reveal(event.currentTarget, event.target);
  }

  function onBlurCapture(event: FocusEvent<HTMLDivElement>) {
    if (!event.currentTarget.contains(event.relatedTarget)) setFocusedHeader(undefined);
  }

  function onMouseDown(event: MouseEvent<HTMLDivElement>) {
    if (event.button === 0 && event.target instanceof Element && event.target.closest("[data-cell-row]")) {
      event.preventDefault();
    }
  }

  function cellProps(row: number, column: number, label: string) {
    const cell = matrix.cellAt({ row, column })!;
    const id = idFor(cell);
    return {
      id, role: "gridcell", "aria-label": label, "data-cell-row": row, "data-cell-column": column,
      "data-column-key": cell.columnKey, "data-measure-id": cell.measureId,
      "aria-selected": !!selection && !!range && row >= range.top && row <= range.bottom && column >= range.left && column <= range.right,
      tabIndex: id === activeId ? 0 : -1,
      onClick: (event: MouseEvent<HTMLElement>) => select({ row, column }, event.shiftKey, active),
    } as const;
  }

  return {
    scroll, active, focusedHeader, preserveFocus, cellProps, copySelection, copyMessage,
    events: { onKeyDown, onCopy, onFocusCapture, onBlurCapture, onMouseDown },
  };
}

export type PivotNavigation = ReturnType<typeof usePivotNavigation>;
