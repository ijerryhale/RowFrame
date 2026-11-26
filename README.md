# RowFrame

RowFrame is a web-first pivot analysis app. `Web` contains the React client,
`Service` contains the Vapor executable, and `Core` is a standalone Swift
package with no external dependencies.

## Build locally

Install Swift 6.2 or later and Node.js 24 with npm. Run the commands below from
the repository root.

```sh
npm --prefix Web ci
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
Open [https://127.0.0.1:8443](https://127.0.0.1:8443), click **Sign in**, and
choose **Fixture analyst**. After consent, the fixture workspace displays **Order
lines**, its grain, fields, and measures. The provider listens at
`https://127.0.0.1:8444`. Both processes use loopback. Fixture accounts use a
passwordless account picker for local development, and RowFrame sessions
expire after one hour or when Vapor restarts.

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
separate account and schema are reserved for the report store, with table
grants to be added when the store is implemented. Both accounts are restricted
to loopback and require TLS. Generated passwords are kept under the ignored
`.mysql` directory.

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

## v1 API contract

The [OpenAPI document](Service/Sources/RowFrameService/Resources/openapi.yaml)
defines dataset discovery, member search, asynchronous pivots, and saved reports.
The local service publishes it at `/api/v1/openapi.yaml`. Session and dataset
metadata endpoints are available. The public examples use a separate sample
catalog. Member search, pivot, and report operations are specified here for
later slices.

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

## Desktop browser targets

Target the current stable Safari on macOS and the current stable Microsoft
Edge on macOS, Windows, and supported Linux distributions. The first complete
pivot workflow will be verified against these browsers in RF08.
