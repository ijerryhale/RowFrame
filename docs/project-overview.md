<!--
  project-overview.md
  RowFrame

  Copyright (c) 2026 Jerry Hale.

  This file is part of RowFrame and is licensed under the GNU Affero
  General Public License, version 3 only. See LICENSE for the full text.

  SPDX-License-Identifier: AGPL-3.0-only
-->

# RowFrame project overview

RowFrame is a browser-based pivot analysis app for MySQL and PostgreSQL. It grew
out of a Mac workflow where an analyst chose a dataset and assembled a pivot for
Excel. RowFrame carries that workflow from sign-in through dataset selection,
analysis, and saved refresh in one browser session. Both engines have local
fixtures with synthetic wholesale data. [MySQL quickstart](../RowFrameMySQLSetup.md) ·
[PostgreSQL quickstart](../RowFramePosgreSQLSetup.md)

Jerry Hale built RowFrame with GPT-6.2 Sol in Codex.

## What was built

An analyst can start with an authorized table or view, search fields and
members, and arrange rows, columns, and measures by pointer or keyboard. Typed
inputs and filters narrow the source rows before calculation. The grid shows
detail, nested subtotals, both axis totals, and the grand total. It preserves
the distinction between a missing intersection, a NULL value, and numeric
zero. Selected cells copy as TSV with their exact numeric values.

Each workspace has one active reporting connection. A single RowFrame instance
can serve MySQL and PostgreSQL workspaces and uses one report store for all of
them. MySQL is the default store, and PostgreSQL is also supported. Saved
reports preserve the definition and display settings. Owners can reopen, edit,
duplicate, refresh, or repair their reports and use **Refresh All** for eligible
open reports. Workspace administrators can publish shared dataset definitions.
Saved reports are private to their owner within the workspace.
[Save and manage reports](local-development.md#save-and-manage-reports) ·
[Mixed-engine setup](local-development.md#use-postgresql-with-a-mysql-report-store)

## How the pieces fit

| Piece | Responsibility |
| --- | --- |
| [React and TypeScript client](../Web) | Report builder, typed controls, results, and drafts. It uses a semantic table for smaller pivots and a virtual grid for larger ones. |
| [Swift core](../Core) | Dataset, field, and measure types, pivot specifications, and semantic validation. |
| [Vapor service](../Service) | Serves the client and API from one HTTPS origin. Handles OpenID Connect sign-in, applies workspace and source permissions, and plans, runs, and cancels queries. |
| [MySQL and PostgreSQL](../Database) | Each reporting connection reads approved sources through a read-only account. A separate account writes saved reports to the configured store. |
| [OpenAPI contract](../Service/Sources/RowFrameService/Resources/openapi.yaml) | Defines the API and generates the TypeScript transport types. Decimal values and large IDs use strings where precision matters. |

For a pivot, the service calculates each grouping level over the same authorized
and filtered rows. That matters for averages, distinct counts, and ratios,
which need to be evaluated at the subtotal or total’s own grain. The SQL
benchmark compared separate statements in a consistent transaction with the
tagged `UNION ALL` query used by Run and Refresh. [Calculation verification](rf44-query-verification.md) · [Grouping benchmark](rf43-grouping-benchmark.md)

## The plan and delivery slices

The plan started with a complete browser workflow on a MySQL fixture and
expanded to authorized source discovery and repeatable release checks. The
PostgreSQL work extended the same workflow to a second reporting engine and
report store. Each numbered RF slice is a step in that delivery sequence.
The running plan includes the original design and the PostgreSQL extension. [Running plan](_rowframe-plan.md)

| Slices | What they delivered |
| --- | --- |
| **RF0–RF7 · Web-first architecture** | The React client, Swift core, Vapor service, and versioned API. The first complete workflow ran a pivot, saved it, reopened it, and refreshed it against MySQL. |
| **RF8–RF15 · Sign-in, permissions, and connection setup** | Workspace sign-in, session and draft recovery, verified MySQL connections, and row and field permissions checked against SQL. [Verification](rf15-verification.md) |
| **RF16–RF25 · Dataset discovery and measure definitions** | Authorized table and view discovery, optional curated definitions, profiling, and reviewed composite-key joins. [Verification](rf25-verification.md) |
| **RF26–RF37 · Browser screens and report workflow** | The editor, typed controls, saved-report actions, Refresh All, keyboard and pointer interactions, exact TSV copy, and a virtual grid for larger layouts. RF36a was a code review and cleanup in this segment. [Verification](rf37-verification.md) |
| **RF38–RF44 · Query and calculation rules** | Exact aggregates and rollups, currency rules, ratios, query budgets, cancellation, and diagnostics. Both analyst roles matched independent SQL, displayed values, and copied TSV. [Verification](rf44-query-verification.md) |
| **RF45–RF53 · Release acceptance** | Configured sign-in, result verification after cache eviction, release and migration checks, local deployment, SQL reconciliation, and browser qualification. |
| **RF55–RF68 · PostgreSQL reporting** | Engine selection per workspace, verified connections, scoped discovery and pivots, reviewed joins, and calculation checks against PostgreSQL. |
| **RF69–RF73 · Mixed-engine workflow and release checks** | Saved reports across workspaces using either engine, a PostgreSQL report-store option, live database checks, and Safari and Edge qualification for both engines. [Mixed-engine qualification](rf73-mixed-staging-qualification.md) |

The acceptance segment began with the decision to use synthetic data and a
single local staging instance. RF46–RF47 added configured OpenID Connect,
explicit workspace membership, and approved source and row policies. RF48–RF49
gave a completed result a short-lived proof so a recoverable Refresh or Refresh
All failure can preserve its original grid and timestamp after job eviction,
provided current access still checks out. [Rehearsal decisions](rf45-pilot-and-release-targets.md) · [Result verification](local-development.md#verify-a-completed-pivot-result)

RF50 put the live MySQL workflow and current-format report migrations into CI.
RF51 rehearsed deployment, session expiry and revocation, report persistence,
rollback, and backup restore. RF52 matched the broad and restricted reports to
independent SQL, including after a source edit and saved refresh. RF53 qualified
Safari and Edge on macOS against fetch, layout, scroll, and memory budgets using
wide and sparse synthetic workloads. [Release checks](local-development.md#run-the-release-checks) · [Deployment](staging-deployment.md) · [SQL reconciliation](rf52-pilot-sql-reconciliation.md) · [Browser qualification](rf53-browser-qualification.md)

## Walk through the release

The walkthrough below uses the disposable MySQL fixture. To try the seeded
PostgreSQL workflow, connect the Test workspace and save your first report
using the [PostgreSQL quickstart](../RowFramePosgreSQLSetup.md).

1. **Start with a clean fixture.** Build RowFrame and use the disposable MySQL
   launch. Follow the reader-facing setup as written. Confirm the app loads,
   the workspace picker opens, and you can sign in as **Fixture analyst**.
   [Build and launch](../README.md#launch-with-a-disposable-mysql-fixture)
2. **Build a report you can explain.** Open **Order details**. Put **Customer
   country** on Rows, **Product line** on Columns, and **Sum of line amount**
   and **Row count** in Values. Run it. Add **Customer** as a nested row, apply
   a filter, and check how the detail, subtotal, and grand total change. Move
   around the grid by keyboard, copy a selection, and paste it into a text
   editor to see the TSV. Use the RF52 reference when you want a defined scope
   and known SQL answers. [Reference reports and expected totals](rf52-pilot-sql-reconciliation.md#reports-and-expected-results)
3. **Check what a saved report brings back.** Give the report a name, save it,
   reload, and reopen it from **Saved reports**. Inspect **Report definition**
   and run **Refresh saved report**. Open a second saved report and try
   **Refresh All**. For a visible data change, use the disposable fixture
   refresh procedure and confirm the new value and timestamp.
   [Saved reports and the manual refresh check](local-development.md#save-and-manage-reports)

   ![A reopened RowFrame report with the Refresh saved report button, successful refresh timestamp, and recalculated totals](images/saved-report-refresh.png)

4. **Try another role.** Sign out and return as **Fixture restricted analyst**.
   Open **Order details** and build a count by **Customer**. Confirm the
   permitted customers appear, the monetary measure is unavailable, and your
   first account’s report is absent. Try the same-account draft recovery
   walkthrough if you want to see what happens at session expiry.
   [Fixture role matrix](rf45-pilot-and-release-targets.md#rehearsal-access-matrix) · [Session recovery](local-development.md#launch-over-https-and-sign-in)
5. **Follow the operator path.** Read how the app’s HTTPS origin, OIDC issuer,
   workspace membership, source profile, and separate report store fit together.
   Run the release checks and review their results alongside the browser
   qualification. Record any step you had to infer or any result you could
   not explain before making the repo public.
   [MySQL staging rehearsal](staging-deployment.md) · [Mixed-engine staging qualification](rf73-mixed-staging-qualification.md) · [Release checks](local-development.md#run-the-release-checks)

## RF54 and the public release

RF54 originally called for a structured pilot with target users. They would
sign in to staging, select an approved dataset, build and save a pivot,
reopen and refresh it, and confirm representative totals. The slice would
record their findings and close acceptance with a release decision based on
the tested revision, deployment, SQL checks, browser results, and pilot outcome.

The release plan now starts with a maintainer walkthrough and then making the
repository public under its existing AGPL-3.0-only license. The maintainer
is the first user. People who try the public project can become the next
users and provide feedback from their own setups. RF54’s structured pilot
is omitted. Local staging and synthetic SQL evidence support the release
review. Hosted staging, validation against an approved real dataset, Windows
and Linux browser qualification, and the VoiceOver follow-up remain open.
[RF74 acceptance record](rf74-pilot-acceptance.md) · [License](../LICENSE)
