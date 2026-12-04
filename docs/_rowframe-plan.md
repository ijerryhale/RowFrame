# RowFrame running plan

PostgreSQL support extends the original browser-first MySQL plan. The RF
ranges identify the delivery slices for each section. Each plan records
the goals and decisions from when it was written. The task notes give the
scope and acceptance checks for each PostgreSQL slice. [Task notes](_rowframe-task-notes.md)

## PostgreSQL support

### Product goal

Add PostgreSQL alongside MySQL in the same RowFrame deployment. An
administrator can configure a PostgreSQL workspace, and an analyst can
discover an approved table or view, build a pivot, save it, and refresh it
in the existing browser workflow. A workspace has one active reporting
connection. Different workspaces can use different engines at the same
time. MySQL remains the default for existing installations. Start with
fresh PostgreSQL fixtures and a fresh report store when selected.

### Delivery slices

| Slices | Section |
| --- | --- |
| RF55–RF57 | Service architecture and backend selection |
| RF58–RF60 | Sign-in, permissions, and connection setup |
| RF61–RF64 | Dataset discovery, source identity, and joins |
| RF65–RF68 | Pivot execution and calculation rules |
| RF69–RF71 | Saved reports and the browser workflow |
| RF72–RF74 | Delivery sequence and acceptance checks |

### 1. Service architecture and backend selection

- Keep the pivot definition, validation, result shape, and report
  format shared. Keep RowFrameCore independent of both drivers. Keep
  the existing MySQL SQL and driver path as the compatibility baseline.
- Put engine selection at the workspace connection boundary. Add a
  PostgreSQL implementation for connection testing, catalog access, and
  query execution. Have `DatasetBindings`, `DatasetRoutes`, and `PivotJobs`
  consume shared dataset metadata and typed results. Keep driver rows,
  bound values, identifier quoting, and SQLSTATE mapping in each
  implementation. Extract shared planning and result assembly as the
  second implementation needs them.
- Add PostgresNIO to `Service/Package.swift` and resolve it with the
  service's pinned Swift and NIO dependencies. Prove that it supports
  required TLS, typed parameters, exact numeric decoding, connection
  deadlines, and server-side cancellation before wiring it into routes.

### 2. Sign-in, permissions, and connection setup

- Add an engine field to the workspace profile, approved setup choices,
  and connection setup UI. Treat an absent engine as MySQL when reading
  existing profiles and legacy API requests. Preserve current MySQL
  environment variables, fixture defaults, and operator commands. Keep
  the connection routes and publish the schema changes in OpenAPI.
  Regenerate browser transport types and check old and new examples.
- Model the database used to connect separately from the PostgreSQL
  schema containing a table or view. Default the PostgreSQL port to
  5432. Use schema-qualified names from authorized metadata. Preserve
  the administrator grant, CSRF checks, approved host and port policy,
  server-side secret and trust references, and atomic test-before-save
  flow. Include the engine in the approved selection lookup.
- Require TLS and validate the certificate for the configured hostname
  even when the connection uses a vetted IP address. Prove this with a
  bad-CA case, a wrong-hostname case, and a connection deadline that
  covers negotiation and authentication. Establish PostgreSQL fixtures
  with a least-privilege reporting role and separate write credentials
  when using PostgreSQL for report storage. Use read-only transactions
  for analytics and enforce RowFrame's row and field rules on all
  reads, including member search, profiles, and totals.

### 3. Dataset discovery, source identity, and joins

- Discover authorized PostgreSQL tables and ordinary views in approved
  schemas using the reporting role. Read column types, nullability,
  comments, and privileges. Intersect database grants with the RowFrame
  allowlist, including schema usage and any column-level read grants.
  Keep metadata reads bounded and exclude system schemas. Map supported
  types into the existing field and measure model and handle unfamiliar
  types explicitly.
- Keep existing MySQL dataset IDs and saved report definitions readable.
  Give PostgreSQL discovered and curated datasets IDs that distinguish
  the engine and configured source, even when both engines expose the
  same schema and relation names. Scope published definitions, approved
  joins, and row policies to the correct source. Carry engine and source
  revision into job, cursor, and cache validity. After a profile change,
  reject stale work and give reports for the previous source an explicit
  unavailable-source state. Test switching back to that source.
- Read primary keys, foreign keys, and unique indexes from PostgreSQL
  metadata. Preserve composite key order and count only actual index
  keys when evaluating uniqueness. Exclude partial, expression, and
  invalid indexes as general join evidence. Keep the existing join
  review and runtime fan-out check. Verify that left joins keep unmatched
  base rows and that a target column denied by policy stays inaccessible.

### 4. Pivot execution and calculation rules

- Translate the SQL for comparisons, typed PostgreSQL parameters,
  member search and pagination, field profiling, joins, and date buckets.
  Test signed integers and exact numeric text, decimal scale, Unicode
  matching and sort order, duplicate labels, nulls, and blank strings.
  Keep MySQL unsigned identifiers on the existing path. Define how
  PostgreSQL date, timestamp, and `timestamptz` map to RowFrame calendar
  and fiscal buckets, including daylight-saving boundaries.
- Carry forward tagged `UNION ALL` as the reference implementation for
  detail, subtotals, axis totals, and grand totals. Apply dataset inputs,
  row scope, and filters once to the shared source for every grouping.
  Keep explicit grouping levels so a null member is distinguishable
  from a subtotal. Evaluate `GROUPING SETS` against the reference after
  correctness passes. Change the query strategy only when representative
  benchmarks show a benefit and results match under both analyst roles.
- Verify sum, row count, min, max, average, distinct count, ratios,
  and percent-of-total against independent SQL. Preserve exact decimal
  results, the zero-denominator rules, missing intersections, currency
  scope, and empty-group semantics. Use a consistent snapshot when a
  result needs more than one database statement.
- Apply PostgreSQL statement and lock timeouts on the read connection
  and retain service deadlines and result budgets. Verify how the
  selected driver cancels a live statement. After cancellation or a
  timeout, reset or discard the connection before reuse. Confirm that
  the statement stops on the server and unrelated work continues. Map
  PostgreSQL errors to existing API states and preserve redaction in
  logs and diagnostics.

### 5. Saved reports and the browser workflow

- Keep the report store independent of the workspace's analytics
  engine. First prove PostgreSQL pivots can use the existing MySQL
  report store, so MySQL and PostgreSQL workspace reports can coexist
  in one deployment. Keep the existing MySQL store as the default.
- Add a PostgreSQL report store as a deployment-level option for new
  installations. Introduce the store interface at `ReportRoutes`. Provide
  a fresh `saved_reports` schema with UUID identifiers, JSON definitions,
  a microsecond-resolution revision timestamp, and owner-scoped indexes.
  Keep report IDs and ETags in their current API form. Preserve owner
  and workspace isolation, atomic conditional writes, and the existing
  stale-edit behavior for update, rename, duplicate, and delete. Select
  the store explicitly at startup and use that store for all workspaces.
- Keep the dataset browser, report builder, pivot grid, and Refresh All
  workflow shared across engines. Add engine and schema labels where
  they help an administrator set up a connection or diagnose an error.
  Check that MySQL reports still open with their existing IDs and that
  PostgreSQL reports reopen with the same fields, values, and filters.

### 6. Delivery sequence and acceptance checks

1. Prove the driver and MySQL baseline. Run the current release checks
   before changing routing. Start a disposable PostgreSQL server with
   TLS and an approved reporting view. Verify hostname and CA checks,
   exact values from bound queries, timeout handling, and cancellation.
   Record the supported PostgreSQL major for the first release.
2. Ship the first mixed-engine workflow in development. Configure one
   MySQL workspace and one PostgreSQL workspace in the same service.
   Sign in, run a two-axis pivot with sum and row count in each, save
   both reports, and refresh each after a fixture change. Compare their
   values to independent SQL. Use matching schema and relation names
   to prove IDs, cached results, and source permissions stay isolated.
3. Complete analytics parity. Port discovery, curation, member search,
   profiling, joins, date buckets, and calculations. Reuse API-level
   assertions from `Database/check-*.mjs` and give each engine its own
   fixtures and reference SQL where needed. Check exact values and
   totals under two analyst scopes, including denied columns, duplicate
   labels, composite joins, fan-out, nulls, currency, and time zones.
4. Qualify report storage and failure paths. Run report lifecycle and
   concurrent-edit checks with each store. In the same deployment, run
   both analytics engines against the selected store. Verify profile
   activation failure, profile changes during running pivots, revocation,
   cancellation, unavailable sources, and stale jobs and cursors.
5. Gate release and pilot. Keep the MySQL live release check and add a
   PostgreSQL live check plus a mixed-workspace smoke test. Run the
   existing browser qualification workflow against both reporting
   engines. Document provisioning, supported topology, and how to
   disable new PostgreSQL workspace activation if pilot issues arise.
   Rehearse that procedure in staging with the MySQL release flow intact.

### Decisions to confirm before implementation

Use one active reporting connection per workspace and one report store per
deployment as the starting topology. Confirm the first PostgreSQL major,
the pilot dataset and its expected measures, and the initial hosting and
TLS setup. A first browser pilot can use the current MySQL report store.
The release plan also covers PostgreSQL as a fresh report store. Budget
roughly 4 to 6 engineering weeks for both engines with the current feature
coverage. Revisit the estimate after the driver and mixed-workspace checks.

### Reference material

- Workspace profiles and connection setup
  - [Workspace connection profiles](../Service/Sources/RowFrameService/Database/WorkspaceConnectionProfiles.swift)
  - [Workspace connection setup](../Service/Sources/RowFrameService/Database/WorkspaceConnectionSetup.swift)
  - [OpenAPI contract](../Service/Sources/RowFrameService/Resources/openapi.yaml)
  - [Browser connection setup](../Web/src/ConnectionSetup.tsx)
- Dataset discovery, source IDs, and query planning
  - [Dataset bindings](../Service/Sources/RowFrameService/DatasetBindings.swift)
  - [Discovered datasets](../Service/Sources/RowFrameService/DiscoveredDatasets.swift)
  - [MySQL catalog discovery](../Service/Sources/RowFrameService/Database/MySQLCatalogDiscovery.swift)
  - [MySQL pivot planning](../Service/Sources/RowFrameService/Database/MySQLPivotPlan.swift)
  - [MySQL fixture database](../Service/Sources/RowFrameService/Database/MySQLFixtureDatabase.swift)
- Saved reports and verification
  - [Report routes](../Service/Sources/RowFrameService/Reports/ReportRoutes.swift)
  - [MySQL report store](../Service/Sources/RowFrameService/Database/MySQLReportStore.swift)
  - [MySQL report-store schema](../Database/report-store.sql)
  - [Workspace workflow checks](../Database/check-workspace-workflow.sh)
  - [Release checks](../Database/check-release.sh)
  - [Query verification](rf44-query-verification.md)
- PostgreSQL driver, catalog, timeouts, date functions, and grouping
  - [PostgresNIO](https://github.com/vapor/postgres-nio)
  - [Index catalog](https://www.postgresql.org/docs/current/catalog-pg-index.html)
  - [Constraint catalog](https://www.postgresql.org/docs/current/catalog-pg-constraint.html)
  - [Client defaults and timeouts](https://www.postgresql.org/docs/current/runtime-config-client.html)
  - [Date and time functions](https://www.postgresql.org/docs/current/functions-datetime.html)
  - [Grouping sets](https://www.postgresql.org/docs/current/queries-table-expressions.html#QUERIES-GROUPING-SETS)

## Original RowFrame plan

### Product goal

Build a browser client and standalone pivot analysis service that takes a user
from sign-in to a saved, refreshable report over MySQL. A user should be
able to sign in and work with reports in a supported browser. Develop against
synthetic data and a local MySQL instance.

### Implemented slices

| Slices | Section |
| --- | --- |
| RF0–RF7 | Web-first architecture |
| RF8–RF15 | Sign-in, permissions, and connection setup |
| RF16–RF25 | Dataset discovery and measure definitions |
| RF26–RF37 | Browser screens and report workflow |
| RF38–RF44 | Query and calculation rules |
| RF45–RF53 | Delivery sequence and acceptance checks |

### 1. Web-first architecture

Ship the web client first. Target current desktop browsers on macOS and Linux. Keep the API and report format reusable for other
clients. A native SwiftUI app is a future product decision.

- TypeScript and React browser client. Use strict TypeScript for report
  drafts, field placement, filters, grid state, and API types. Implement
  the UI in React with HTML and CSS. Start with a client-side build and
  serve the static assets alongside the API under one HTTPS origin.
- Swift core package. Own dataset and field IDs, typed filter and input
  models, measure definitions, pivot specs, and semantic validation.
  Keep this Swift Package independent of HTTP, UI, and the MySQL driver
  so its tests run on macOS and Linux.
- Swift query service. Use Vapor to expose a versioned JSON API for
  datasets, member search, query execution and cancellation, and saved
  reports. The service owns identity, authorization, SQL planning,
  query limits, and connections. Start with MySQLKit over MySQLNIO.
  Check TLS, decimal decoding, and cancellation in the first milestone.
  Keep dialect and connector capabilities at this boundary for future
  database engines.

Publish a versioned API schema with typed pivot requests and results. Derive
the TypeScript transport types from it, and check sample payloads against
the schema in CI. The pivot specification uses stable dataset, field, and
measure IDs, ordered axes, and typed filters and inputs. Member filters
carry IDs so repeated labels remain distinct. Encode exact decimals and
database IDs as strings when needed to preserve precision. The Swift service
validates and executes read-only queries against approved datasets with a
separate identity for writes to the report store.

### 2. Sign-in, permissions, and connection setup

- Offer a signed-out screen with workspace selection, Sign In, and
  actionable errors. Redirect to the workspace identity provider using
  OpenID Connect authorization code flow with PKCE. Let the provider
  handle MFA. The Swift service validates the callback and keeps identity
  provider tokens server-side. Issue an opaque session cookie scoped to
  the app origin's host with `Secure`, `HttpOnly`, and `SameSite=Lax`. Protect
  state-changing requests with CSRF validation.
- Handle canceled sign-in, expiry, reauthentication, workspace switching,
  and sign-out. Invalidate the server session on sign-out. Keep an unsaved
  draft through same-account reauthentication. Clear active results and
  cancel in-flight work when the account or workspace changes.
- Have the service enforce dataset, field, report, and any row-level
  permissions for every operation, including member search and refresh.
  Apply the same row scope to values and totals. Scope caches to the
  effective permissions. Start with two test roles that see different
  data. In RF12, compare Region by Channel detail, totals for each Region
  and each Channel, and the grand total for sum and row count against SQL
  for both roles, including after saved-report refresh.
- Give administrators a setup screen for a named MySQL connection, host,
  port, database, TLS trust settings, test connection, and allowed
  schemas or views. Keep database credentials in server-side secret
  storage. Use verified TLS and least-privilege reporting accounts.
  Identify development, test, and production workspaces in the UI.
  Workspace setup establishes the connection and eligible sources.
  Role and row policies determine what each analyst can access. An
  analyst can build a pivot directly from an authorized table or view
  without per-source review or publication.

### 3. Dataset discovery and measure definitions

- Start with a fixture table or view with a documented row grain, such as
  one row per order line. Use dataset definitions with stable field and
  measure IDs, names, types, formats, placements, and typed inputs.
- Add MySQL catalog discovery for visible tables, views, columns, primary
  and foreign keys, and unique indexes. Let analysts select an authorized
  table or view in the dataset browser and build a pivot immediately. Use
  discovered column types to suggest dimensions and measures, with an
  analyst override within supported type and placement rules. Offer row
  count even when the source has no numeric fact column. Use stable IDs
  so a pivot from a discovered source can be saved, reopened, and
  refreshed under current permissions.
- Let teams optionally publish shared dataset definitions for curated
  labels, reusable measures, documented grain, and business rules such as
  required inputs. Keep workspace source and row access rules in force
  for pivots using either kind of definition.
- Add bounded, on-demand profiling to rank fields and estimate likely
  grid width. Treat sampled distinct counts as estimates. Use searchable
  member filters for large fields.
- Add joins after the single-dataset path works. Start with verified
  many-to-one or one-to-one paths from the selected base, using full
  composite keys and schema-qualified names. Preserve unmatched base
  rows with a left join where the dataset calls for it. Review inferred
  joins before use. Define both the grain and allowed join paths for
  each measure so a parent amount cannot repeat across child rows.
- Give each measure a declared aggregation, unit, format, and valid
  rollups. Start with sum and row count. Add min, max, average, distinct
  count, and weighted ratios with explicit total rules. Provide calendar
  and fiscal date buckets with a configured time zone and calendar.

### 4. Browser screens and report workflow

- Dataset browser. List authorized datasets grouped by workspace or
  schema. Show a description and the grain. Provide search and a way
  back to the browser from a report.
- Report builder. Show searchable dimensions and measures beside Rows,
  Columns, Values, and Filters. Support drag and drop, keyboard actions,
  moving, reordering, and removing fields. Support multiple measures and
  display the measure labels on either axis. Allow swapping the axes in
  one action. Validate placements and identify which field needs attention.
- Inputs and filters. Show required and optional dataset inputs with
  typed text, date, single-member, multi-member, and range controls.
  Support filters on axis fields and background filters on fields that
  are absent from the grid. Search authorized members by ID or label.
  Support individual selections, between, comparisons, and null/blank
  selection. Provide Apply, Clear, and Cancel, with visible active filters.
- Results. Show the pivot with frozen row labels and column headings,
  horizontal and vertical scrolling, nested headers, and expand/collapse
  for grouped levels. Build both axis hierarchies in React from shared
  path prefixes, using member IDs for identity and labels for display.
  Support sorting by label or measure, per-level subtotals, row and column
  totals, a grand total, repeated labels, and ID, label, or both. Apply
  decimal, currency, percentage, and date formats. Offer Exclude Zeros as
  a display setting that hides all-zero detail rows or columns while
  retaining totals over the filtered dataset. Distinguish missing
  intersections, null measures, and numeric zero. Start with a semantic
  HTML table and sticky headers for bounded results. Support keyboard
  navigation, screen readers, and copying selected cells. If benchmarks
  justify virtualization, use visible hierarchy nodes and test focus,
  scrolling, and header announcements together. Evaluate TanStack Virtual.
- Saved reports. Provide New, Open, Save, Duplicate, Rename, and Delete.
  Save ordered field and measure IDs, typed filters and inputs, per-level
  sort and subtotal options, total visibility, display options, and a
  format version. Keep existing reports readable when adding settings.
  Show a readable report definition and last successful refresh time.
  Support Refresh and Refresh All for open reports with per-report status.
  Check permissions and field availability on open. Help the user repair
  a renamed or removed field before rerun.
- Run states. Show when the definition has changed since the displayed
  result. Provide Run, Cancel, Retry, and clear states for no results,
  invalid inputs, denied access, timeouts, and disconnected workspaces.
  Retain the last successful result on a failed refresh for the same
  authorized report, labeled with its timestamp.

### 5. Query and calculation rules

Validate each pivot against the authorized catalog and compile it into
read-only SQL. Resolve and quote identifiers from the catalog, bind filter
values, and restrict functions and operators to supported choices. Use
the same dataset inputs, filters, and row permissions for every grouping
level of a pivot, including on saved-report refresh. Use decimal types for
money and document null and empty-group semantics for every measure.

MySQL returns flat grouped records. Plan the exact combinations of row and
column grouping levels needed for detail, subtotals, axis totals, the grand
total, and calculations. A MySQL `ROLLUP` over Region and Channel produces
Region totals. Channel totals across all Regions require an additional
grouping. Use a tagged `UNION ALL` or bounded aggregate queries on one
consistent snapshot when the required levels call for it. Benchmark the
alternatives against representative pivots. Carry explicit row and column
grouping levels so a real null member remains distinct from a rolled-up
level.

Vapor converts the grouped records into typed sparse cells referenced by
row path, column path, and measure. It owns aggregate and derived values,
including those used for sorting. Compute distinct counts at the requested
grain from the scoped source rows. Compute averages at that grain or merge
sum and non-null count before dividing. For ratios and percent-of-total
views, define the numerator and denominator, their grouping levels, and
the zero-denominator behavior. React builds headers and renders present
cells and visible gaps from the sparse result.

Bound execution time, returned groups, row and column paths, and the
logical cell count including measures and totals. Label previews and any
partial results clearly. For a result above budget, offer filters, coarser
date buckets, or moving a wide field to rows. If a report supports an Other
bucket, aggregate the remaining scoped source rows at the requested grain.
Cancellation should stop service work within the connector's capabilities,
with a server-side timeout as a backstop. Reject late results from
superseded requests. Record timings, row counts, and request IDs in
diagnostics. Keep secrets, filter values, and result rows out of logs.

### 6. Delivery sequence and acceptance checks

1. Prove the full path. Set up the Swift package, Vapor service, React
   client, synthetic MySQL dataset, and development identity provider.
   Sign in through the browser, choose the dataset, place one row field, one
   column field, and two measures, and run the pivot. Save it, reopen it,
   and refresh after a fixture change. Match the result to hand-checked SQL.
2. Add ad hoc discovery. Verify that an analyst can select an authorized
   table or view, configure measures, and run, save, reopen, and refresh
   a pivot without a published definition. Add date buckets and verified
   joins. Use fixtures with order/line fan-out, composite keys, and
   missing parents. Validate known totals for values, averages, ratios,
   and distinct counts, including duplicate labels, nulls, and
   multi-currency data.
3. Prepare for release. Test session expiry, revocation, account switching,
   access isolation, cancellation, timeouts, stale results, schema changes,
   and saved-report upgrades. Benchmark fetch time, grid scrolling, and
   browser memory with representative wide and sparse pivots. Deploy the
   Swift service and browser assets to staging behind HTTPS. Verify session
   behavior, database connectivity, and report store migrations. Document
   workspace setup and pilot with target users.

### Decisions to confirm before implementation

Confirm the supported browsers, hosting environment, workspace identity
provider, MySQL version, and the first real dataset and its measure rules.
Use local fixtures to begin while those are being settled. Ask whether any
legacy saved report definitions need one-time import and validate the need
against real examples before adding a migration tool. Establish performance
budgets on the target hardware with representative reports.

### Reference material

Legacy behavior was inventoried from the Cocoa source, XIBs, and the VBA
inside the bundled add-in. The old service implementation was unavailable
for review. The supplied `Database Schema to Pivot Table Mapping.txt` informed
the schema discovery proposal.

- Dataset discovery and field metadata. `NewExcelAddinUI/CubesViewController.m`
  and `NewExcelAddinUI/MemberOutLineViewController.m`.
- Parameters, filters, fetch, and refresh. `NewExcelAddinUI/AppDelegate.m`,
  `ParameterViewController.m`, `QueryFilterController.m`, and `QueryViewController.m`.
- Pivot creation, edit, refresh-all, definition, and axis swap.
  `NewExcelAddinUI/Resources/DataBrowser.xlam`, VBA Module1.
- [TypeScript and React](https://react.dev/learn/typescript)
- [Browser grid virtualization](https://tanstack.com/virtual/latest/docs/introduction)
- Web sign-in
  - [OAuth 2.0 security best practices](https://www.rfc-editor.org/rfc/rfc9700.html)
  - [Set-Cookie header](https://developer.mozilla.org/en-US/docs/Web/HTTP/Reference/Headers/Set-Cookie)
- MySQL driver and catalog
  - [MySQLKit](https://github.com/vapor/mysql-kit)
  - [Key column usage](https://dev.mysql.com/doc/refman/8.4/en/information-schema-key-column-usage-table.html)
  - [Index statistics](https://dev.mysql.com/doc/refman/8.4/en/information-schema-statistics-table.html)
- MySQL totals and TLS
  - [GROUP BY modifiers](https://dev.mysql.com/doc/refman/8.4/en/group-by-modifiers.html)
  - [Encrypted connections](https://dev.mysql.com/doc/refman/8.4/en/using-encrypted-connections.html)
