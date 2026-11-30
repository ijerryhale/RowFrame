# RF45 pilot and release targets

The working target is a local rehearsal on the maintainer's Mac with the
existing synthetic wholesale fixture. Hosted staging and a real-data pilot
are deferred. RF46 and RF47 can use the rehearsal to exercise configured
sign-in and access while the hosting, provider, and data choices are open.

## Environment and ownership

The developer running the rehearsal owns its disposable database and fixture
accounts. The [local development guide](local-development.md) covers the
build, local HTTPS setup, and workspace workflow.

| Item | Rehearsal target | Real pilot decision and owner |
| --- | --- | --- |
| Staging host and HTTPS origin | This Mac, with RowFrame at `https://127.0.0.1:8443`. | The deployment owner confirms the host, public origin, TLS certificate, and pilot network access. Owner and values open. |
| Identity provider and client registration | Use the loopback fixture issuers on ports 8444 and 8445 for the existing baseline. RF46 adds a configured test issuer and exercises the callback outside the fixture-only path. | The identity provider administrator confirms the issuer and owns client registration, the callback URL, and the client secret. Provider and administrator open. |
| MySQL version and topology | MySQL Community Server 26.10.0.1 over TLS. Run one Vapor process serving the API and web assets, with separate source and saved-report credentials. | Start with one RowFrame instance and an application-owned MySQL report store on persistent storage. The deployment and database owners confirm topology and the exact MySQL version before hosted staging. Owners and version open. |
| First dataset and source grants | `rowframe_fixture.approved_order_details` is the first source, at one row per order and product. `rowframe_fixture.approved_orders` supplies the one-row-per-order restricted case. | The data owner names the first approved table or view, confirms its grain and measures, and supplies column and row grants. The source DBA provisions the read-only account. Source and owners open. |
| Workspace roles and participants | Use the Development and Test fixture users listed below. | The workspace owner names an administrator, a broad analyst, and a restricted analyst if the pilot needs row restrictions. The identity administrator supplies their verified issuer and subject mappings through deployment configuration. Users and owners open. |
| Report store and backups | The disposable fixture creates `rowframe_reports.saved_reports` with a dedicated write credential. | The report-store DBA owns schema provisioning and migration. The deployment operator owns backup scheduling and restore verification. Owners open. |

The single-instance topology is the starting proposal for hosted staging.
The current service holds sessions and active query jobs in process. Staging
should verify sign-in after restart and confirm that current-format reports
survive through the persistent MySQL store. Keep the reporting account
read-only on approved sources and give the separate report-store account access
to its own report table. See the
[workspace fixture grants](../Database/check-workspace-workflow.sh)
and [connection setup](local-development.md#workspace-connection-profiles).

## Rehearsal access matrix

| Role and fixture user | Dataset discovery | Allowed pivot columns and rows | Workspace and report access |
| --- | --- | --- | --- |
| Development administrator, `fixture-admin` | Order details and Orders. Can approve catalog sources through Connection setup. | All bound fields and rows exposed by these views. | Manages the Development connection and definitions. Saved reports are private to their owner. |
| Development broad analyst, `fixture-analyst` | Order details and Orders. Can discover `rowframe_catalog.inspections` and `rowframe_catalog_views.inspection_summary` after the administrator approves them. | All granted columns and rows of approved sources. | Can build and save reports. Cannot change connection setup. |
| Development restricted analyst, `fixture-restricted` | Order details and Orders through their explicit customer row bindings. | Orders exposes Customer, Status, Order number, Customer name, and Order date, with Row count and a required Customer input. Order details exposes Customer, Row count, Row count as % of grand total, and Distinct count of Customer. Both sources scope results, member search, and totals to fixture customers 124 and 141. | Can manage their own authorized reports. Unbound catalog sources remain unavailable. |
| Development peer analyst, `fixture-peer` | Same approved catalog as the broad analyst. | Same workspace source and row grants as the broad analyst. | Cannot open, change, or refresh another analyst's private report. |
| Development member without dataset access, `fixture-viewer` | Empty dataset list. | No source columns or rows. | Can sign in to Development. Dataset and query operations require a dataset grant. |
| Outside the workspace, `fixture-outsider` | No datasets. | No source columns or rows. | Workspace access is denied even after the provider authenticates the account. |
| Test administrator, `fixture-test-admin`, and analyst, `fixture-analyst` | Use the separately approved Test profile. | Use Test's source grants and scope. | Exercise workspace switching and verify Development reports remain isolated. |

Use the same cases for the real pilot with approved source names, columns,
and row rules. A broad analyst can discover sources whose exposed rows they
are permitted to see. A restricted analyst uses datasets with an explicit
row binding. Verify the same restrictions for member search, Run, saved
reports, and Refresh All. Use an approved nonmember test account to check
workspace denial. The fixture identities and grants are defined in
[FixtureWorkspace.swift](../Service/Sources/RowFrameService/FixtureWorkspace.swift),
[DatasetBindings.swift](../Service/Sources/RowFrameService/DatasetBindings.swift),
and [WorkspaceRowPolicy.swift](../Service/Sources/RowFrameService/WorkspaceRowPolicy.swift).

## Desktop and performance targets

| Desktop target | Installed baseline recorded November 30, 2026 |
| --- | --- |
| Safari on macOS | Safari 27.2 on macOS 27.2.1 (26B131) |
| Microsoft Edge on macOS | Edge 158.0.4370.45 on macOS 27.2.1 (26B131) |

Record the versions and hardware actually used in RF53. Windows and Linux
browser qualification and the VoiceOver follow-up are deferred.

| Report | Fixture baseline | What to measure on staging |
| --- | --- | --- |
| Wide pivot | RF37 renderer fixture, 12 rows × 165 columns and 1,980 logical cells. Rows use `wide_row`. Columns use `column_group` and `column_item`. Measures are sum, minimum, and distinct count. | Query submission to decoded result, first layout, horizontal scroll frame time, and browser memory change. |
| Large sparse pivot | RF37 renderer fixture, 55 rows × 165 columns and 9,075 logical cells. Use two nested fields per axis and the same three measures. | The same timings and memory metric, with scrolling on both axes and off-screen selection. |
| SQL fetch baselines | RF43 wide report over 48,000 source rows and sparse nested report over 36,000 source rows. | End-to-end query fetch time and exact group totals. Use the fixture as the comparison baseline and record the equivalent layouts and sizes on the pilot dataset. |

RF53 establishes budgets and checks the RF37 and RF43 workloads on the local
staging hardware. [Browser qualification](rf53-browser-qualification.md)

## Dependencies for later slices

- RF51 exercises configured OIDC sessions, restart, and recovery on the local
  staging rehearsal. Hosted verification requires the actual host, issuer,
  callback registration, and workspace access policy. [Staging deployment](staging-deployment.md)
- RF50 pins the synthetic release gate to MySQL 26.10.0.1. A hosted deployment
  has its own MySQL version and release qualification. [Run the release checks](local-development.md#run-the-release-checks)
- RF52 reconciles the approved rehearsal source against independent SQL. The
  real-data comparison requires the approved pilot dataset and its grain,
  keys, grants, currency, and measure rules. [Pilot SQL reconciliation](rf52-pilot-sql-reconciliation.md)
- RF53 qualifies Safari and Edge on the local rehearsal Mac. Hosted performance
  qualification needs the hosted deployment and its workloads.
- The release plan now follows a maintainer walkthrough and public source
  release. [RF54 and the public release](project-overview.md#rf54-and-the-public-release)
