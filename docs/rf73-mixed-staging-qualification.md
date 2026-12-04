# RF73 mixed-engine staging qualification

The rehearsal runs the packaged release with configured OIDC over loopback
HTTPS. One workspace reports from MySQL 26.10.0.1 and the other from
PostgreSQL 19. Both use the MySQL report store. The fixture databases and
credentials are disposable.

## Results from December 3, 2026

The local run used RF72 revision `a4ef7cd` with the RF73 changes on Apple
Silicon with macOS 27.2.1, Swift 6.4.2, Node.js 26.13.1, and Postgres.app
19.0. Safari 27.2 and Edge 158.0.4370.45 passed the workflow and all
recorded budgets on both engines. Values are medians. Memory is Web Content
RSS for Safari and collected JavaScript heap for Edge.

| Engine | Browser | Workload | Fetch (ms) | Layout (ms) | Frame p95 (ms) | Memory (MiB) |
| --- | --- | --- | ---: | ---: | ---: | ---: |
| MySQL | Safari | RF37 wide | 255 | 16 | 17 | 25.89 |
| MySQL | Safari | RF37 sparse | 253 | 13 | 17 | 30.30 |
| MySQL | Safari | RF43 wide | 246 | 41 | — | — |
| MySQL | Safari | RF43 sparse | 446 | 17 | — | — |
| MySQL | Edge | RF37 wide | 245.6 | 7.1 | 16.7 | 1.10 |
| MySQL | Edge | RF37 sparse | 244.5 | 11.5 | 16.8 | 1.18 |
| MySQL | Edge | RF43 wide | 233.8 | 17.4 | — | — |
| MySQL | Edge | RF43 sparse | 429 | 6.4 | — | — |
| PostgreSQL | Safari | RF37 wide | 256 | 16 | 17 | 16.52 |
| PostgreSQL | Safari | RF37 sparse | 251 | 18 | 17 | 31.70 |
| PostgreSQL | Safari | RF43 wide | 240 | 41 | — | — |
| PostgreSQL | Safari | RF43 sparse | 426 | 16 | — | — |
| PostgreSQL | Edge | RF37 wide | 228.6 | 10.7 | 16.8 | 1.12 |
| PostgreSQL | Edge | RF37 sparse | 229 | 11.2 | 16.8 | 1.20 |
| PostgreSQL | Edge | RF43 wide | 219.4 | 17.7 | — | — |
| PostgreSQL | Edge | RF43 sparse | 407.4 | 5.2 | — | — |

## Browser method and budgets

The mixed run uses the four wide and sparse workloads and the same budgets
as RF53. The small fixtures exercise scroll and memory. The larger fixtures
use 48,000 wide and 36,000 sparse source rows. Before timing, each engine's
published API results are compared with independent SQL at every row and
column prefix. Safari and Edge each get one warmup and three measured runs.
Native keyboard and pointer events exercise navigation and exact copy. After
a source value changes by `0.05`, the saved report is reopened and refreshed
against the new SQL total. [RF53 workload dimensions and budgets](rf53-browser-qualification.md#workloads-and-budgets)

## PostgreSQL grouping strategy

The comparison uses the reporting database role with unrestricted rows and
with the same customer restriction as the fixture restricted analyst (`124`
and `141`). For each scope it checks wide, sparse, empty, and nullable
case-sensitive input. Bidirectional `EXCEPT ALL` compares the tagged levels,
member keys and labels, exact sums and non-null counts used for means, row
counts, and distinct customer counts. The timing runs alternate order and
report medians from five samples after one warmup, using PostgreSQL execution
time. [PostgreSQL grouping sets and empty groups](https://www.postgresql.org/docs/19/queries-table-expressions.html#QUERIES-GROUPING-SETS)

| Row scope | Shape | Tagged `UNION ALL` (ms) | `GROUPING SETS` (ms) |
| --- | --- | ---: | ---: |
| Broad | Wide | 113.429 | 42.076 |
| Broad | Sparse | 277.710 | 71.381 |
| Restricted | Wide | 3.403 | 3.283 |
| Restricted | Sparse | 2.785 | 2.761 |

Both plans produced identical groups in all eight scope and workload
combinations. `GROUPING SETS` sped up both broad workloads. The restricted
difference was at most 0.12 ms and samples overlapped. With all browser
budgets met and the candidate only benchmarked on these query shapes, RF73
keeps tagged `UNION ALL` in production.

## Pause and resume PostgreSQL activation

Restart RowFrame with `ROWFRAME_POSTGRES_ACTIVATION_ENABLED=0` to pause
PostgreSQL profile tests and saves. The operator can still manage MySQL
connections. Active PostgreSQL profiles can still serve queries while their
configuration and grants are available. Restart with the variable unset or
set to `1` to resume activation.

The rehearsal activates PostgreSQL, saves a MySQL report, and restarts with
the pause setting. It verifies that both workspaces refuse PostgreSQL profile
tests and saves, that the existing PostgreSQL profile still runs a pivot,
and that a fresh MySQL sign-in can run a pivot and reopen and refresh the same
saved report. It then restarts with activation enabled and probes the
PostgreSQL profile over verified TLS.

## Reproduce

Build the optimized service and web bundle. Enable Safari Remote Automation
and point the gate at the loopback certificate and CA trusted by Safari.
[Release build commands](local-development.md#run-the-release-checks) · [Apple WebDriver setup](https://developer.apple.com/documentation/safari-developer-tools/macos-enabling-webdriver)

```sh
MYSQL_BIN=/usr/local/mysql/bin/mysql MYSQLD_BIN=/usr/local/mysql/bin/mysqld \
  POSTGRES_BIN_DIR=/Applications/Postgres.app/Contents/Versions/19/bin \
  ROWFRAME_OIDC_TRUST_FILE="$PWD/.tls/mkcert/rootCA.pem" \
  bash Database/check-release.sh --qualify-mixed
```

`ROWFRAME_TLS_CERT` and `ROWFRAME_TLS_KEY` default to the files in `.tls`.
Use the signing CA for your HTTPS certificate.
Use `ROWFRAME_RF15_MYSQL_PORT` and `ROWFRAME_TEST_POSTGRES_PORT` to select
unused fixture ports. To run the SQL comparison by itself, run
`bash Database/check-postgres-fixture.sh --grouping-benchmark` with
`POSTGRES_BIN_DIR` set to the PostgreSQL 19 tools.
