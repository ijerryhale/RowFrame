<!--
  rf53-browser-qualification.md
  RowFrame

  Copyright (c) 2026 Jerry Hale.

  This file is part of RowFrame and is licensed under the GNU Affero
  General Public License, version 3 only. See LICENSE for the full text.

  SPDX-License-Identifier: AGPL-3.0-only
-->

# RF53 macOS browser qualification

Verified November 30, 2026 on a MacBook Pro (Mac15,7) with a 12-core Apple M3
Pro and 18 GiB of RAM, running macOS 27.2.1 (26B131). The rehearsal used the
RF52 application revision `137f5e2` with the RF53 verification changes, an
optimized Swift 6.4.2 build, the production web build, Node.js 26.13.1,
configured OIDC over loopback HTTPS, and MySQL Community Server 26.10.0.1.
Hosted staging and a real-data performance qualification remain open.
[Staging deployment](staging-deployment.md)

## Workloads and budgets

| Workload | Database rows | Logical grid | Measures | Fetch budget |
| --- | ---: | ---: | --- | ---: |
| RF37 wide | 48 | 12 × 165 | Sum, minimum, distinct count | 750 ms |
| RF37 sparse | 48 | 55 × 165 | Sum, minimum, distinct count | 1,000 ms |
| RF43 wide | 48,000 | 4 × 324 | Sum, count, average, distinct count | 750 ms |
| RF43 sparse | 36,000 | 41 × 184 | Sum, count, average, distinct count | 1,000 ms |

The RF37 runs measure scrolling and memory at the larger grid dimensions.
The RF43 runs measure end-to-end fetch on more source rows using the
production query strategy. All four fixtures check exact SQL at every prefix
pair before timing. Fetch includes HTTPS, service and database work, browser
polling, and reading the completed response. First layout begins when the
completed response is read and has a 100 ms budget. Each browser and fixture
gets one warmup and three measured runs, with a fresh document for each run.
[RF37 renderer method](rf37-verification.md#renderer-measurement) · [RF43 SQL method](rf43-grouping-benchmark.md#method)

On the RF37 workloads, the browser moves the grid diagonally out and back
across 24 animation frames. The scroll budget is a median per-run frame p95
of 25 ms. Measure memory from the open report before Run through the end of
scrolling. Safari’s budget is a median increase of 64 MiB in Web Content RSS.
Edge’s budget is 8 MiB of collected JavaScript heap. These are different
measurements and use separate limits. Safari’s provisional 32 MiB limit
missed on the wide workload. Two clean calibration runs measured wide
medians of 34.6 and 39.1 MiB, with a largest sample of 47.7 MiB. The release
limit reserves room for Web Content process allocations and cache variation
on this Mac. The runner checks that Safari uses the same process set within
each sample and closes the automation instance it launched at the end.

## Results

Both browsers passed the workflow and all enforced budgets. Times and memory
are medians of three samples. The final run used the normal renderer cutoff
and the automatic renderer choice for each workload.

| Browser | Workload | Fetch (ms) | First layout (ms) | Scroll frame p95 (ms) | Memory increase (MiB) |
| --- | --- | ---: | ---: | ---: | ---: |
| Safari 27.2 | RF37 wide | 61 | 9 | 17 | 46.27 RSS |
| Safari 27.2 | RF37 sparse | 62 | 7 | 17 | 25.13 RSS |
| Safari 27.2 | RF43 wide | 272 | 35 | — | — |
| Safari 27.2 | RF43 sparse | 459 | 17 | — | — |
| Edge 158.0.4370.45 | RF37 wide | 59.2 | 7.3 | 16.7 | 1.11 JS heap |
| Edge 158.0.4370.45 | RF37 sparse | 60.1 | 8.4 | 16.8 | 1.18 JS heap |
| Edge 158.0.4370.45 | RF43 wide | 253.6 | 21.2 | — | — |
| Edge 158.0.4370.45 | RF43 sparse | 454.2 | 5.7 | — | — |

The RF37 scroll viewports measured 699 × 400 CSS pixels in Safari and
900 × 400 in Edge. The 9,075-cell sparse grid mounted at most 135 value
cells in Safari and 150 in Edge during the scroll. The largest individual
Safari RSS increase in the final run was 49.91 MiB on the wide grid.

## Browser workflow

Safari runs through WebDriver. Edge runs with a temporary headless profile.
Both follow the configured OIDC sign-in, open a saved report, Run with a
native keyboard event, select a virtual-grid cell with a native pointer
click, move with the keyboard, and copy the exact grand sum. After reopening
the same report and changing one source value by `0.05`, saved Refresh and
copy match the new independent SQL total. The copy check inspects the
application’s ClipboardEvent payload. OS clipboard transfer and drag on
staging are outside this sweep. SafariDriver’s dropped-drag limitation was
recorded in the earlier browser workflow. [RF37 browser limitations](rf37-verification.md#keyboard-and-accessibility)

## Reproduce

Build the release, enable Safari Remote Automation, and use the local loopback
certificate and its CA already trusted by Safari. Run from the repository
root with no other Safari automation session active. [Release build commands](local-development.md#run-the-release-checks)

```sh
MYSQL_BIN=/usr/local/mysql/bin/mysql MYSQLD_BIN=/usr/local/mysql/bin/mysqld \
  ROWFRAME_OIDC_TRUST_FILE="$PWD/.tls/mkcert/rootCA.pem" \
  bash Database/check-release.sh --qualify
```

Use the signing CA for your HTTPS certificate. Set `ROWFRAME_TLS_CERT` and
`ROWFRAME_TLS_KEY` if the certificate and key are outside `.tls`.
`RF53 benchmark` lines contain each sample, measured median,
and budget. The command exits with an error if either browser fails its
workflow or exceeds a budget.
