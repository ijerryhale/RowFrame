<!--
  rf32-verification.md
  RowFrame

  Copyright (c) 2026 Jerry Hale.

  This file is part of RowFrame and is licensed under the GNU Affero
  General Public License, version 3 only. See LICENSE for the full text.

  SPDX-License-Identifier: AGPL-3.0-only
-->

# RF32 grid verification

The live HTTPS and MySQL workflow passed in Safari 27.2 and Microsoft Edge
158.0.4370.45 on macOS 27.2.1. The fixture uses two fields on each axis and
three measures, with sparse detail and service-computed totals.

The browser checks covered two-axis scrolling and resize, alignment of frozen
headers, keyboard and pointer range selection, accessible names and cell
positions, and focus recovery on row and column collapse. Both renderers copied
the same range. The virtual grid also copied a selection spanning off-screen
cells, preserving the SQL decimal strings and grand totals.

## Rendering cutoff

The measurements are the median of three runs per case, from reading a
completed pivot response to the first browser frame with grid layout.
The table mounted every logical value cell. The virtual grid initially
mounted 50 value cells in Safari and 91 in Edge at each size.

| Logical value cells | Safari table | Safari virtual | Edge table | Edge virtual |
| ---: | ---: | ---: | ---: | ---: |
| 1,083 | 25 ms | 5 ms | 17.7 ms | 8.9 ms |
| 2,352 | 58 ms | 13 ms | 40.1 ms | 6.5 ms |
| 9,075 | 162 ms | 13 ms | 162.8 ms | 8.2 ms |

RowFrame uses the semantic table through 1,400 visible grid cells. This
keeps the smaller fixture on the table and switches to the virtual grid
before the increase in layout time measured at 2,352 cells. The service
query limits stay in effect for both renderers.

## Repeat the checks

Build the web app and run `bash Database/check-workspace-workflow.sh --browsers`
with the local HTTPS and MySQL tools configured. The default run records
timing and mounted counts for the smaller and larger fixtures.

For a direct comparison, make two temporary copies of the web build sources.
Set `semanticCellLimit` in `Web/src/reports/PivotTable.tsx` to
`Number.POSITIVE_INFINITY` in one copy and `0` in the other. Build both and
copy their JavaScript entry bundles into the normal build's `Web/dist/assets`.
Run the same browser workflow with `ROWFRAME_RF32_BENCH_TABLE` and
`ROWFRAME_RF32_BENCH_VIRTUAL` set to the corresponding `/assets/…` paths.
The fixture logs three measurements per renderer at each size.
