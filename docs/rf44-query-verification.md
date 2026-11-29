<!--
  rf44-query-verification.md
  RowFrame

  Copyright (c) 2026 Jerry Hale.

  This file is part of RowFrame and is licensed under the GNU Affero
  General Public License, version 3 only. See LICENSE for the full text.

  SPDX-License-Identifier: AGPL-3.0-only
-->

# RF44 query and calculation verification

Verified November 29, 2026 on macOS 27.2.1 with MySQL Community Server
26.10.0, Swift 6.4.2 and Node.js 26.13.1. The disposable stack served
RowFrame and both fixture identity issuers over loopback HTTPS.

## Live result checks

- The broad analyst built a nested Order details pivot with a decimal filter,
  exact USD sum and average, distinct customer count, and row count as a
  share of the filtered grand total. Editing the filter marked the displayed
  snapshot stale and kept its original timestamp and values.
- The restricted analyst built a nested Orders pivot with two permitted
  customers in a required member input and an integer filter. The two
  customers share a display label and retain distinct member IDs. Narrowing
  the row grant made the saved refresh unavailable, removed the old grid and
  timestamp, and returned HTTP 404 for the prior query.
- In each browser, both roles ran, saved, reopened, and refreshed the report.
  Each refresh followed a change to the underlying fixture and matched the
  new SQL result. Independent SQL covered all nine row and column prefix
  pairs for each role, including detail, mixed subtotals, both axis totals,
  and the grand total. The check compared the exact API values and path keys,
  the grid's rendered text, and full-grid TSV from the browser's copy handler.

## Workflow coverage

The disposable SQL checks cover typed input and filter binding, approved
composite joins at the base-row grain, NULL and unmatched members, weighted
ratios, all three percent-of-total denominators, exact decimal rounding,
and the difference between empty intersections and NULL aggregates. They
also check query limits, blocked-read cancellation, timeout recovery,
supersession, permission changes, and request-correlated diagnostic redaction.
The browser sweeps cover budget recovery and retain the previous grid only
while its access can be verified.

Run and saved-report refresh use a single tagged `UNION ALL` statement over
one authorized and filtered snapshot. The RF43 benchmark compared that
strategy with bounded statements in a read-only repeatable-read transaction.
Both matched exact SQL during a concurrent write. The RF44 rerun confirmed
the snapshot and interruption checks and reproduced the production choice.
The medians below are in milliseconds. [RF43 benchmark method and results](rf43-grouping-benchmark.md)

| Layout | Tagged UNION ALL | Bounded transaction |
| --- | ---: | ---: |
| Single axis | 7.20 | 8.22 |
| Nested two axes | 413.33 | 421.39 |
| Wide | 133.63 | 135.47 |
| Sparse nested | 254.23 | 261.44 |

The service allows eight concurrent reads, 500 groups, 100 paths per axis,
and 10,000 logical cells including totals, measures, and empty intersections.
MySQL applies a two-second statement limit and metadata-lock wait limit.
RowFrame applies a six-second running pivot deadline. [Calculation rules and query limits](local-development.md#measure-values-and-totals)

## Environments

The desktop pass used Safari 27.2 through WebDriver and Microsoft Edge
158.0.4370.45 with a temporary headless profile. Both exercised native keyboard
input. The Run button and focus-preserving collapse use DOM events in Safari
and native pointer input in Edge. SafariDriver repeatedly missed clicks on
the scrolled form, so native Safari pointer delivery remains unverified.

The service and web builds, 14 Core tests, 37 web tests and 223 OpenAPI
examples passed. Windows and Linux browsers, the Codex in-app browser, hosted
CI, and remote MySQL are deferred for this verification.

## Reproduce

Build the web client and service and set up the local HTTPS certificates.
Enable Safari Remote Automation and trust the fixture certificate in macOS.
Edge pins the fixture certificate's public key. [Local setup](local-development.md#launch-over-https-and-sign-in)

```sh
swift build --package-path Service --force-resolved-versions
npm --prefix Web run build
swift test --package-path Core
npm --prefix Web test
ROWFRAME_GROUPING_BENCHMARK=1 \
  MYSQL_BIN=/usr/local/mysql/bin/mysql MYSQLD_BIN=/usr/local/mysql/bin/mysqld \
  bash Database/check-workspace-workflow.sh --browsers
```

The workflow checks the current OpenAPI examples and generated TypeScript and
compares the served contract with the repository copy. Set `--browser=safari`
or `--browser=edge` to run a single desktop sweep.
