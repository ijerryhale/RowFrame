# RowFrame

RowFrame is a browser-based pivot analysis app for MySQL and PostgreSQL.
Explore an authorized table or view, arrange a pivot, and save it as a report
you can refresh against live data.

There is a public demo of RowFrame running at https://cormya.com. The public demo
contains two sample saved reports. Monthly Order Value by Market & Order Status by Month. 
This public demo uses an extended version of the private data fixture in the public git repository and 
contains some minor code changes. The source code for the public demo is available on the public demo site.

The public demo site is hosted on a four core VPS running at https://vpsdime.com on Ubuntu 24.04.1.

![RowFrame pivot showing sales totals and order-line counts by customer country and product line](docs/images/pivot-report.png)

## Install RowFrame locally

Choose one database. The setup command installs missing tools, starts a local
fixture, and opens RowFrame. The guides walk you through saving your first
report. For Ubuntu 24.04 and 26.04.1 prerequisites and verification steps, see
[Fresh Ubuntu setup](docs/local-development.md#fresh-ubuntu-setup).

- [Install with MySQL](RowFrameMySQLSetup.md)
- [Install with PostgreSQL](RowFramePosgreSQLSetup.md)

To reset an installation, see [Uninstall RowFrame locally](docs/local-development.md#uninstall-a-local-installation).

See the [project overview and walkthrough](docs/project-overview.md) for the
architecture, delivery milestones, and public release plan.

## What you can do

- Browse approved MySQL and PostgreSQL sources and search fields and members.
- Arrange rows, columns, and measures by keyboard or drag and drop. Apply typed
  filters and inputs to narrow the report.
- Explore nested results with subtotals, sorting, and expandable groups. Copy
  selected cells as TSV with their exact numeric values.
- Keep multiple reports open and refresh them individually or together.
- Configure workspace connections and publish shared definitions with curated
  fields, measures, and verified joins.

The service applies workspace, source, and row permissions before querying.
It computes aggregates and totals in the authorized scope and keeps exact
decimal values and large IDs as strings through the API.

Each workspace has its own reporting connection, so one RowFrame instance can
serve both database engines. The instance uses one store for saved report
definitions. MySQL is the default store. You can select a fresh PostgreSQL
store at startup. [Mixed-engine setup](docs/local-development.md#use-postgresql-with-a-mysql-report-store)

## Local development

Use Swift 6.2 or later and Node.js 24 or later with npm. Local launch and fixture
checks also use OpenSSL, and the launcher uses curl to check HTTPS startup.
Install the tools for whichever database workflows you plan to run. The release
gate uses MySQL Community Server 26.10.0.1 and PostgreSQL 19. Run commands from
the repository root. [Release prerequisites](docs/local-development.md#run-the-release-checks)

### Build

```sh
npm --prefix API ci
npm --prefix Identity ci
npm --prefix Web ci
npm --prefix Web run build
swift build --package-path Service --force-resolved-versions
```

### Launch over HTTPS and sign in

With a database you already configured, run `bash launch-local.sh` to build
and start RowFrame with the Development and Test sign-in providers. It uses
MySQL for saved reports unless you set
`ROWFRAME_REPORT_STORE_ENGINE`. Use `bash launch-local-mysql.sh` or
`bash launch-local-postgres.sh` to choose the store explicitly. Both launchers
use the database settings you configured. Add `--no-open` to print the URLs
without opening a browser. On a fresh checkout, the launcher can create the
default HTTPS certificate with mkcert. [HTTPS and sign-in setup](docs/local-development.md#launch-over-https-and-sign-in)

### Launch with a disposable MySQL fixture

Use a trusted local TLS certificate for `127.0.0.1`. For a CA created by the
current setup script, use `.tls/mkcert/rootCA.pem` as `ROWFRAME_OIDC_TRUST_FILE`. For a
custom HTTPS pair, set the variable to its signing CA. To create the default
pair for a fresh checkout, run the following. [mkcert](https://github.com/FiloSottile/mkcert)

```sh
mkdir -p .tls/mkcert
CAROOT="$PWD/.tls/mkcert" TRUST_STORES=system,nss mkcert -install \
  -cert-file .tls/localhost.pem -key-file .tls/localhost-key.pem localhost 127.0.0.1
export ROWFRAME_OIDC_TRUST_FILE="$PWD/.tls/mkcert/rootCA.pem"
```

After building the service and web client, start the disposable MySQL,
identity, and service fixtures. Stop an existing local launcher first so
ports 8443–8445 are free.

```sh
ROWFRAME_REPORT_STORE_ENGINE=mysql bash Database/check-workspace-workflow.sh --browser
```

If the MySQL binaries are outside your PATH, set `MYSQL_BIN` and `MYSQLD_BIN`
to their absolute paths. When the workflow says the fixture is running, open
[RowFrame](https://127.0.0.1:8443), choose **Fixture workspace — Development**,
and sign in as **Fixture analyst**. The fixture contains original synthetic
wholesale orders for an outdoor equipment supplier. Open **Order details**,
put **Customer country** on Rows and **Product line** on Columns, then add
**Sum of line amount** and **Row count** to Values and select **Run**. Press
Enter in the fixture terminal to shut down the stack.

### Check a disposable PostgreSQL fixture

The fixture check starts PostgreSQL, verifies TLS and the reporting account’s
access, checks the sample totals, and removes its temporary database cluster.
On macOS, point the check at the Homebrew PostgreSQL 19 tools.
Set `ROWFRAME_TEST_POSTGRES_PORT` if another server is using the default port
35432.
[PostgreSQL fixture and browser checks](docs/local-development.md#run-the-postgresql-fixture-check)

```sh
POSTGRES_BIN_DIR="$(brew --prefix postgresql@19)/bin" \
  bash Database/check-postgres-fixture.sh
```

## Verify changes

```sh
swift test --package-path Core
npm --prefix Web test
npm --prefix API run check
```

Build and configure local HTTPS for the live MySQL workspace workflow. The
PostgreSQL driver workflow starts both database fixtures and exercises both
report stores. Set `MYSQL_BIN`, `MYSQLD_BIN`, and `POSTGRES_BIN_DIR` as needed.
[Local verification commands](docs/local-development.md#run-the-postgresql-fixture-check)

```sh
ROWFRAME_REPORT_STORE_ENGINE=mysql bash Database/check-workspace-workflow.sh
bash Database/check-workspace-workflow.sh --postgres-driver
```

For the full release gate, build the optimized service. The gate runs both
live database checks, MySQL report migrations, and a mixed-workspace HTTPS
smoke test. Add `--mysql-only` to run just the MySQL workflow and migrations.
[Release check instructions](docs/local-development.md#run-the-release-checks)

```sh
swift build --package-path Service --configuration release --force-resolved-versions
bash Database/check-release.sh
```

The mixed-engine staging qualification covers Safari and Edge on macOS,
wide and sparse report benchmarks, and the PostgreSQL activation pause
rehearsal. [Browser qualification results and commands](docs/rf73-mixed-staging-qualification.md)

## Repository guide

| Path | What it contains |
| --- | --- |
| [Web](Web) | React and TypeScript client, report editor, and pivot grid |
| [Service](Service) | Swift and Vapor service, MySQL and PostgreSQL query execution, and report storage |
| [Core](Core) | Swift pivot definitions and semantic validation |
| [Database](Database) | Database fixtures, MySQL migrations, and integration and release checks |
| [Identity](Identity) | Development OpenID Connect provider |
| [API](API) | OpenAPI example checks and TypeScript generation |

See the [OpenAPI contract](Service/Sources/RowFrameService/Resources/openapi.yaml)
for endpoint details and the [local development reference](docs/local-development.md)
for connection setup, measure rules, and fixture commands.

## License

Copyright (c) 2026 Jerry Hale. RowFrame is licensed under the GNU Affero
General Public License, version 3 only. See [LICENSE](LICENSE).

The bundled MySQLNIO package is MIT-licensed.
[MySQLNIO license](Service/Vendor/mysql-nio/LICENSE)
