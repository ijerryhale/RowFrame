# RowFrame

RowFrame is a web-first pivot analysis app. `Web` contains the React client,
`Service` contains the Vapor executable, and `Core` is a standalone Swift
package with no external dependencies.

## Build locally

Install Swift 6.2 or later and Node.js 24 with npm. Run the commands below from
the repository root.

```sh
npm --prefix Web ci
npm --prefix Web test
npm --prefix Web run build
swift test --package-path Core
swift build --package-path Service --force-resolved-versions
```

The web build checks strict TypeScript and writes the browser assets to
`Web/dist`. Rebuild the web client after changing its source.

## Launch over HTTPS and sign in

Use an existing trusted development certificate for `127.0.0.1`, or install
[mkcert](https://github.com/FiloSottile/mkcert) and create one. Run the commands
from the repository root.

```sh
mkdir -p .tls
mkcert -install
mkcert -cert-file .tls/localhost.pem -key-file .tls/localhost-key.pem localhost 127.0.0.1
```

In one terminal, create the shared development client secret once and start the
fixture identity provider.

```sh
(umask 077; test -s .tls/oidc-client-secret || openssl rand -hex 32 > .tls/oidc-client-secret)
npm --prefix Identity ci
npm --prefix Identity start
```

In a second terminal, start RowFrame.

```sh
# Only for a certificate signed by mkcert:
export ROWFRAME_OIDC_TRUST_FILE="$(mkcert -CAROOT)/rootCA.pem"
swift run --package-path Service --skip-build RowFrameService serve
```

For an existing self-signed certificate trusted by macOS, omit the export.
Open [https://127.0.0.1:8443](https://127.0.0.1:8443) and choose **Fixture
workspace — Development**, then **Sign in**. Choose **Fixture analyst** at
the provider. After consent, choose **Order lines** in the workspace's
dataset browser. Use **Fixture verification workspace — Test** to verify
sign-in against a second issuer. **Fixture analyst** can use the same
synthetic dataset there with a separate set of saved reports.

In Development, **Fixture analyst** and **Fixture peer analyst** can see
Region, Channel, Line amount, and their measures. **Fixture restricted
analyst** can use Region, Row count, and Distinct count of region for the
two distinct West member IDs. **Workspace member without dataset access**
can sign in and has an empty catalog.

The fixture provider process listens on loopback at `https://127.0.0.1:8444`
for Development and `https://127.0.0.1:8445` for Test. Fixture accounts use
a passwordless account picker. RowFrame sessions expire after one hour or
when Vapor restarts.

To verify session recovery, start Vapor with a shorter development session:

```sh
ROWFRAME_SESSION_LIFETIME_SECONDS=30 swift run --package-path Service --skip-build RowFrameService serve
```

Open a Development report, make an unsaved edit, and wait for the session
to expire. Try to run the pivot, cancel the first attempt to sign in again,
then retry as the same account in the same workspace. The draft returns
after RowFrame checks dataset and field access. Use **Switch workspace** to
leave for another workspace. The prior draft and results are cleared on
successful sign-in to a different account or workspace. **Sign out** clears
the draft immediately.

The service defaults to `Web/dist`, `.tls/localhost.pem`, and
`.tls/localhost-key.pem` relative to its working directory. Override these with
`ROWFRAME_WEB_ROOT`, `ROWFRAME_TLS_CERT`, and `ROWFRAME_TLS_KEY` if needed.
Use absolute paths for certificate or secret overrides shared with the provider.
Both processes read `.tls/oidc-client-secret` by default. Set
`ROWFRAME_OIDC_SECRET_FILE` to share a different file. The provider secret
and TLS key are local ignored files.

GitHub Actions builds the client and service, runs the core tests, and checks
the HTTPS shell, published schema, fixture sign-in, dataset access, and CSRF
protection on macOS and Linux.

## Local MySQL fixture

Run these commands from the repository root with a local MySQL server running.
For the macOS installer, export `MYSQL_BIN=/usr/local/mysql/bin/mysql` if the client
is outside your PATH. Provisioning prompts for the server's root password over
its local socket.

```sh
bash Database/provision-local.sh
bash Database/make-local-tls.sh .mysql/tls
```

The seed creates one row per order line with region, channel, and exact line
amount. The service query account can select only the approved view. A
separate account can select, insert, update, and delete only
`rowframe_reports.saved_reports`. Both accounts are restricted to loopback
and require TLS. Generated passwords are kept under the ignored `.mysql`
directory. For an existing fixture, stop RowFrame and rerun
`Database/provision-local.sh` before starting the updated service. The
saved-report migration assigns legacy rows to the Development workspace
and its issuer. It preserves the stored report IDs, owners, and definitions.

Place `ca.pem`, `server-cert.pem`, and `server-key.pem` in a private directory
readable by the MySQL daemon. Use an absolute path in the MySQL admin session
and keep `.mysql/tls/ca.pem` available to RowFrame.

```sql
SET GLOBAL ssl_ca = '/absolute/mysql-tls/ca.pem';
SET GLOBAL ssl_cert = '/absolute/mysql-tls/server-cert.pem';
SET GLOBAL ssl_key = '/absolute/mysql-tls/server-key.pem';
ALTER INSTANCE RELOAD TLS;
```

After verifying the connection, use `SET PERSIST_ONLY` for the same three
settings to keep the certificate after a MySQL restart.

```sh
swift build --package-path Service --force-resolved-versions
swift run --package-path Service --skip-build RowFrameService verify-mysql
bash Database/check-local.sh
```

The verification command runs independently of the web server. It checks the
TLS session and emits exact JSON strings for the IDs, amounts, and count. On a
fresh fixture the West/Direct group returns region ID `9007199254740993`, a
sum of `0.30`, and a count of `2`. The checks compare the JSON to direct SQL,
reject an unrelated CA, and confirm the accounts cannot cross their grant
boundaries.

Use `ROWFRAME_MYSQL_HOST` and `ROWFRAME_MYSQL_PORT` to override
`127.0.0.1:3306`, `ROWFRAME_MYSQL_CA` to select a different CA file, or
`ROWFRAME_MYSQL_QUERY_PASSWORD_FILE` to select a different query password file.
Use `ROWFRAME_MYSQL_REPORT_PASSWORD_FILE` to override `.mysql/report-password`.

### Workspace connection profiles

Test a profile with the server operator command. Add `--save` to activate it
after the test succeeds. Use `fixture` for Development or `fixture-test` for
Test. Each workspace starts with the local fixture connection above. Saved
profiles are loaded from `.mysql/profiles` by default. Set
`ROWFRAME_MYSQL_PROFILE_DIR` to share a private operator-managed directory with
the running service. An activated profile takes effect on the next query.

```sh
swift run --package-path Service --skip-build RowFrameService configure-mysql-profile fixture-test /path/to/profile.json
swift run --package-path Service --skip-build RowFrameService configure-mysql-profile fixture-test /path/to/profile.json --save
```

```json
{
  "name": "Test fixture",
  "host": "127.0.0.1",
  "port": 3306,
  "database": "rowframe_fixture",
  "tlsTrust": "fixture-ca",
  "secretRef": "fixture-reporting",
  "allowedSchemas": [],
  "allowedViews": [{"schema": "rowframe_fixture", "view": "approved_order_lines"}]
}
```

The published Order lines and Order events datasets read `approved_order_lines`
and `approved_order_events` in the profile database. Approve each view
explicitly or include its schema in `allowedSchemas`. Grant the reporting
account `SELECT` on approved sources only. Saved reports use the separate
account configured for `rowframe_reports.saved_reports`.

Order events has one row per event and exposes only Row count. Choose a Region
input, then optionally put Region on Rows and Event type on Columns. The input
scopes detail, both axis totals, and the grand total. The default profile in
each fixture workspace approves both views. For an existing database, rerun
`Database/provision-local.sh` to add and grant the Order events view.

Workspace administrators can inspect the active connection with
`GET /api/v1/workspaces/{workspaceId}/catalog`. The endpoint returns
tables and views in approved schemas and explicitly approved views when
the reporting account can read them. Use the optional `schema` and
`source` parameters for exact names, or follow `nextCursor` to continue
through the catalog.

The response includes column types and nullability, with key components
in MySQL order. Foreign keys appear when both ends are in scope and their
columns are readable. Views and sources that return no usable key
metadata report unavailable evidence. The catalog is for source review
and provides the metadata for later dataset and join workflows.

### Review join paths

In **Connection setup → Shared dataset definitions**, select a source
and open **Join paths**. RowFrame proposes direct paths from the base
table's visible foreign keys. For each path, confirm the base grain,
direction, join type, and every column pair. A left join preserves
unmatched base rows. An inner join keeps rows with a match.

Table targets need a complete primary key or unique index over the
mapped columns. A complete unique key on the base mapping also proves a
one-to-one relationship. Matchable keys require compatible types and
collations. Use **Verify mapping** to supply a direct mapping explicitly.
For a view target, the reporting account needs `SHOW VIEW` and readable
key columns. RowFrame checks all non-NULL key tuples for duplicates
within the database time limit and fingerprints the view definition.
[MySQL SHOW CREATE VIEW](https://dev.mysql.com/doc/refman/8.4/en/show-create-view.html)

The join review records the mapping and its evidence in the workspace.
Open the review or select **Recheck evidence** to check it again. A
changed or unavailable key moves the approval to **Needs review** until
an administrator approves current evidence.

In the shared definition, open **Joined fields** to attach an approved
path and choose which target columns to publish as dimensions. The
approval's base grain must match the shared definition. Run and saved
refresh recheck approvals and grants. A changed approved join type
requires republishing the shared definition to adopt the new type.

Joined pivots keep measures at the base grain. Each measure's metadata
lists its grain and allowed path IDs. A parent amount can be selected as
a dimension when published and aggregated in a dataset at the parent
grain. Markers distinguish **Unmatched** rows on a left join from a
matched row with a NULL dimension and from a rollup. Input scoping applies
to member search, field estimates, and pivot results.

Each query checks for duplicate target keys in the same materialized
result it joins. This also covers verified views whose data can change
after approval. The checks use the existing query time limits.
[MySQL CTE materialization](https://dev.mysql.com/doc/refman/26.10/en/derived-table-optimization.html)

### Pivots from discovered sources

The dataset browser groups the active workspace's authorized sources by
schema and shows each source's type, grain, and any MySQL table comment.
Search by source name, schema, or the displayed metadata. Use **Browse
datasets** to return from a report to the same search and **Resume report**
to continue working on the draft.

Analysts with unrestricted row access can open a readable table or view
as soon as it is in the active connection's approved scope. They can use
exact integer and decimal columns, dates, and short
character columns as dimensions. Exact numeric columns offer Sum, Minimum,
Maximum, and Average. Supported dimensions offer Distinct count, and each
source offers Row count. The report keeps stable source and column IDs and
rechecks metadata and grants on rerun and refresh.

Administrators can optionally publish a shared definition per source from
**Connection setup → Shared dataset definitions**. A shared definition can
set labels and grain, choose measures and their units, and configure typed
scalar or range inputs. The service saves revisions under the workspace profile
directory. Analysts can still choose the original source directly.

The disposable workspace workflow includes `rowframe_catalog.inspections`
and `rowframe_catalog_views.inspection_summary`. With its `--browser` option,
set the fixture connection's database and approved schema to
`rowframe_catalog` and add `rowframe_catalog_views.inspection_summary` to
approved views. To enable discovered-source report IDs in an existing local
report store, run `Database/provision-local.sh` to apply the idempotent
report-store migration.

### Measure values and totals

Each detail cell, axis total, and grand total aggregates its own authorized
source rows after inputs and filters. Sum, Minimum, Maximum, and Average
skip NULL operands and return NULL when no operand remains. Distinct count
counts unique non-NULL values, using member IDs for member fields. Row
count includes every row. Both counts return zero on empty input.

Minimum and Maximum keep the operand's numeric type. Sum and Average use
exact decimals. Sum and decimal extrema keep the source scale. Average
uses the source scale plus four decimal places, capped at 30. The API
returns numbers as exact strings and the grid applies the measure's display
format and scale.

Discovered money columns can use a readable currency column found by name.
Shared dataset definitions can specify that column or approve a column
whose values are already normalized to a declared currency. With a currency
column, every row in the filtered scope must carry the same valid currency
code before any monetary detail or total can be returned. Empty input
keeps its usual aggregate results. The built-in order-line fixture uses USD.

To publish a reusable weighted ratio, open **Shared measures** in the
shared dataset definition and choose **Add weighted ratio**. Select an
exact numeric numerator and denominator from that source and choose a
percentage or a named rate unit. Both fields must be readable at the
dataset's row grain. Money fields must pass the same currency check as
other measures and share a currency field when both contain money.
Use a named rate when only one component contains money.

At each detail or total, RowFrame sums the numerator and denominator over
the same rows where both values are present, then divides the two sums.
A zero denominator or no eligible rows produces NULL. The quotient is
rounded once to the configured 0–30 fractional digits, with ties away from
zero. The API returns the quotient as an exact decimal string. The grid
shifts the decimal point two places to display percentages.

### Calendar and fiscal date buckets

Discovered sources offer Gregorian month, quarter, and year for MySQL
`DATE` and `TIMESTAMP` columns. A `DATE` keeps its stored calendar day.
A `TIMESTAMP` represents an instant and uses UTC by default. In a shared
dataset definition, use **Date buckets** to choose a reporting time zone
and a fiscal year start month. Named zones use the MySQL server’s time zone
tables. `DATETIME` columns do not have bucket fields in this slice because
they carry no source time zone. [MySQL time zone support](https://dev.mysql.com/doc/refman/8.4/en/time-zone-support.html)

Fiscal month, quarter, and year use the configured start month and label
the fiscal year by the year it ends. With an April start, April 2024 is
`FY2025 M01` and belongs to `FY2025 Q1`. Axis members and filter choices
sort by their ISO period-start IDs. The NULL group sorts first and is a
selectable filter choice. Rollups use a separate grouping level.

Saving a report preserves its bucket field and period IDs. A label edit
preserves those IDs. If a reporting time zone or fiscal start month
changes, reselect any affected bucket fields and filters in saved reports.

### Field estimates and member filters

In the report builder, open **Field estimates**, choose up to eight fields,
and select **Estimate fields**. Row permissions and the current dataset
inputs scope the sample. The service samples at most 1,000 rows in database
read order with a one-second query deadline. Column estimates use the
distinct values actually observed, including a separate position for NULL.
They are sample minimums for one field at a time. Run checks the actual
pivot limits.

Under **Inputs**, set or edit a selection using the control for its type.
Required inputs need an applied selection before the report can run. In a
shared definition, choose **Range** as the input type for a date or number
field to give analysts separate start and end controls.

Under **Filters**, choose an axis field or a background field, then choose an
operator. For member selections, search authorized members by ID or label.
**Load more members** fetches the next page and preserves selections across
pages and searches. Repeated labels show their separate member IDs. Use
**Is blank** to select empty text.

**Apply** updates the report, **Clear** removes the active selection, and
**Cancel** discards changes to the open editor. Run and Save use the applied
values. Errors point to the selection or control that needs attention.

The disposable workflow adds an East-only high-cardinality fixture to Order
events. With the workflow running in browser mode, choose East to reproduce
the wide estimate and try narrowing the pivot to a few event types.

The default references resolve to the local MySQL CA and query password file
configured above. To define other references, point
`ROWFRAME_MYSQL_PROFILE_RESOURCES_FILE` at a private operator-owned JSON file.

```json
{
  "secrets": {
    "analytics-reader": {"username": "analytics_reader", "passwordFile": "/private/mysql/reader-password"}
  },
  "trust": {"analytics-ca": "/private/mysql/analytics-ca.pem"}
}
```

The default network policy allows the configured local fixture host and port
with a numeric IP or `localhost`. To allow other endpoints or use a DNS name,
point `ROWFRAME_MYSQL_NETWORK_POLICY_FILE` at an operator-owned JSON list of
approved host, port, and IP triples. The connector opens the pinned IP and
requires the certificate's subject alternative names to cover the profile host.

```json
[
  {"host": "127.0.0.1", "port": 3306, "address": "127.0.0.1"},
  {"host": "analytics.example", "port": 3306, "address": "192.0.2.10"}
]
```

To run `node Database/check-connection-profiles.mjs`, start a disposable HTTPS
fixture with an empty profile directory and the private administrator option
file described below. In the network policy, pin `127.0.0.1`, `localhost`, and
`wrong-name.example` to the fixture IP and port. In the resource file, map
`rf13-reporting` to the query account, `rf13-trusted` to the fixture CA, and
`rf13-untrusted` to a separate CA. Grant the query account `SELECT` on
`rowframe_fixture_test.approved_order_lines`, a fixture view containing only the
East region (ID `9007199254740995`). The check activates a Test profile and
cleans up its profile and report.

### Connection setup in the browser

Sign in as **Fixture Development administrator** in Development or **Fixture
Test administrator** in Test. Open **Connection setup**, edit the MySQL
profile, and select **Test connection**. **Save connection** repeats the test
before activating the profile. A successful save takes effect on the next
pivot or refresh. Admin accounts can use the report editor in their own
workspaces.

Administrators can reuse the active profile's host, port, and references, or
use the default fixture combination. To offer another combination in the
browser, add `workspaceProfiles` to its existing network policy entry. The
resource file continues to map the reference IDs to server-side files.

```json
{
  "host": "analytics.example",
  "port": 3306,
  "address": "192.0.2.10",
  "workspaceProfiles": {
    "fixture-test": [{"tlsTrust": "analytics-ca", "secretRef": "analytics-reader"}]
  }
}
```

For `node Database/check-connection-setup.mjs`, use the disposable RF13
fixture above. On its `localhost` policy entry, authorize `rf13-reporting`
with both `rf13-trusted` and `rf13-untrusted` for `fixture-test`. Authorize
`rf14-development-only` with `rf13-trusted` for `fixture` and map that
credential reference to the disposable query account in the resource file.
The check saves and removes a Test profile after verifying the live pivot.

## v1 API contract

The [OpenAPI document](Service/Sources/RowFrameService/Resources/openapi.yaml)
defines dataset discovery, member search, asynchronous pivots, saved reports,
and workspace connection setup.
The local service publishes it at `/api/v1/openapi.yaml`. Session, dataset,
member search, pivot, and saved report endpoints are available. The public
examples use a separate sample catalog.

Run these commands from the repository root after changing the contract.

```sh
npm --prefix API ci
npm --prefix API run generate
npm --prefix API run check
```

CI validates the documented examples against their operation schemas and checks
that the generated TypeScript is current. The Swift core validates catalog rules
such as field placements, required inputs, and matching filter value types.
Decimal values, large integers, and database member IDs are strings in JSON.

Dataset metadata lists each field’s filter operators and each non-scalar
input’s `kind`. The v1 API accepts a scalar `value`, member `values`, or
`lower` and `upper` range endpoints according to the input definition.
Member inputs also accept the existing scalar member form. Shared definitions
can set `kind: range` for integer, decimal, or date fields.

All filterable fields support equality, inequality, member selection, and
`isNull`. Integer, decimal, and date fields also support ordering comparisons
and inclusive `between`. `isBlank` selects zero-length text, including text
on matched joined rows. Whitespace is a text value. Select an unmatched
joined row with its `unmatched` member ID. Member searches apply row
permissions and the supplied inputs. A selection containing a member denied
by row policy is rejected as a whole.

## Run and cancel fixture pivots

In a report, search **Available fields** for dimensions and measures. Drag a
field into a placement or choose its destination from the field’s menu. Use
**Arrange** on a placed item to move it or change its order. To filter a field,
place it in **Filters** and apply a member selection. A field can stay
filtered as it moves between **Rows** and **Columns**. **Swap axes** exchanges
the row and column fields and keeps the applied filters and ordered values.

Start the local identity provider and RowFrame with the MySQL fixture configured.
In the browser, choose **Order lines**, add **Region** to **Rows** and
**Channel** to **Columns**, then add **Sum of line amount** and **Row count**
to **Values**. Select **Run**. The seeded West/Direct intersection for region
`9007199254740993` shows `0.30` and `2`. Select **Cancel** while a pivot is
running to stop it and clear the result area.

With multiple fields on an axis, use the header buttons to expand or collapse
a group. Under **Sort and totals**, choose how each level sorts and which
subtotals and axis totals to show. Measure sorting uses the SQL aggregate
across the opposite axis. Under **Display options**, choose where to place
measures and whether to show member labels, IDs, or both. **Exclude zeros**
hides detail paths whose present cells are all numeric zero. Paths with NULL
measures stay visible, and subtotals and totals still cover the filtered data.

Focus a value cell and use the arrow keys to move. Hold Shift while moving
or clicking another cell to select a range. Home and End move to the edges
of the row. Add Ctrl or Command to reach the edges of the grid. Use
**Copy selection** or the system copy shortcut to copy tab-separated values.
Copy includes selected cells outside the viewport and preserves their exact
numeric strings.

Results above 1,400 visible grid cells use row and column virtualization.
See the [RF32 verification record](docs/rf32-verification.md) for the
browser measurements and reproduction steps.

To run a pivot directly through the API, use the current session's CSRF token with
`POST /api/v1/pivots`. Poll its ID with `GET /api/v1/pivots/{queryId}` or send
`DELETE` with the session's CSRF token to cancel. Use the same optional
`X-RowFrame-Report-Scope` UUID on Run and Refresh for one open report.
A new scoped query supersedes queued or running work in that report scope
and session. Unscoped requests supersede other unscoped work in the session.
Lookup and cancellation use the session that started the query and its
current effective permissions.

The service accepts up to eight concurrent database reads, 500 result groups,
100 paths per axis, and 10,000 logical measure cells per pivot, including
subtotals and totals. It returns up to 100 members per page. The database applies a
two-second statement limit and a two-second metadata-lock wait limit. Result
cells contain exact strings for amounts and counts. Member search matches
literal substrings of IDs and labels within the permitted rows. Use the next
cursor in the same session and search while permissions remain current.

The v1 result keeps the sparse detail `cells` and adds a `totals` array with
explicit `rowLevel` and `columnLevel` fields. Zero means the corresponding
axis was rolled up. Row totals and column totals refer to existing axis
indexes. A single-axis pivot already represents that axis's detail totals
in `cells`. A pivot with both axes empty returns its grand total as the
detail cell. Over an empty scope the SQL sum is null and row count is zero.
When an axis has multiple fields, `hierarchy` describes the stable keys and
members for both axes' paths, including level-zero empty paths. Its sparse
`subtotals` hold groups that use one or more nonempty proper prefixes. The
aggregate at level zero on the opposite axis provides the value for measure
sorting. Use `measureRollups` to distinguish unsupported aggregations from
null aggregate values. Detail, subtotals, and totals use one MySQL statement
over the same authorized, filtered row set.

Cancellation marks the API result cancelled immediately. A second connection
using the same query account sends `KILL QUERY` for the dedicated work
connection. The driver closes its prepared statement before RowFrame closes the
connection. The MySQL limits cover reads that receive no cancellation and
remain active if interruption fails or arrives before the statement starts.
The service also applies a six-second pivot deadline and discards any later
completion.

Run the live API checks from the repository root.

```sh
NODE_EXTRA_CA_CERTS=.tls/localhost.pem node Database/check-pivots.mjs
```

For a mkcert-signed certificate, point `NODE_EXTRA_CA_CERTS` to the mkcert CA.
The script compares API cells to direct MySQL `GROUP BY` output. Set
`ROWFRAME_MYSQL_TEST_ADMIN_CNF` to a private MySQL administrator option file to
also verify cancellation, supersession, and timeout with a temporary lock on
the local fixture table. The lock is released when that test connection closes.

Run `node Database/check-row-permissions.mjs` with the same private fixture
administrator file and trusted CA to check scoped member pages, Run, and
saved-report refresh against MySQL. To exercise a live permission change,
create a disposable JSON file containing `{}`. Start the development service
with `ROWFRAME_FIXTURE_ROW_POLICY_FILE` pointing to it, then set
`ROWFRAME_RF12_TEST_POLICY_FILE` to the same path when running the check.
The file maps workspace IDs to account subjects and arrays of region IDs
encoded as strings. An empty array grants zero rows. Overrides narrow the
assigned scope and the check restores the file after exercising revocation.

## Save and manage reports

In the report builder, enter a **Report name** and choose **Save report**.
Reload the page, then open that report from **Saved reports**. The builder
restores the ordered fields and measures, typed filters and inputs, per-level
sorting and subtotals, total visibility, and display options.
**Refresh saved report** runs the saved definition against current data.
**Open reports** keeps each draft and result separate. **Refresh All** runs up
to two eligible saved reports at a time and skips reports with unsaved changes.
When you return to an open report, RowFrame checks access before showing its
previous result. Run or refresh again if the previous result has expired.
Use **Report definition** to see the source, ordered placements, selections,
sort settings, and display options using current catalog labels.

RowFrame revalidates a saved report when you open it. If the source is still
authorized and a reference has changed, **Repair saved report** lists
unavailable placements and selections. Replace or remove fields and measures
there, and use the builder to reselect filters or inputs. Save the repaired
definition to enable refresh on the same report. The source and catalog must
remain available to open or save the repair.

Open a saved report to **Rename**, **Duplicate**, or **Delete** it. Duplicate
copies the saved definition. The original editor stays open if it has unsaved
changes. Delete asks for confirmation. Use **New report** to start another
definition for the current dataset.

RowFrame stores version 2 definitions under the current workspace and the
owner's verified issuer and subject. Report operations check the current
catalog and ownership. The API returns an `ETag` for the revision you opened.
Updates, renames, duplicates, and deletes require that value in `If-Match`.
If another tab changed the report, reopen it to get the current revision.

With the service and identity provider running, run the saved-report
integration check using a private local MySQL administrator option file.

```sh
ROWFRAME_MYSQL_TEST_ADMIN_CNF=/absolute/private/admin.cnf \
  NODE_EXTRA_CA_CERTS=.tls/localhost.pem node Database/check-reports.mjs
```

The check compares refreshed pivots with SQL and exercises versioned settings,
concurrent writes, report actions, and access across owners and workspaces.
It removes its temporary fixture rows and reports.

## Desktop browser targets

Target the current stable Safari on macOS and the current stable Microsoft
Edge on macOS, Windows, and supported Linux distributions. The
[RF08 verification record](docs/rf08-verification.md) contains the browser
matrix, SQL baselines, and steps to repeat the check.

Run `bash Database/check-workspace-workflow.sh` after building RowFrame and
configuring local HTTPS to verify sign-in, permissions, and connection setup
against a disposable MySQL fixture. Install the API tools with
`npm --prefix API ci` before running the workflow. On macOS, add `--browsers`
to run Safari and Microsoft Edge or use `--browser` to keep the fixture
open for manual testing. The desktop check covers keyboard search, a source
on a later catalog page, focus and draft retention, and workspace and role
access. It also compares keyboard and pointer placement, checks rejected
moves, and matches a swapped pivot to MySQL. The [RF37 verification record](docs/rf37-verification.md)
reports the current browser workflow, accessibility checks, and renderer benchmark.
The [RF25 verification record](docs/rf25-verification.md) covers earlier discovery checks.
The [RF15 verification record](docs/rf15-verification.md) has the manual session
recovery and connection setup checks.
