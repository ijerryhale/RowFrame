//
//  grid-benchmark.mjs
//  RowFrame
//
//  Copyright (c) 2026 Jerry Hale.
//
//  This file is part of RowFrame and is licensed under the GNU Affero
//  General Public License, version 3 only. See LICENSE for the full text.
//
//  SPDX-License-Identifier: AGPL-3.0-only
//

import assert from "node:assert/strict";

export async function benchmarkGrid({ browser, app, wideRow, evaluate, navigate, waitFor, measureGrid, rendererMemory }) {
  const cases = [
    { name: "sparse-small", groups: 2, rows: 19, columns: 57 },
    { name: "sparse-medium", groups: 3, rows: 28, columns: 84 },
    { name: "sparse-large", groups: 6, rows: 55, columns: 165 },
    { name: "wide", groups: 6, rows: 12, columns: 165 },
  ];
  const key = "rowframe:unsaved-report:v1";
  const stored = await evaluate((key) => sessionStorage.getItem(key), key);
  assert.ok(stored);

  try {
    for (const entry of cases) {
      for (const mode of ["table", "virtual"]) {
        const samples = [];
        for (let attempt = 0; attempt < 3; attempt += 1) {
          await evaluate((key, original, entry, wideRow) => {
            const saved = JSON.parse(original);
            const active = saved.drafts[saved.active];
            active.draft.filters[0].value.text = String(entry.groups);
            if (entry.name === "wide") active.draft.rows = [wideRow];
            sessionStorage.setItem(key, JSON.stringify(saved));
          }, key, stored, entry, wideRow);
          const page = `/rf37-${mode}.html?fixture=${entry.name}&sample=${attempt}`;
          await navigate(app + page);
          await waitFor((page) => location.pathname + location.search === page && !!document.querySelector(".pivot-results"), page);
          await evaluate(() => {
            const style = document.createElement("style");
            style.textContent = ".pivot-results [data-pivot-renderer] {width: min(900px, 100%); height: 400px; max-height: 400px;}";
            document.head.append(style);
          });
          const baseline = await rendererMemory();
          const render = await measureGrid();
          const scroll = await measureScrolling(evaluate, waitFor);
          const retained = await rendererMemory();
          assert.equal(render.mode, mode);
          assert.deepEqual([render.logicalRows, render.logicalColumns], [entry.rows, entry.columns]);
          assert.ok(scroll.horizontal > 0 && scroll.vertical > 0, "Both axes must scroll in the benchmark viewport.");
          if (baseline.pids) assert.deepEqual(retained.pids, baseline.pids, "Web Content process set changed during sampling.");
          samples.push({ render, scroll, baseline, retained });
        }
        console.log("RF37 benchmark", JSON.stringify({ browser, mode, fixture: entry.name, samples }));
      }
    }
  } finally {
    await evaluate((key, original) => sessionStorage.setItem(key, original), key, stored);
    await navigate(app + "/");
    await waitFor(() => location.pathname === "/" && !!document.querySelector(".pivot-results"));
  }
}

export async function measureLayout(evaluate, waitFor, run, columnDepth = 2) {
  await waitFor(() => !!document.querySelector(".pivot-results"));
  await evaluate((headerRows) => {
    window.rf32Paint = null;
    let decoded, submitted;
    document.querySelector(".report-builder").addEventListener("submit", () => { submitted = performance.now(); }, { once: true });
    const isPivot = (response) => /\/api\/v1\/pivots\/[^/]+$/.test(new URL(response.url).pathname);
    const originalJson = Response.prototype.json;
    const originalText = Response.prototype.text;
    Response.prototype.json = async function () {
      const body = await originalJson.call(this);
      if (isPivot(this) && body.status === "completed") decoded = performance.now();
      return body;
    };
    Response.prototype.text = async function () {
      const body = await originalText.call(this);
      if (isPivot(this) && body.includes('"completed"')) decoded = performance.now();
      return body;
    };
    const observer = new MutationObserver(() => {
      const grid = document.querySelector(".pivot-results [data-pivot-renderer]");
      if (decoded === undefined || !grid?.querySelector("[data-cell-row]")) return;
      observer.disconnect();
      Response.prototype.json = originalJson;
      Response.prototype.text = originalText;
      requestAnimationFrame(() => {
        const role = grid.querySelector('[role="grid"]');
        role.getBoundingClientRect();
        window.rf32Paint = {
          mode: grid.dataset.pivotRenderer, ms: Math.round((performance.now() - decoded) * 10) / 10,
          queryMs: submitted === undefined ? null : Math.round((decoded - submitted) * 10) / 10,
          mounted: grid.querySelectorAll("[data-cell-row]").length,
          elements: grid.querySelectorAll("*").length,
          logicalRows: Number(role.getAttribute("aria-rowcount")) - headerRows,
          logicalColumns: Number(role.getAttribute("aria-colcount")) - 1,
        };
      });
    });
    observer.observe(document.querySelector(".pivot-results"), { childList: true, subtree: true });
  }, columnDepth + 1);
  await run();
  return waitFor(() => window.rf32Paint);
}

export async function measureScrolling(evaluate, waitFor) {
  await evaluate(() => {
    window.rf37Scroll = null;
    const grid = document.querySelector(".pivot-results [data-pivot-renderer]");
    const count = 24;
    const frames = [];
    const valueCells = () => grid.querySelectorAll("[data-cell-row]").length;
    const width = grid.clientWidth, height = grid.clientHeight;
    const maxLeft = grid.scrollWidth - width, maxTop = grid.scrollHeight - height;
    let previous, horizontal = 0, vertical = 0, peakCells = valueCells(), peakElements = grid.querySelectorAll("*").length;

    function frame(now) {
      if (previous !== undefined) frames.push(now - previous);
      horizontal = Math.max(horizontal, grid.scrollLeft);
      vertical = Math.max(vertical, grid.scrollTop);
      peakCells = Math.max(peakCells, valueCells());
      peakElements = Math.max(peakElements, grid.querySelectorAll("*").length);
      if (frames.length === count) {
        const sorted = [...frames].sort((a, b) => a - b);
        const round = (value) => Math.round(value * 10) / 10;
        grid.scrollTo(0, 0);
        requestAnimationFrame(() => requestAnimationFrame(() => {
          window.rf37Scroll = { width, height, horizontal, vertical, peakCells, peakElements,
            medianMs: round((sorted[11] + sorted[12]) / 2), p95Ms: round(sorted[Math.ceil(count * 0.95) - 1]),
            over25ms: frames.filter((ms) => ms > 25).length };
        }));
        return;
      }
      const fraction = 1 - Math.abs(1 - (2 * (frames.length + 1)) / count);
      grid.scrollTo(Math.round(maxLeft * fraction), Math.round(maxTop * fraction));
      previous = now;
      requestAnimationFrame(frame);
    }
    requestAnimationFrame(frame);
  });
  return waitFor(() => window.rf37Scroll);
}
