# RowFrame task notes

These notes break the [running plan](_rowframe-plan.md) into RF slices with
acceptance checks.

## Guardrails

- create branches as you need them. When you finish a slice I'll commit
- no assistant `git commit` unless explicitly agreed for the current work
- nothing gets pushed to any Git repository, without explicit consensus first

## RowFrame PostgreSQL support

### Summarized plan

- Run MySQL and PostgreSQL workspaces in the same RowFrame deployment. A
  workspace uses one active reporting connection. Existing profiles default
  to MySQL. Use fresh PostgreSQL databases with synthetic fixtures.
- Keep the pivot and report format shared. Start with the existing MySQL
  report store for both workspace types, then add a fresh PostgreSQL report
  store as a deployment option. Each deployment uses one report store.
- Compare both engines against independent SQL under broad and restricted
  analyst roles. Keep the MySQL release gate and add PostgreSQL and
  mixed-workspace checks.

### Slice groups

| Slices | Section |
| --- | --- |
| RF55–RF57 | 1. Service architecture and backend selection |
| RF58–RF60 | 2. Sign-in, permissions, and connection setup |
| RF61–RF64 | 3. Dataset discovery, source identity, and joins |
| RF65–RF68 | 4. Pivot execution and calculation rules |
| RF69–RF71 | 5. Saved reports and the browser workflow |
| RF72–RF74 | 6. Delivery sequence and acceptance checks |

### 1. Service architecture and backend selection (RF55–RF57)

#### RF55 — Set the PostgreSQL target and record the MySQL baseline

- Run the current MySQL release checks and record the baseline. Confirm the
  first supported PostgreSQL major, the synthetic source and its grain, and
  the local TLS and pilot setup.
- Provision a disposable PostgreSQL server with an approved reporting view.
  Allow local checks to use a supplied PostgreSQL binary path, including
  the tools bundled with Postgres.app.
- Pass when the baseline and the PostgreSQL fixture setup can be repeated
  from documented commands.

#### RF56 — Prove PostgresNIO against the disposable fixture

- Add PostgresNIO to the Swift service and resolve it with the pinned Swift
  and NIO dependencies. Verify typed binds and lossless integer and decimal
  decoding on the fixture.
- Require TLS and verify the configured hostname while using a vetted IP
  address. Exercise bad trust roots, a wrong hostname, and a connection
  deadline covering TCP, TLS, and authentication. Verify that canceling a
  running query stops it on the server.
- Pass when the normal connection and each failure case work through the
  selected driver and a subsequent query succeeds after cancellation.

#### RF57 — Route workspace operations to an engine implementation

- Introduce the engine selection at the workspace connection boundary.
  Adapt the existing MySQL path and the PostgreSQL connector to provide
  shared metadata and typed results to `DatasetBindings`, `DatasetRoutes`,
  and `PivotJobs`. Keep SQL, binds, driver rows, and error mapping local to
  each engine. Keep RowFrameCore driver independent.
- Pass when the service selects the right engine for both workspace types
  and the live MySQL tests pass through the adapted path.

### 2. Sign-in, permissions, and connection setup (RF58–RF60)

#### RF58 — Add the engine to profiles and the connection API

- Add the engine to profiles and approved setup choices. Read existing
  profile files and legacy request bodies as MySQL when the field is
  absent. Retain existing MySQL fixture defaults, environment variables,
  and operator commands.
- Represent the PostgreSQL database and schema separately and default its
  port to 5432. Update OpenAPI, generated TypeScript, and examples.
- Pass when old MySQL requests and explicit requests for both engines work.

#### RF59 — Test and activate PostgreSQL from connection setup

- Add the engine choice and engine-specific defaults to the administrator
  screen. Use the existing administrator and CSRF checks, allowlist the
  engine and endpoint together, and keep credentials and trust material
  behind server-side references.
- Pass when a valid PostgreSQL profile activates only after a successful
  connection and catalog probe. Verify test-only requests, failed TLS, and
  denied endpoints leave the active profile usable. A conflicting save
  cannot overwrite the winning profile.

#### RF60 — Enforce workspace and row access on PostgreSQL

- Provision a least-privilege reporting role and use read-only analytics
  transactions. Bind fixture analysts to explicit workspace memberships,
  field grants, and row policies. Use independent scoped SQL for expected
  results.
- Pass when a nonmember is denied and broad and restricted analysts see
  their permitted rows and fields. Carry those checks into member search,
  profiles, and totals as those operations are enabled.

### 3. Dataset discovery, source identity, and joins (RF61–RF64)

#### RF61 — Discover authorized PostgreSQL tables and views

- Read bounded catalog pages under the reporting role. Map table and view
  names, types, comments, nullability, and column privileges into the
  shared metadata. Intersect database grants with the workspace allowlist.
- Pass when an analyst can find an approved table or ordinary view and
  browse its allowed fields. Exercise denied schemas and columns, quoted
  identifiers, unsupported types, and catalog limits.

#### RF62 — Bind datasets and retained work to their source

- Give PostgreSQL dataset IDs a stable engine and configured-source
  identity. Keep existing MySQL IDs readable. Scope row policies, jobs,
  cursors, caches, and result proofs to the correct engine and source
  revision.
- Pass with matching schema and relation names across engines. Verify the
  IDs resolve separately, old work becomes invalid after a profile change,
  and switching back makes the original source resolvable again.

#### RF63 — Publish curated PostgreSQL datasets

- Let administrators publish approved PostgreSQL sources with labels,
  grain, required inputs, and shared measure definitions. Bind each
  definition to its configured source and recheck access on use.
- Pass when an administrator publishes and an authorized analyst opens a
  curated dataset. Verify required inputs, narrowed grants, and a source
  schema change that invalidates a referenced field.

#### RF64 — Verify composite join paths and prevent fan-out

- Read PostgreSQL primary, foreign, and unique key metadata in key order.
  Treat only valid, applicable unique keys as general join evidence.
  Exclude partial and expression indexes and distinguish included columns
  from key columns. Scope join approvals to the configured source.
- Pass when a reviewed composite join preserves unmatched base rows and
  matches independent SQL. Exercise denied target fields, duplicate
  targets, and the runtime fan-out check.

### 4. Pivot execution and calculation rules (RF65–RF68)

#### RF65 — Run the first scoped PostgreSQL pivot

- Compile a two-axis report with sum and row count. Use authorized,
  schema-qualified identifiers, typed parameters, dataset inputs, filters,
  and row predicates. Assemble the existing sparse response with explicit
  detail and total levels.
- Pass when both analyst roles match independent SQL for detail, axis
  totals, and grand totals, including a real null member and an empty
  result. Keep the MySQL unsigned-ID cases passing.

#### RF66 — Add member search, profiling, and date buckets

- Implement scoped member search, pagination, and bounded field profiles.
  Define ordering and matching for Unicode, duplicate labels, nulls, and
  blanks. Map date, timestamp, and `timestamptz` to calendar and fiscal
  buckets with the configured time zone.
- Pass when both roles see only scoped members and profile estimates.
  Verify cursor pagination and date buckets around daylight-saving
  transitions and fiscal boundaries against fixture expectations.

#### RF67 — Reconcile grouped calculations with independent SQL

- Use tagged `UNION ALL` as the initial implementation for detail,
  subtotals, axis totals, and grand totals. Reuse the scoped source for
  every grouping. Add min, max, average, distinct count, weighted ratios,
  percent of total, and currency rules with exact decimal decoding.
- Pass when independent SQL agrees under both analyst scopes, including
  missing intersections, zero denominators, mixed currencies, and empty
  groups. Keep a consistent snapshot when multiple statements are needed.

#### RF68 — Enforce query limits and cancel running pivots

- Map PostgreSQL statement and lock timeouts and driver errors to existing
  API states. Enforce the service deadline and result budgets. Reset or
  discard canceled connections before reuse. Keep raw results, filter
  values, and credentials out of diagnostics.
- Pass when timeout, cancellation, and result-budget cases yield the
  expected API states. Verify canceled SQL stops on the server and an
  unrelated query succeeds. Reject late results after a source change.

### 5. Saved reports and the browser workflow (RF69–RF71)

#### RF69 — Save and refresh reports in a mixed-engine deployment

- Use the current MySQL report store for a MySQL workspace and a PostgreSQL
  workspace in the same service. Keep the reporting credentials separate
  from the report-store writer.
- Pass when a user can run, save, reopen, and refresh one report in each
  workspace after fixture changes. Compare both reports to independent SQL
  and verify existing MySQL IDs, report ownership, and isolation.

#### RF70 — Add a fresh PostgreSQL report-store option

- Select the store explicitly at startup and keep MySQL as the default.
  Provide a fresh PostgreSQL schema with UUIDs, JSON definitions,
  microsecond revisions, and an owner-scoped index. Preserve report IDs,
  API ETags, and atomic conditional edits.
- Pass on both stores with list, create, reopen, update, rename,
  duplicate, delete, refresh, concurrent edits, and workspace and owner
  isolation. Run both reporting engines against the selected store.

#### RF71 — Verify the shared browser workflow across engines

- Keep the existing dataset browser, builder, grid, and Refresh All
  workflow. Surface the engine where it helps with connection setup or
  diagnosis. Show an unavailable-source state after a profile change.
- Pass when reports reopen with the same fields, filters, and values in
  both workspace types. Verify Refresh All, source revocation, workspace
  switches, and recovery when the original profile is restored.

### 6. Delivery sequence and acceptance checks (RF72–RF74)

#### RF72 — Make both engines live release checks

- Keep the MySQL release gate and its existing report migration checks.
  Add a live PostgreSQL gate and a mixed-workspace smoke test. Share API
  assertions where the contract is the same and use engine-specific
  fixtures and reference SQL.
- Pass when a clean build runs the documented checks and the release gate
  fails if either engine or the mixed-workspace workflow fails.

#### RF73 — Qualify browsers, performance, and staging recovery

- Run Safari and Edge acceptance on macOS against both reporting engines.
  Measure representative wide and sparse reports against agreed budgets.
  Compare PostgreSQL `GROUPING SETS` with tagged `UNION ALL` and use it only
  if benchmarks show a benefit and results match for both roles.
- Pass when staging meets the recorded browser and performance targets.
  Rehearse disabling new PostgreSQL workspace activation and confirm a
  MySQL workspace can still sign in, run, and refresh a saved report.

#### RF74 — Run the PostgreSQL pilot and close acceptance

- Have pilot users connect to the approved source, build and refresh saved
  reports, and confirm results against independent SQL. Record the tested
  revision, engine versions, provisioning steps, and browser results.
- Pass when blocking issues are resolved and the release decision records
  the outcome for both MySQL and PostgreSQL.
