<!--
  rf37-verification.md
  RowFrame

  Copyright (c) 2026 Jerry Hale.

  This file is part of RowFrame and is licensed under the GNU Affero
  General Public License, version 3 only. See LICENSE for the full text.

  SPDX-License-Identifier: AGPL-3.0-only
-->

# RF37 browser workflow verification

Verified November 28, 2026, against the RF36a baseline (`5f5301e`) with the RF37 fixture updates. The disposable stack used a 12-core Apple M3 Pro MacBook Pro (Mac15,7), 18 GB RAM, macOS 27.2.1 build 26B131, Node.js 26.13.1, and MySQL 26.10.0. The Swift service and both fixture identity providers ran over loopback HTTPS.

## Workflow checks

- The live API and MySQL workflow covers discovery and paging, restricted rows and fields, typed input and filter operands, exact SQL detail and totals, saved-report actions, repair, and source revocation. The desktop checks also cover keyboard and pointer arrangement, axis swap, stale timestamps, timeout and Retry, clipboard output, reauthentication, and workspace switching during Refresh All.
- Refresh All checks the two-job limit using a queued third report. The tests cancel or supersede a refresh while another report keeps running, compare both refreshed datasets to changed SQL data, and verify that unsaved edits survive the batch.
- The web build, 32 web tests, 13 Swift core tests, and 222 API contract examples passed. The service served the same contract as the repository, and the disposable service trace contained no database credential values.

## Keyboard and accessibility

The 55-row by 165-column virtual grid kept keyboard focus on an off-screen selected cell through horizontal and vertical scrolling and a viewport resize. The keyboard checks also covered jumping to the first and last cells, moving with the arrow keys, extending selections with Shift, and restoring focus after groups were collapsed and expanded. The complete clipboard range retained the SQL grand total and exact decimal strings while most cells were off-screen.

Safari WebDriver and the Edge accessibility tree both reported the focused far corner as a `gridcell` with “Row 55 of 55, Grand total. Column 165 of 165, Total. Distinct count of customer_id: 4”. Moving to the nearby detail cell exposed row group 6, row item 48, column group 6, column item 48, the measure, and value 1. The smaller semantic table also reported a `gridcell` with both nested headers and the measure on keyboard focus.

Safari exercised native keyboard input and pointer clicks. Its drag placement uses synthetic browser events because SafariDriver does not deliver the drop in this fixture. Edge exercised keyboard input and the full pointer drag sequence.

| Environment | Result |
| --- | --- |
| Safari 27.2 on macOS | Passed live workflow, keyboard, clipboard, and browser accessibility checks. |
| Edge 158.0.4370.45 on macOS | Passed live workflow, keyboard, clipboard, and browser accessibility checks in a temporary headless profile. |
| Native VoiceOver speech in Safari and Edge | Deferred. The headed probes could read browser accessibility names. VoiceOver’s native speech and captions could not be captured in this desktop session. |
| Edge on Windows or Linux, NVDA, JAWS, and other browser/screen-reader pairs | Deferred. The fixture was run on macOS. |

To check the spoken result in a regular browser window, turn on VoiceOver, focus a value in a wide pivot, and use Control-End to jump to the far corner. Move back to a detail cell with the arrow keys. Listen for the row and column paths, measure, and value at both positions. If the VoiceOver cursor is elsewhere, use the command that moves it to the keyboard focus. [Apple VoiceOver navigation commands](https://support.apple.com/guide/voiceover/cpvokys04/mac)

## Renderer measurement

The source fixture has 48 MySQL rows, two nested fields per axis in the sparse cases, and three measures (sum, minimum, and distinct count). The wide case groups the same rows into 11 row keys while keeping all 48 detail column paths. Logical cells include visible subtotal and total slots and are calculated before windowing.

| Fixture | Source rows | Nonempty detail intersections | Logical grid | Logical cells |
| --- | ---: | ---: | ---: | ---: |
| Small sparse | 16 | 16 of 256 | 19 × 57 | 1,083 |
| Medium sparse | 24 | 24 of 576 | 28 × 84 | 2,352 |
| Large sparse | 48 | 48 of 2,304 | 55 × 165 | 9,075 |
| Wide | 48 | 48 of 528 | 12 × 165 | 1,980 |

Each renderer ran three times per fixture in each browser. The runner loaded a fresh document for each sample. Render time starts when the browser decodes the completed query response and ends at the first frame with the grid laid out. Scroll sampling visits 24 diagonal positions out and back, measuring animation-frame intervals and the largest sampled DOM. The two benchmark builds force the renderer through temporary build output. The regular build also verifies automatic selection of the table at 1,083 cells and the virtual grid at 9,075 cells.

Table entries show the medians of the three samples. Each pair is semantic table / virtual grid. The scroll viewport measured 699 × 400 CSS pixels in Safari and 900 × 400 in Edge.

| Browser | Fixture | First layout (ms) | Peak grid elements | Scroll frame p95 (ms) | Memory change (MiB) |
| --- | --- | ---: | ---: | ---: | ---: |
| Safari 27.2 | Small sparse | 46 / 16 | 2,130 / 369 | 17 / 17 | +5.66 / +14.88 |
| Safari 27.2 | Medium sparse | 50 / 26 | 4,644 / 372 | 17 / 17 | +10.67 / +12.17 |
| Safari 27.2 | Large sparse | 200 / 17 | 18,028 / 372 | 17 / 17 | +42.56 / +10.39 |
| Safari 27.2 | Wide | 58 / 15 | 3,892 / 294 | 17 / 17 | +5.03 / +16.88 |
| Edge 158.0.4370.45 | Small sparse | 16.5 / 6.7 | 2,130 / 398 | 16.7 / 16.7 | +1.80 / +0.90 |
| Edge 158.0.4370.45 | Medium sparse | 32.7 / 7.0 | 4,644 / 401 | 16.7 / 16.7 | +2.82 / +0.96 |
| Edge 158.0.4370.45 | Large sparse | 115.1 / 9.9 | 18,028 / 401 | 16.7 / 16.8 | +7.71 / +1.18 |
| Edge 158.0.4370.45 | Wide | 29.6 / 6.8 | 3,892 / 317 | 16.7 / 16.8 | +2.55 / +0.93 |

Safari memory is the change in resident size of the two Web Content processes launched for the run. The process set stayed fixed within each sample. Resident size includes engine allocations and caches, which accumulated across navigations. Edge memory is the change in live JavaScript heap after explicit collection before and after the sample. The two memory columns measure different things. They show the clearest savings for the largest grid.

The largest virtual grid mounted 45 value cells in Safari and 54 in Edge at first layout. It reached 135 and 150 respectively during scrolling. All samples moved on both axes. The largest virtual scroll reached 29,841 px horizontally and 2,604 px vertically in Safari, and 29,640 px horizontally and 2,604 px vertically in Edge. Frame p95 stayed around one 60 Hz frame once the grid had laid out. Submit-to-decoded-result medians on the largest fixture ranged from 272.6 to 300 ms, including service work, browser polling, and decoding.

Keep the provisional cutoff at **1,400 logical cells**. The smaller 1,083-cell fixture retains the native table and its header associations. The wide and medium fixtures already benefit from windowing, and the 9,075-cell fixture shows a much larger layout and DOM cost for the table. These four cases establish the range around the cutoff.

## Run again

Build the web app and service and configure [local HTTPS](../README.md#launch-over-https-and-sign-in). Enable Safari Remote Automation and trust the fixture certificate in macOS. Edge uses a temporary profile and the fixture certificate’s public-key pin. Use `ROWFRAME_EDGE_APP` if Edge is installed in a different location.

```sh
ROWFRAME_RF37_BENCHMARK=1 \
  MYSQL_BIN=/usr/local/mysql/bin/mysql MYSQLD_BIN=/usr/local/mysql/bin/mysqld \
  bash Database/check-workspace-workflow.sh --browsers
```

Omit `ROWFRAME_RF37_BENCHMARK` for the regular browser and SQL checks. Use `--browser=safari` or `--browser=edge` for a single browser. The benchmark emits one `RF37 benchmark` JSON record per browser, renderer, and fixture, with the three raw samples.
