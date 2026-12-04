# RF74 PostgreSQL pilot and release acceptance

## Tested build

The December 4, 2026 run used the local worktree based on `b3cf3d2` with
the worktree changes present, including the setup and uninstall scripts.
The optimized service was rebuilt from that worktree. Its binary had SHA-256
`7a85a75442832d82ec93a2d7dbdf2cdfbf399980961747abd4f47fa63993b6a3`.

The host was Apple Silicon on macOS 27.2.1 (`26B131`) with Swift 6.4.2
and Node.js 26.13.1. The database servers were MySQL Community Server
26.10.0.1 and PostgreSQL 19.0, both installed through Homebrew. Safari 27.2
and Microsoft Edge 158.0.4370.45 ran the browser checks.

## Provisioning

The local quickstarts provision private loopback databases with sample data,
verified database TLS, and separate credentials for reading sources and
saving reports. `bash setup-local.sh mixed` puts MySQL reporting in
Development and PostgreSQL reporting in Test with a shared MySQL report store.
`bash setup-local.sh postgres` uses PostgreSQL for the report store as well.
Fresh provisioning, uninstall, and reprovisioning passed with both databases
in a disposable checkout. Host trust removal was simulated for that reset.
[MySQL quickstart](../RowFrameMySQLSetup.md) · [PostgreSQL quickstart](../RowFramePosgreSQLSetup.md)

The release commands provision their own databases. With the optimized build
and web assets ready, set `POSTGRES_BIN_DIR` to `$(brew --prefix postgresql@19)/bin`
and run the release checks. The browser rehearsal uses the configured staging
OIDC fixture, a packaged service, and a loopback HTTPS certificate. Set
`ROWFRAME_TLS_CERT`, `ROWFRAME_TLS_KEY`, and `ROWFRAME_OIDC_TRUST_FILE` to the
certificate, key, and signing CA, and enable Safari Remote Automation before
running the browser command. [Release build and checks](local-development.md#run-the-release-checks) · [Mixed-engine rehearsal](rf73-mixed-staging-qualification.md#reproduce)

```sh
bash Database/check-release.sh
bash Database/check-release.sh --pilot-sql
bash Database/check-release.sh --qualify-mixed
```

## Release gate and SQL evidence

The release gate passed the MySQL workspace workflow and report schema
migrations, all 18 PostgreSQL integration tests, and the optimized HTTPS
smoke test. The smoke test saved and refreshed both workspaces in a
PostgreSQL report store and compared the refreshed values with live SQL.
The driver workflow also exercised saved reports with a MySQL store.

| Reconciliation | Initial | After the fixture edit |
| --- | ---: | ---: |
| MySQL scoped sales report, sum in USD | 44,547.57 | 44,677.52 |
| MySQL restricted report, units | 257 | 258 |

The MySQL pilot SQL rehearsal also matched every tested grouping prefix and
rejected mixed currencies on Run and saved Refresh. The PostgreSQL approved
view returned five rows totaling 734.35 over verified TLS. The restricted SQL
scope for customers 124 and 141 had four rows totaling 675.35. The database
fixture check denied plaintext connections, base-table reads, view writes,
and object creation to the reporting account.
[MySQL reference reports](rf52-pilot-sql-reconciliation.md#reports-and-expected-results) · [PostgreSQL fixture and driver checks](local-development.md#run-the-postgresql-fixture-check)

The API validated 243 examples, all 41 web tests passed, and all 14 Swift core
tests passed. The core tests required a fresh scratch directory after the
existing cached test bundle failed to load.

## Browser qualification

The packaged staging build passed configured OIDC sign-in, grid navigation,
exact copy, reopening, and saved refresh on both database engines in both
browsers. All 16 workload and browser combinations met their corresponding
budgets. The table shows the highest median for each metric across that
engine and browser's workloads. Frame time and memory apply to the scrolling
workloads. [Workloads and budgets](rf53-browser-qualification.md#workloads-and-budgets)

| Engine | Browser | Fetch (ms) | Layout (ms) | Frame p95 (ms) | Memory (MiB) |
| --- | --- | ---: | ---: | ---: | ---: |
| MySQL | Safari | 445 | 43 | 17 | 30.75 |
| MySQL | Edge | 429.4 | 17.4 | 16.8 | 1.17 |
| PostgreSQL | Safari | 425 | 42 | 18 | 25.95 |
| PostgreSQL | Edge | 408.2 | 17 | 16.7 | 1.19 |

Pausing new PostgreSQL activations preserved the active PostgreSQL profile
and MySQL sign-in, Run, and saved refresh. The PostgreSQL grouping
comparison matched independent SQL in both row scopes.

The separate mixed-workspace UI checks passed in Safari and Edge. Each
browser activated the PostgreSQL connection from Test, built and saved two
reports per workspace, reopened them, and matched **Refresh All** against
independent SQL after edits to both sources. The checks also verified
workspace isolation, cleared results after a read grant was revoked, and
restored report access when the grant returned.
[Mixed-workspace browser checks](local-development.md#run-the-postgresql-fixture-check)

## Release decision

| Engine | Local technical acceptance | Maintainer verification |
| --- | --- | --- |
| MySQL | Pass. Worked as a reporting engine and as the shared report store. Schema migration and SQL reconciliation passed. | Pass. The maintainer confirmed that MySQL had already been working in regular use. |
| PostgreSQL | Pass. Worked as a reporting engine and as the shared report store. SQL, access control, and browser checks passed. | Pass. The maintainer reported completing the full PostgreSQL install and test on December 4, 2026. |

The SQL and browser evidence above comes from automated runs on the synthetic
fixtures. RF74 local acceptance is complete for both engines. The maintainer
approved publishing to the public repository. The next round of feedback will
come from users who follow the install guides on their own and report any
issues they encounter.
