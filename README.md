# RowFrame

RowFrame is a browser-based pivot analysis app for MySQL. Explore an authorized
table or view, arrange a pivot, and save it as a report you can refresh against
live data.

See the [project overview and walkthrough](docs/project-overview.md) for the
architecture, delivery milestones, and public release plan.

## What you can do

- Browse approved MySQL sources and search fields and members.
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

## Local development

Use Swift 6.2 or later, Node.js 24 or later with npm, MySQL client and server
binaries, and OpenSSL. Run the commands from the repository root.

### Build

```sh
npm --prefix API ci
npm --prefix Identity ci
npm --prefix Web ci
npm --prefix Web run build
swift build --package-path Service --force-resolved-versions
```

### Launch over HTTPS and sign in

Run `bash launch-local.sh` to build and start RowFrame and open fixture sign-in
using your local development setup.
[Local development guide](docs/local-development.md#launch-over-https-and-sign-in)

### Launch with a disposable MySQL fixture

Use a trusted local TLS certificate for `127.0.0.1`. With
[mkcert](https://github.com/FiloSottile/mkcert), create one with the following
commands.

```sh
mkdir -p .tls
mkcert -install
mkcert -cert-file .tls/localhost.pem -key-file .tls/localhost-key.pem localhost 127.0.0.1
export ROWFRAME_OIDC_TRUST_FILE="$(mkcert -CAROOT)/rootCA.pem"
```

Start the disposable MySQL, identity, and service fixtures and keep them open
for a browser session.

```sh
bash Database/check-workspace-workflow.sh --browser
```

If the MySQL binaries are outside your PATH, set `MYSQL_BIN` and `MYSQLD_BIN`
to their absolute paths. When the workflow says the fixture is running, open
[RowFrame](https://127.0.0.1:8443), choose **Fixture workspace — Development**,
and sign in as **Fixture analyst**. The fixture contains original synthetic
wholesale orders for an outdoor equipment supplier. Open **Order details**,
put **Customer country** on Rows and **Product line** on Columns, then add
**Sum of line amount** and **Row count** to Values and select **Run**. Press
Enter in the fixture terminal to shut down the stack.

### Local MySQL fixture

For a persistent local database or operator commands, see the
[local development reference](docs/local-development.md#local-mysql-fixture).

## Verify changes

```sh
swift test --package-path Core
npm --prefix Web test
npm --prefix API run check
bash Database/check-workspace-workflow.sh
```

The disposable workflow compares API results with MySQL and exercises sign-in,
authorization, query cancellation, and saved-report refresh. On macOS, add
`--browsers` to run Safari and Edge. See the
[query and calculation verification](docs/rf44-query-verification.md) and the
[accessibility and grid benchmark](docs/rf37-verification.md).

The release gate runs live MySQL and PostgreSQL checks, verifies MySQL report
migrations, and exercises mixed workspaces through the optimized service.
[Release check instructions](docs/local-development.md#run-the-release-checks)

## Repository guide

| Path | What it contains |
| --- | --- |
| [Web](Web) | React and TypeScript client, report editor, and pivot grid |
| [Service](Service) | Swift and Vapor service, MySQL query execution, and report storage |
| [Core](Core) | Swift pivot definitions and semantic validation |
| [Database](Database) | MySQL fixtures, migrations, and integration checks |
| [Identity](Identity) | Development OpenID Connect provider |
| [API](API) | OpenAPI example checks and TypeScript generation |

See the [OpenAPI contract](Service/Sources/RowFrameService/Resources/openapi.yaml)
for endpoint details and the [local development reference](docs/local-development.md)
for connection setup, measure rules, and fixture commands.

## License

Copyright (c) 2026 Jerry Hale. RowFrame is licensed under the GNU Affero
General Public License, version 3 only. See [LICENSE](LICENSE).

The bundled MySQLKit and MySQLNIO packages are MIT-licensed.
[MySQLKit license](Service/Vendor/mysql-kit/LICENSE) and
[MySQLNIO license](Service/Vendor/mysql-nio/LICENSE)
