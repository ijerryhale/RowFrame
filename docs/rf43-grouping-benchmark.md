<!--
  rf43-grouping-benchmark.md
  RowFrame

  Copyright (c) 2026 Jerry Hale.

  This file is part of RowFrame and is licensed under the GNU Affero
  General Public License, version 3 only. See LICENSE for the full text.

  SPDX-License-Identifier: AGPL-3.0-only
-->

# RF43 MySQL grouping benchmark

The service uses one tagged `UNION ALL` statement. Each branch computes a
row and column prefix at its own grain. A bounded transaction is the
comparison strategy. It runs those same aggregates as individual statements
on one connection with `REPEATABLE READ`, `READ ONLY` and an explicit
consistent snapshot. Both paths use the same bound scope, aggregate
expressions, connector, result mapper, and result budgets.

## Method

The fixture runs MySQL Community Server 26.10.0 with InnoDB over loopback TLS.
The recorded run used macOS 27.2.1 on an Apple M3 Pro with 12 CPU cores and
18 GiB of memory, and a Swift 6.4.2 debug build. The disposable table contains
152,099 rows across eight separately filtered samples.

Each timed pivot requests sum, row count, average and distinct count.
The benchmark runs two warmups and seven measured rounds per strategy and
alternates which strategy goes first. Wall time includes connecting over TLS,
executing SQL, closing the connection and constructing the pivot result.
Plan construction and the independent SQL comparisons happen outside the
timed interval.

For each layout, independent SQL aggregates every prefix pair over the same
fixture. The test checks every exact value string, SQL NULL, member identity,
and returned hierarchy path key. The nested sample includes case-distinct
text members and actual NULL dimensions. The sparse sample includes only
30 detail intersections.

## Results

Times are median milliseconds with the observed minimum and maximum in
brackets. Groups and paths include totals. Logical cells include empty
intersections and multiply all row and column paths by four measures.

| Layout | Source rows | Groups | Row × column paths | Logical cells | Transaction SELECTs | Tagged UNION ALL | Bounded transaction |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Single axis | 4,096 | 13 | 13 × 1 | 52 | 2 | 7.10 [7.02–7.22] | 8.18 [8.13–8.31] |
| Nested two axes | 60,000 | 170 | 17 × 10 | 680 | 9 | 410.53 [403.09–417.05] | 412.38 [409.27–428.12] |
| Wide | 48,000 | 324 | 4 × 81 | 1,296 | 4 | 133.90 [130.40–135.05] | 133.61 [132.30–136.73] |
| Sparse nested | 36,000 | 206 | 41 × 46 | 7,544 | 9 | 252.83 [248.58–256.64] | 259.71 [252.93–265.82] |

In the snapshot check, a separate connection changed a row's two detail
members and exact amount, then committed. The tagged UNION was already
inside its SELECT and the transaction had completed its first grouping.
Each returned the full pre-write SQL result, with its original path keys.
The next read returned the full post-write SQL result and new path keys.

Both strategies produced structured failures just past the group and axis
path caps and on a sparse result over the logical cell cap. The transaction
uses the remaining global group allowance plus one for each SELECT. A group
overflow stops collection as soon as the extra group is seen.

| Locked read behavior | Tagged UNION ALL | Bounded transaction |
| --- | ---: | ---: |
| MySQL metadata-lock timeout | 2,011.36 ms | 2,010.73 ms |
| Cancellation to interrupted read and connection close | 8.79 ms | 9.57 ms |

The metadata lock stayed held through both interruptions. Both strategies
completed again after the lock was released. The HTTPS workflow also verified
the production statement deadline and that timed-out reads release their slots.

## Decision

Keep the tagged `UNION ALL` for Run and saved report refresh. It matched the
full SQL reference from one snapshot, used a single aggregate statement,
and had the lower median in three layouts. The wide medians were 0.29 ms
apart with overlapping ranges. The transaction requires multiple SELECTs
and explicit transaction setup and commit. This comparison covers loopback
MySQL with these fixtures. The transaction implementation lives in the
benchmark target.

## Reproduce

Build the HTTP service and web client and configure [local HTTPS](local-development.md#launch-over-https-and-sign-in).
Run the normal disposable workspace workflow with the benchmark enabled.

```sh
ROWFRAME_GROUPING_BENCHMARK=1 \
  MYSQL_BIN=/usr/local/mysql/bin/mysql MYSQLD_BIN=/usr/local/mysql/bin/mysqld \
  bash Database/check-workspace-workflow.sh
```

The workflow prints counts and median, minimum and maximum times in lines
beginning with `Grouping`. It runs the regular HTTPS, permission, SQL and
cancellation checks before the strategy comparison.
