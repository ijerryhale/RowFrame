<!--
  local-development.md
  RowFrame

  Copyright (c) 2026 Jerry Hale.

  This file is part of RowFrame and is licensed under the GNU Affero
  General Public License, version 3 only. See LICENSE for the full text.

  SPDX-License-Identifier: AGPL-3.0-only
-->

# Local development and reference

## Build locally

Install Swift 6.2 or later and Node.js 24 or later with npm. Run the commands
below from the repository root.

```sh
npm --prefix Web ci
npm --prefix Web test
npm --prefix Web run build
swift test --package-path Core
swift build --package-path Service --force-resolved-versions
```

The web build checks strict TypeScript and writes the browser assets to
`Web/dist`. Rebuild the web client after changing its source.

## Managed local fixtures

From a checkout you own, run `bash setup-local.sh mysql` or
`bash setup-local.sh postgres`. Setup installs Homebrew and missing tools,
starts the selected database and the app, then prints the sign-in URL. The
initial build downloads Swift and JavaScript dependencies. Follow any
installer prompts and approve local browser HTTPS trust. Use the first-report
steps for [MySQL](../RowFrameMySQLSetup.md#save-your-first-report) or
[PostgreSQL](../RowFramePosgreSQLSetup.md#connect-the-test-workspace).

Press **Ctrl+C** to stop the app and managed databases. Run the same command
again to keep using your sample data, connection profiles, and saved reports.
Files under `.rowframe` contain database data and credentials. Keep them
together. The MySQL logs are `.rowframe/mysql/mysql-init.log` and
`.rowframe/mysql/mysql.log`. The PostgreSQL logs are
`.rowframe/postgres/initdb.log` and `.rowframe/postgres/postgresql.log`.

| Setting | Default |
| --- | --- |
| `ROWFRAME_LOCAL_MYSQL_PORT` | `33307` |
| `ROWFRAME_LOCAL_POSTGRES_PORT` | `35433` |
| Browser and fixture sign-in ports | `8443`, `8444`, and `8445` |

If a default database port is occupied, set its variable before the first
successful setup. RowFrame remembers the port for later runs because saved
workspace connections and PostgreSQL report sources depend on the endpoint.
`--no-open` prints URLs for a server without a local browser. Use the
[SSH tunnel](#connect-from-another-computer) from your browser computer.

If an interrupted session leaves `.rowframe/run.lock` or
`.rowframe/launcher.lock`, first use `ps` to
check for `setup-local.sh`, `RowFrameService`, the fixture identity provider,
and database processes using this checkout. Stop any remaining processes
before removing the empty lock directory with `rmdir`.

### Connect a SQL client

Each managed engine prompts for a password the first time it sets up the
read-only `rowframe_inspect` account, including when you restart a fixture
created before the account was added. Press Enter to generate a password.
Unattended runs also generate one. Setup stores the password in a private
`client-password` file and reuses it on later starts.

Use a TCP connection with TLS enabled. In Sequel Ace, choose **Standard** for
MySQL. Use the host, port, and CA path printed by setup if you changed the port
or moved the checkout.

| Setting | MySQL | PostgreSQL |
| --- | --- | --- |
| Host | `127.0.0.1` | `127.0.0.1` |
| Default port | `33307` | `35433` |
| Database | `rowframe_fixture` | `rowframe_fixture` |
| Username | `rowframe_inspect` | `rowframe_inspect` |
| Password file | `.rowframe/mysql/client-password` | `.rowframe/postgres/client-password` |
| TLS CA | `.rowframe/mysql/tls/ca.pem` | `.rowframe/postgres/tls/ca.pem` |

The account can read the sample tables and views. Administrator access uses
the private server socket. Start with `--database-only` to inspect the sample
without launching the web app.

### Uninstall a local installation

Stop RowFrame and any managed databases with **Ctrl+C**. From the account that
ran setup, preview the available groups, then run the interactive uninstall.

```sh
bash uninstall-local.sh --dry-run
bash uninstall-local.sh
```

The script lists the paths in each group. Type `y` to select a group for
deletion or press Enter to keep it. Deletions start after the last prompt.
MySQL and PostgreSQL have separate groups for data, saved reports, profiles,
and credentials. Browser HTTPS, the development sign-in secret, JavaScript
dependencies, and build outputs have their own groups. The Browser HTTPS
group includes trust entries for the CA created under `.tls/mkcert`.

Copy any data or credentials you need from groups you plan to delete,
including `.mysql` credentials for an externally managed MySQL server. If
that server reads TLS files from the checkout, move them and update its
configuration first. To recreate a fixture, delete its managed database
group and rerun the appropriate `setup-local.sh` command.

Run the script as the administrator who ran setup, with no `sudo` prefix.
Certificate and Homebrew tools request elevation as needed. Use `--yes` to
select every displayed group without prompting. For a machine dedicated to
RowFrame, `--remove-homebrew` adds a separate group for Homebrew and all
packages installed in its prefix. Selecting it invokes the official Homebrew
uninstaller.
The OS package manager, separately installed Swift toolchains, shared mkcert
CAs used by earlier setups, external databases, and browser trust you added
on other machines are managed separately. [Homebrew uninstall reference](https://docs.brew.sh/FAQ#how-do-i-uninstall-homebrew)

### Fresh Ubuntu setup

The Linux bootstrap supports Ubuntu 24.04 and 26.04.1. Run it as a regular user with
`sudo` access and internet access. If you need Git before cloning, run
`sudo apt update` and `sudo apt install git`. Setup installs the remaining
system packages, Homebrew, and the selected engine. On Ubuntu 26.04, setup
reuses a supported Swift on `PATH` or installs the native toolchain with
Swiftly. The default Swiftly directory for that install is
`${XDG_DATA_HOME:-$HOME/.local/share}/swiftly-ubuntu-26.04`.

For another distribution,
install the tools for your OS and use the manual [HTTPS launcher](#launch-over-https-and-sign-in)
with the [MySQL fixture](#local-mysql-fixture) or the
[PostgreSQL connection and store setup](#use-a-postgresql-report-store).
[Homebrew on Linux](https://docs.brew.sh/Homebrew-on-Linux) · [Swift on Linux](https://www.swift.org/install/linux/)

Linux users verify the fresh-install flow on their machine. Run the quickstart
for your engine, check HTTPS and sign-in in your browser, run and save a pivot,
then stop and restart setup and reopen the saved report. Ubuntu CI covers the
app build and HTTPS shell separately. If a browser needs a separate trust
import, use its certificate settings or the [client trust instructions](#trust-the-rowframe-certificate-on-the-client).

### Run database checks with the managed fixture

Use `bash setup-local.sh mysql --database-only` or
`bash setup-local.sh postgres --database-only` to keep just the managed
database running. The command writes `.rowframe/launch.env` with settings for
another Bash terminal and removes it at shutdown. Source the file from the
checkout while setup is running. For example, after building the Debug service,
check MySQL in that second terminal.

```sh
. .rowframe/launch.env
bash Database/check-local.sh
```

To check PostgreSQL directly, use its generated reader password from
`.rowframe/postgres/reporting-password` when `psql` prompts. Expect five rows
totaling `734.35` on the original sample.

```sh
. .rowframe/launch.env
PGSSLROOTCERT="$ROWFRAME_POSTGRES_REPORT_STORE_CA" \
  "$POSTGRES_BIN_DIR/psql" -X -W \
  "host=localhost hostaddr=127.0.0.1 port=$ROWFRAME_POSTGRES_REPORT_STORE_PORT dbname=rowframe_fixture user=rowframe_query sslmode=verify-full sslnegotiation=direct" \
  -c 'SELECT count(*), sum(line_amount) FROM rowframe_fixture.approved_order_details;'
```

### Restore the managed PostgreSQL connection

Setup selects PostgreSQL for Test when that workspace has no saved connection.
To switch Test back to the sample database, sign in as **Fixture Test
administrator**, open **Connection setup**, and select **PostgreSQL**. Use the
settings below, leave **Approved schemas** empty, and select **Test connection**
and **Save connection**.

| Connection setting | Value |
| --- | --- |
| Connection name | Local PostgreSQL |
| Host and port | `localhost`, `35433` by default |
| Database and Schema | `rowframe_fixture` in both fields |
| TLS trust and credential reference | `local-pg-ca`, `local-pg-reader` |
| Approved views | `rowframe_fixture.approved_order_details` |

If **Sales channel** is missing, check that PostgreSQL is the active reporting
engine in Test. If running a pivot works but saving fails, check the selected
store and its writer settings. PostgreSQL activation is available unless
`ROWFRAME_POSTGRES_ACTIVATION_ENABLED=0` in the launch environment.

## Launch over HTTPS and sign in

With a database already configured, run this from the repository root.

```sh
bash launch-local.sh
```

The launcher installs missing Node dependencies, builds the web client and
service, and starts RowFrame and both fixture issuers in one terminal. It
reuses an existing certificate for `127.0.0.1` or uses installed
[mkcert](https://github.com/FiloSottile/mkcert) to create one when the default
certificate and key are absent. On macOS and Linux desktops, mkcert installs
the CA locally. On headless Linux, the launcher uses the checkout's CA for its
own connections. Import the public CA on the machine running the browser if
needed. The launcher creates the shared development client secret on first use.

`launch-local.sh` uses MySQL for the report store unless
`ROWFRAME_REPORT_STORE_ENGINE` is set. Use `bash launch-local-mysql.sh` or
`bash launch-local-postgres.sh` to select the store by script name. Both take
`--no-open` and use the database connection settings you supply. Each workspace
still selects its reporting connection in **Connection setup**.

When HTTPS is ready, the launcher opens the Development account picker in your
default browser. Choose **Fixture analyst**, then **Continue to RowFrame**.
Open **Order details** in the workspace's dataset browser. Press Ctrl-C in the
terminal to stop both processes. Add `--no-open` to print the URLs without
opening a browser. Use the [workspace chooser](https://127.0.0.1:8443) to pick
**Fixture verification workspace — Test**. **Fixture analyst** can use the
same sales datasets there with a separate set of saved reports.

For live pivots or saved reports, configure the [local MySQL fixture](#local-mysql-fixture)
or a [PostgreSQL connection](#connection-setup-in-the-browser) and the
[PostgreSQL report store](#use-a-postgresql-report-store).

In Development, **Fixture analyst** and **Fixture peer analyst** can see
all published fields and measures. **Fixture restricted analyst** can use
Customer, Row count, and Distinct count of customer in **Order details**.
Both datasets scope this role to Cedar & Coast Outfitters (124) and
Harbor Trail Supply (141). **Workspace member without dataset access**
can sign in and has an empty catalog.

The fixture provider process listens on loopback at `https://127.0.0.1:8444`
for Development and `https://127.0.0.1:8445` for Test. Fixture accounts use
a passwordless account picker. RowFrame sessions expire after one hour or
when Vapor restarts.

To verify session recovery, launch with a shorter development session.

```sh
ROWFRAME_SESSION_LIFETIME_SECONDS=30 bash launch-local.sh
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
`ROWFRAME_OIDC_SECRET_FILE` to share a different file. The launcher detects the
checkout’s mkcert CA for an existing default certificate, with a fallback to
the user's mkcert CA for older setups. For a certificate signed by a
different CA, set `ROWFRAME_OIDC_TRUST_FILE` to its PEM file. The provider
secret and TLS key are local ignored files.

GitHub Actions builds the client and service, runs the core tests, and checks
the HTTPS shell, published schema, fixture sign-in, dataset access, and CSRF
protection on macOS and Linux. The macOS job gates release on both live
database engines and runs the HTTPS smoke test with the optimized service.

## Connect from another computer

Start RowFrame on the server with `--no-open`. On a Mac server, open **System
Settings → General → Sharing → Remote Login** and grant access to your server
account. On Ubuntu, use the [Ubuntu OpenSSH server instructions](https://documentation.ubuntu.com/server/how-to/security/openssh-server/).
Run `whoami` on the server for the account name and get the server's LAN
address from its network settings. On the client, check `ssh -V`. Windows
users can enable the [OpenSSH client](https://learn.microsoft.com/en-us/windows-server/administration/openssh/openssh_install_firstuse),
and Ubuntu or Debian clients can install it with `sudo apt install openssh-client`.

Run this on the client with your server username and LAN address.

```sh
ssh -N -o ExitOnForwardFailure=yes \
  -L 127.0.0.1:8443:127.0.0.1:8443 \
  -L 127.0.0.1:8444:127.0.0.1:8444 \
  -L 127.0.0.1:8445:127.0.0.1:8445 SERVER_USER@SERVER_ADDRESS
```

If SSH prompts about an ED25519 host key, compare the displayed fingerprint
with `ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub` on the server before
accepting. Keep the tunnel open and visit the
[workspace chooser](https://127.0.0.1:8443/). Choose Development for the MySQL
quickstart or Test for the PostgreSQL quickstart. If the page opens but
sign-in fails, check that the tunnel forwards all three ports. If a local
port is occupied, stop the other tunnel or RowFrame session on the client.

### Trust the RowFrame certificate on the client

On the server, verify that the checkout's public CA signed the browser
certificate. For an older setup using a shared mkcert CA, use
`$(mkcert -CAROOT)/rootCA.pem` as the CA path instead.

```sh
openssl verify -CAfile .tls/mkcert/rootCA.pem .tls/localhost.pem
```

Copy only the public `rootCA.pem` to the client using a trusted method. For a
custom browser certificate, use its corresponding public CA. Keep the CA and
server private keys on the server.

- **macOS** · Import the CA using Keychain Access and trust it for SSL.
- **Windows** · Import it for your user with `certutil -user -addstore Root "$HOME\Downloads\rootCA.pem"` in PowerShell, then reopen the browser. [Microsoft certutil reference](https://learn.microsoft.com/en-us/windows-server/administration/windows-commands/certutil)
- **Linux** · Use the browser's certificate settings or the appropriate system trust store. [Ubuntu CA instructions](https://ubuntu.com/server/docs/how-to/security/install-a-root-ca-certificate-in-the-trust-store/) · [Firefox CA guidance](https://support.mozilla.org/en-US/kb/setting-certificate-authorities-firefox)

### Recover the browser certificate

If the checkout's default browser certificate was copied from another machine
and you cannot get its signing CA, stop RowFrame and move the certificate and
key to a private backup directory. Run setup again. With both default paths
empty, the launcher uses mkcert to create a new pair at `.tls/localhost.pem`
and `.tls/localhost-key.pem`. Use the
[client trust instructions](#trust-the-rowframe-certificate-on-the-client) if
you open it from another machine. The database CA files
are under the fixture data directories.

## Debug RowFrame in Xcode

Start the appropriate setup command on the Mac. Once the launcher prints the
ready URL, open [Service/Package.swift](../Service/Package.swift) in Xcode and
choose **Debug → Attach to Process → RowFrameService**. Set a breakpoint in
`start(_ request: Request)` in [PivotRoutes.swift](../Service/Sources/RowFrameService/Pivots/PivotRoutes.swift),
then run a pivot in the browser. For database connections, see
[LocalMySQL.swift](../Service/Sources/RowFrameService/Database/LocalMySQL.swift) or
[LocalPostgres.swift](../Service/Sources/RowFrameService/Database/LocalPostgres.swift).

### Debug service startup

1. Run setup once to prepare the web build, identity dependencies, browser
   certificate, and development client secret. Stop that session before
   starting a second one.
2. Restart the applicable setup command with `--database-only`. Keep the
   terminal open and use the settings from `.rowframe/launch.env` for the
   database environment variables in the Xcode scheme. For an external
   database, use its launcher settings.
3. In the **RowFrameService** scheme, use the **Debug** configuration with
   **Debug executable** enabled. Under **Run → Arguments**, add `serve`,
   `--env`, and `development` as separate launch arguments. Set the custom
   working directory to the checkout root under **Run → Options**.
4. For fixture sign-in, start `node Identity/provider.mjs` from another
   terminal in the checkout. In the scheme, set `ROWFRAME_OIDC_TRUST_FILE` to
   the signing CA's full path. For managed setup, use `.tls/mkcert/rootCA.pem`
   from the checkout. If you configured different browser TLS or OIDC secret
   paths, supply the same settings to Xcode and the provider.
5. Set the startup breakpoint and choose **Product → Run**. Check the Xcode
   console if startup fails and verify the working directory, `Web/dist`, and
   provider terminal if the browser cannot load or sign in.

## Run the release checks

Use MySQL Community Server `26.10.0.1` and PostgreSQL major version `19`.
Check the MySQL version with `mysqld --version-with-update`. Install Swift,
Node.js with npm, and OpenSSL. Use binaries on `PATH` or set `MYSQL_BIN` and
`MYSQLD_BIN` to absolute paths and `POSTGRES_BIN_DIR` to the directory
containing `postgres`, `initdb`, `pg_ctl`, and `psql`. GitHub Actions checks
the SHA-256 of the Oracle archive and installs PostgreSQL 19 with Homebrew.
[MySQL downloads](https://dev.mysql.com/downloads/mysql/) · [Homebrew PostgreSQL 19](https://formulae.brew.sh/formula/postgresql@19)

From the repository root, with the local RowFrame processes stopped, run:

```sh
npm --prefix API ci
npm --prefix Identity ci
npm --prefix Web ci
npm --prefix Web run build
swift build --package-path Service --configuration release --force-resolved-versions
bash Database/check-release.sh
```

On macOS with both database formulae installed through Homebrew,
MySQL's tools are on `PATH`. Point the last command at the PostgreSQL 19
binary directory.

```sh
POSTGRES_BIN_DIR="$(brew --prefix postgresql@19)/bin" \
  bash Database/check-release.sh
```

Each check starts its own disposable fixture. If a local database already
uses a fixture port, set `ROWFRAME_RF15_MYSQL_PORT` or
`ROWFRAME_TEST_POSTGRES_PORT` to an unused port. Any failure stops the gate
with a nonzero exit status.

- The full workspace workflow provisions an empty report store with the
  checked-in schema and migrations, then exercises report creation and live
  refresh. It also compares pivots to direct SQL and tests cancellation,
  timeouts, revoked access, query limits, schema repair, and diagnostic redaction.
- The migration workflow saves current-format reports under the earlier scoped
  schema, applies the SQL files in `Database/migrations` in order, and reapplies
  them. It checks that stored definitions, ownership, and revision timestamps
  survive, then reopens, edits, and refreshes the migrated report against MySQL.
- The PostgreSQL driver workflow verifies TLS, read-only access, exact calculations,
  catalog behavior, cancellation, and reports from both engines on each store.
- The mixed-workspace smoke test starts the optimized HTTPS service with the
  PostgreSQL report store. It activates PostgreSQL in one workspace, keeps
  MySQL active in the other, and uses the same API checks to save, reopen,
  isolate, and refresh both reports against each engine's reference SQL.

Run `bash Database/check-release.sh --mysql-only` for the MySQL checks and
migrations. To rerun an individual check with the normal local HTTPS setup,
use `bash Database/check-workspace-workflow.sh --postgres-driver` or
`bash Database/check-workspace-workflow.sh --mixed-smoke`. The smoke test
uses the debug service by default in this mode. Set `ROWFRAME_MYSQL_VERIFIER`
to select an already built optimized service.

The gate uses the synthetic rehearsal data. Hosted staging and browser
qualification use their own acceptance checks.
[Staging rehearsal and deployment instructions](staging-deployment.md)

## Run the PostgreSQL fixture check

Use PostgreSQL 19 and OpenSSL. On macOS, use the tools from the
[Homebrew PostgreSQL formula](https://formulae.brew.sh/formula/postgresql@19).
Set `POSTGRES_BIN_DIR` once per Terminal and run the checks from the repository root.

```sh
export POSTGRES_BIN_DIR="$(brew --prefix postgresql@19)/bin"
bash Database/check-postgres-fixture.sh
```

If PostgreSQL 19 is already on `PATH`, run the script directly. It starts a
temporary server on `127.0.0.1:35432` with TLS and a read-only reporting role,
checks access to the approved view, then stops the server and removes the
temporary cluster. The reporting login can read the view and has no base-table
read, write, or object creation privileges. Set `ROWFRAME_TEST_POSTGRES_PORT`
to an unused port if needed. The check uses `psql` and leaves the app's
existing server and data directory alone. [RF55 targets and baseline](rf55-postgres-targets.md)

Add `--driver` to run the PostgresNIO integration checks against the same
disposable fixture. The check builds the Swift tests and covers typed binds,
exact numeric results, certificate and hostname checks, startup deadlines,
and live query cancellation and recovery. With the mixed-engine workflow
below, it also exercises a MySQL workspace and a PostgreSQL workspace through
the same dataset and pivot routes. The
PostgreSQL access check uses real fixture workspace memberships and compares
broad, restricted, narrowed, and empty-scope row counts with independent SQL.
It checks field metadata grants and verifies that a policy change invalidates
an earlier result. The catalog and publication checks cover quoted names,
column privileges, unsupported types, pagination, required inputs, the
active source, and revalidation after a grant or column type changes.
The join check compares joined rows with independent SQL and introduces
a duplicate target key after approval to exercise the runtime guard.

```sh
bash Database/check-postgres-fixture.sh --driver
```

Install MySQL with `brew install mysql` if needed for the mixed-engine
checks. The workflow starts a disposable MySQL server and a disposable
PostgreSQL server. The check runs one MySQL workspace and one
PostgreSQL workspace with each report store in turn. It reopens reports in
new sessions, verifies concurrent edits and owner and workspace isolation,
and compares results after changes to each source with independent SQL.
It also checks that earlier jobs, result proofs, and cursors stay invalid
after returning to a previous connection.

```sh
bash Database/check-workspace-workflow.sh --postgres-driver
```

On macOS, run the mixed-workspace browser check after building the web client
and service and configuring local HTTPS. It signs in to both workspaces,
creates and reopens saved reports, and compares **Refresh All** results with
live SQL. It also changes the Test workspace’s active source, temporarily
revokes its PostgreSQL view grant, and verifies that the reports recover.
The two databases are disposable. Choose unused fixture ports if your local
database instances already occupy the defaults.

```sh
bash Database/check-workspace-workflow.sh --postgres-browser=edge
```

Use `--postgres-browser=safari` with Safari Remote Automation enabled and the
local HTTPS certificate trusted by Safari. The check uses the MySQL report
store for both workspaces. The driver check above covers both stores.

For a copied checkout, set `SWIFTPM_BUILD_DIR` to a fresh local directory to
build the test bundle there.

The connector uses PostgreSQL's direct TLS negotiation with the `postgresql`
ALPN. It dials the vetted address and completes certificate and endpoint
verification before PostgresNIO starts authentication. Cancellation uses a
separate verified connection under the same reporting role. [PostgreSQL direct TLS](https://www.postgresql.org/docs/19/libpq-connect.html#LIBPQ-CONNECT-SSLNEGOTIATION)

Development's PostgreSQL fixture supports grouped reports. The restricted
analyst sees rows for customers 124 and 141. The fixture row policy file can
narrow that scope. Pivot queries and result verification use read-only
transactions. [PostgreSQL read-only transactions](https://www.postgresql.org/docs/19/sql-set-transaction.html)

## Configured OIDC rehearsal

Set `ROWFRAME_OIDC_CONFIG_FILE` to an operator-controlled JSON file to enable
configured sign-in. Without the file, the two built-in fixture issuers are
available in development. A non-development launch requires valid configured
settings. `launch-local.sh` continues to run the development workflow.

```json
{
  "appOrigin": "https://rowframe.example",
  "provider": {
    "issuer": "https://identity.example/rowframe",
    "clientID": "rowframe",
    "authorizationEndpoint": "https://identity.example/rowframe/auth",
    "tokenEndpoint": "https://identity.example/rowframe/token",
    "jwksURI": "https://identity.example/rowframe/jwks"
  },
  "clientSecretFile": "/path/to/rowframe-oidc-client-secret",
  "membershipsFile": "/path/to/rowframe-memberships.json",
  "workspaces": [
    {
      "id": "sales-pilot",
      "label": "Sales pilot",
      "environment": "test",
      "restrictedSources": [
        {
          "source": { "schema": "sales", "name": "order_details" },
          "customerColumn": "customer_number",
          "restrictedColumns": ["customer_number", "product_line", "quantity_ordered"]
        }
      ]
    }
  ]
}
```

Use the public HTTPS origin, with a lowercase host and without a path or an
explicit default port. Register that origin followed by `/auth/callback` as the
client redirect URI. Configure authorization code with S256 PKCE,
`client_secret_basic`, and RS256 ID tokens. Copy the issuer and endpoint URLs
exactly as published in the provider's discovery document. Keep the client
secret in its own file. The service uses the platform TLS trust by default.
Set the optional `trustFile` to a PEM CA file for a privately trusted issuer.

The provider's callback must include its issuer by default. For a provider
that omits `iss` in authorization responses, set `requireCallbackIssuer` to
`false` inside `provider`. RowFrame still checks any supplied callback issuer,
the pinned discovery document, and the issuer and audience in the signed
ID token. All signed-in writes require the configured app origin and the
session's CSRF token. [OpenID Connect Core](https://openid.net/specs/openid-connect-core-1_0.html)
· [OpenID Connect Discovery](https://openid.net/specs/openid-connect-discovery-1_0.html)
· [Authorization response issuer](https://www.rfc-editor.org/rfc/rfc9207.html)

### Workspace memberships and source access

Use lowercase workspace IDs of up to 64 characters with letters, digits,
and hyphens. `fixture` and `fixture-test` are reserved for the development
fixture. Configure the provider's exact issuer and verified subject for
each membership. Role names are `administrator`, `broadAnalyst`,
`restrictedAnalyst`, and `viewer`.

```json
[
  {
    "workspace": "sales-pilot",
    "issuer": "https://identity.example/rowframe",
    "subject": "verified-provider-subject",
    "displayName": "Pilot analyst",
    "role": "restrictedAnalyst",
    "customerIDs": ["124", "141"]
  }
]
```

A restricted analyst needs an explicit list of customer IDs as exact unsigned
integer strings. An empty list grants zero rows. A restricted analyst can open
the workspace's configured `restrictedSources` that its connection profile also
approves. Each binding names a readable unsigned MySQL column that contains
the row's customer ID and the readable columns exposed to the role. The
server applies the same row scope to member search, Run, totals, and saved
report refresh. Broad analysts and administrators can discover approved
sources under their workspace's MySQL grants. Viewers have an empty catalog.
Saved reports are private to their workspace, issuer, and subject.

Replace the membership file atomically when grants change. The service
rechecks memberships for active sessions and compares effective permissions
when serving a previous result. An invalid membership file disables
configured workspace access. Restart the service after changing the OIDC
settings or the `restrictedSources` bindings.

Provision a read-only MySQL account for the approved sources and a separate
write account for the report store. Add the workspace's host, address, TLS
trust, and credential reference to the server's MySQL network policy. Supply
the initial profile using the [workspace connection profile instructions](#workspace-connection-profiles)
and `RowFrameService configure-mysql-profile sales-pilot /path/to/profile.json --save`.
Apply the report-store migrations to support verified subjects up to 255
characters.

Build the web app and service, install the Identity dependencies, and use the
local HTTPS certificate for `localhost` and `127.0.0.1`. The sign-in check
starts a disposable provider and service in production mode on loopback
ports 8446 and 8447. Run the live MySQL workspace workflow to compare the
configured broad and restricted results with independent SQL and verify
report isolation and grant changes.

```sh
export ROWFRAME_OIDC_TRUST_FILE="$PWD/.tls/mkcert/rootCA.pem"
export NODE_EXTRA_CA_CERTS="$ROWFRAME_OIDC_TRUST_FILE"
node Identity/check-configured-sign-in.mjs
bash Database/check-workspace-workflow.sh
```

For an existing HTTPS certificate from another CA, use its signing CA path.

## Local MySQL fixture

For a fresh managed setup, follow the [MySQL quickstart](../RowFrameMySQLSetup.md).
For an existing local MySQL server, run these commands from the repository
root. Export `MYSQL_BIN` with the absolute client path if `mysql` is outside
your `PATH`. Provisioning prompts for the server's root password over its
local socket. Reuse the certificate files if `.mysql/tls` already exists.

```sh
bash Database/provision-local.sh
bash Database/make-local-tls.sh .mysql/tls
```

The original synthetic seed represents an outdoor equipment wholesaler. It
generates 51 retail customers across six countries, 24 products in six lines,
307 orders, and 921 order items from January 2024 through February 2025.
Prices and totals are exact USD decimals. The seed uses `sales_*` tables in
`rowframe_fixture` and publishes the two reporting views there. To switch an
existing local installation, stop RowFrame, rerun provisioning, then restart
the app. Saved reports stay in `rowframe_reports`. Reports that refer to old
sample members may need current selections.

The service query account can select the approved views. A separate account
can select, insert, update, and delete only `rowframe_reports.saved_reports`.
Both accounts are restricted to loopback and require TLS. Generated passwords
are kept under the ignored `.mysql` directory.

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
fresh fixture the Camping & Shelter group for Cedar & Coast Outfitters (124)
returns a line amount of `6257.65` across four items. The checks compare the
JSON to direct SQL, reject an unrelated CA, and confirm each account's grant
boundary.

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
  "allowedViews": [{"schema": "rowframe_fixture", "view": "approved_order_details"}]
}
```

Existing profiles and requests without an `engine` use MySQL. Connection
settings and newly saved MySQL profiles include `"engine": "mysql"`.

**Order details** reads `approved_order_details` at one row per order and
product. It exposes Customer, Product line, Customer country, Order date,
Quantity ordered, and Line amount. Line amount is quantity ordered multiplied
by unit price. **Orders** reads `approved_orders` at one row per order. Choose a
Customer input, then optionally put Customer on Rows and Status on Columns.
The input scopes detail, both axis totals, and the grand total.

The default profile in each fixture workspace approves both views. If you
saved a profile that lists the previous fixture views, update its approved
views or reset it to the default. Grant the reporting account `SELECT` on
approved sources only. Saved reports use the separate account configured for
`rowframe_reports.saved_reports`.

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

Every detail cell, subtotal, axis total, and grand total aggregates source
rows at the dataset's declared grain after permissions, joins, inputs, and
filters. Verified joins preserve the base grain. For example, Order details
counts order lines, and Orders counts orders. The service recomputes each
group from its own source rows, so an average uses that group's non-NULL
count and a distinct count counts repeated values once across the group.

| Measure | Eligible rows and calculation | Exact result and rounding | All operands NULL in an existing group | Empty scope, for the grand total |
| --- | --- | --- | --- | --- |
| Sum | Add non-NULL operands. | Decimal at the operand scale, including scale 0 for integer operands. | `null` | `null` |
| Row count | Count every source row. | Integer. | Number of rows in the group | `0` |
| Minimum | Take the smallest non-NULL operand. | Integer or decimal at the operand scale. | `null` | `null` |
| Maximum | Take the largest non-NULL operand. | Integer or decimal at the operand scale. | `null` | `null` |
| Average | Divide the sum of non-NULL operands by their count. | Decimal at the operand scale plus four, capped at 30, with ties away from zero. PostgreSQL uses four places for a numeric operand without a declared scale. | `null` | `null` |
| Distinct count | Count different non-NULL values. Use member IDs for member values and compare text bytewise after conversion to UTF-8. | Integer. | `0` | `0` |
| Weighted ratio | Sum both operands over rows where both are non-NULL, then divide the numerator sum by the denominator sum. | Decimal rounded once to the configured scale from 0 to 30, with ties away from zero. | `null` | `null` |

A weighted ratio also yields `null` when the eligible denominator sums to
zero. A zero numerator with a nonzero denominator yields a numeric zero.
The API carries integers and decimals as exact strings, including trailing
fractional zeros. The grid formats those strings for display and copies their
exact values. Percentage rendering shifts the decimal point two places.
For wide decimal sums, averages, and ratio components, the planner requests
sorted grouping to avoid clipping in MySQL's temporary decimal accumulators.
[MySQL SELECT grouping options](https://dev.mysql.com/doc/refman/8.4/en/select.html)

Each measure declares `validRollups`. The supplied measures support row
totals, column totals, and grand totals. A row total or partial row total
reduces the column axis. A column total or partial column total reduces the
row axis. A subtotal that reduces both axes requires both permissions. The
grand total of a grouped pivot requires its own permission. A pivot with no
axes returns its single aggregate as a detail cell at `(0, 0)`.

| Intersection | API result | Grid | Clipboard |
| --- | --- | --- | --- |
| Missing group | No entry for that pair of paths. | `—` | Empty field |
| Numeric zero | Typed value with an exact string such as `"0"` or `"0.00"`. | Formatted number | Exact number string |
| NULL aggregate | `null` for a supported measure in a returned group. | `NULL` | `NULL` |
| Unsupported rollup | `null` for a measure whose rollup permissions exclude that group. Check `hierarchy.measureRollups` on a nested result or `validRollups` in the dataset catalog. | `N/A` | `N/A` |

An empty grouped pivot returns no detail cells and still includes a grand
total in the API. The grid shows **No matching data** for that layout. An
axis-free pivot displays the empty-scope aggregates in its single cell.

Monetary operands use exact decimals. The MySQL and PostgreSQL order details fixtures declare USD. Discovery
recognizes columns such as `line_amount`, `gross_sales`, and `net_sales` as
monetary. A shared measure can name a fixed currency when its source values are
already normalized, or use a readable currency column. A scoped currency column
must contain the same valid three-letter uppercase code on every row in the
filtered scope.
Mixed, missing, or malformed codes fail the pivot. An empty scope keeps its
usual aggregate results and carries no resolved scoped currency code.

To publish a reusable weighted ratio, open **Shared measures** in the
shared dataset definition and choose **Add weighted ratio**. Select an
exact numeric numerator and denominator from that source and choose a
percentage or a named rate unit. Both fields must be readable at the
dataset's row grain. Money fields must pass the same currency check as
other measures and share a currency field when both contain money.
Use a named rate when only one component contains money.

Run `bash Database/check-workspace-workflow.sh` to compare all grouping
levels with direct SQL on the disposable MySQL fixture. The measure checks
cover repeated distinct values across groups, unequal average group sizes,
large decimals, signed rounding ties, empty scopes, and excluded ratio rows.

### Percent of total

In **Connection setup → Shared dataset definitions → Shared measures**, select
a sum or row count, then choose **Add percent of total**. Give the share a label
and choose its base measure, denominator, and quotient decimal places. The
base must stay in the shared definition. A report can select the share on its
own. Order details also offers **Row count as % of grand total**.

| Denominator | Base aggregate used for a cell at row path `r` and column path `c` |
| --- | --- |
| Filtered grand total | `(0, 0)` |
| Same row total | `(r, 0)` |
| Same column total | `(0, c)` |

Zero denotes the empty path for an axis. The same rules apply to detail,
subtotals, and totals. Both aggregates use one snapshot scoped by dataset
inputs, filters, joins, and row grants. The share follows the base measure's
grain, rollup permissions, and currency policy. A missing or NULL aggregate
or a zero denominator returns NULL. The service rounds the quotient once,
with ties away from zero. At scale 4, an API value of `0.1234` displays as
`12.34%`.

Expand, collapse, and **Exclude zeros** change visibility. The displayed shares
and measure-sort values come from the completed result. Refresh recomputes
both aggregates under the current filters and grants.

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
The sample preview shows lower bounds for individual fields. Run checks the actual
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

The automated disposable workflow expands the status dimension for one test
customer to exercise wide estimates, result limits, and member pagination.
The manual browser fixture serves the wholesale sales sample.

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
approved engine, host, port, and IP entries. Entries without an `engine`
authorize MySQL. The connector opens the pinned IP and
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
`rowframe_fixture_test.approved_order_details`, a fixture view containing only the
customer 145 in the disposable fixture. The check activates a Test profile and
cleans up its profile and report.

### Connection setup in the browser

Sign in as **Fixture Development administrator** in Development or **Fixture
Test administrator** in Test. Open **Connection setup**, choose MySQL or
PostgreSQL, and select **Test connection**. The form uses an approved endpoint
for the chosen engine when available. The default ports are 3306 for MySQL and
5432 for PostgreSQL. For PostgreSQL, enter a database and schema separately.
**Save connection** repeats the probe before activating the profile. New
queries and refreshes use the saved profile.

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

### Test and activate a PostgreSQL connection through the API

Use `POST /api/v1/workspaces/{workspaceId}/connection/test` as a workspace
administrator with the normal CSRF header. Set `engine` to `postgresql` and
provide `database` and `schema` separately. Omit `port` to use `5432`. The
probe verifies TLS, checks `USAGE` on the named schema, and requires a readable
source within `allowedSchemas` or `allowedViews`. Each explicitly approved view
must be readable. The test leaves the current connection active. Send the same
profile to `PUT /api/v1/workspaces/{workspaceId}/connection` to probe and
activate it. A competing save returns `409 profile_changed`.

Add a network policy entry with `"engine": "postgresql"`, the exact host and
port, the pinned IP, and the workspace's approved credential and trust
references. Use `ROWFRAME_MYSQL_PROFILE_RESOURCES_FILE` for the server-side
password and CA files. The connection settings response includes the engine
on each approved selection. To run the PostgreSQL fixture pivot after
activation, approve `rowframe_fixture.approved_order_details` in the
`rowframe_fixture` database for a fixture workspace. Use exact database and
schema names. In the browser, quote special names in the approved lists, for
example `"Catalog Sales"."Q4.orders"`. The API takes the names as separate JSON
strings without SQL quoting delimiters. [PostgreSQL schema privileges](https://www.postgresql.org/docs/19/functions-info.html#FUNCTIONS-INFO-ACCESS-TABLE)

### Browse authorized PostgreSQL sources

In **Datasets**, an analyst with unrestricted row access can open PostgreSQL
tables and ordinary views from approved schemas, plus individually approved
ordinary views. The reporting login needs schema `USAGE` and column `SELECT`
access. The field list shows the readable columns, their types, nullability,
and any comments. Readable types that RowFrame does not map are marked as
unsupported. Open **Source fields** above the report builder to see these
details. [PostgreSQL column catalog](https://www.postgresql.org/docs/19/catalog-pg-attribute.html)

`GET /api/v1/datasets` returns up to 50 discovered sources per page. Pass its
`nextCursor` to fetch the following page. A source with more than 256
readable columns returns `catalog_too_large` when opened. Catalog SQL runs in
read-only transactions with a two-second statement timeout.

### Publish a shared PostgreSQL dataset

In **Connection setup → Shared dataset definitions**, select a discovered
PostgreSQL source. Enter a dataset label and row grain, add any field labels,
and select the row counts and numeric sums to share. For monetary sums,
select a readable currency field or specify an approved normalized currency.
Add single-value or range inputs and mark the inputs that reports must supply.
Select **Publish shared definition**. An analyst with unrestricted row
access can open the shared entry in **Datasets** to run a pivot using its
fields, measures, and inputs.

The publication belongs to the configured source. When an analyst opens it,
RowFrame checks the reporting login's current grants and the referenced
columns. If a referenced column is missing, becomes unreadable, or changes
type, update and republish the definition against the current source.
[PostgreSQL column privileges](https://www.postgresql.org/docs/19/sql-revoke.html)

### Review and attach a PostgreSQL join

Select a discovered source in **Shared dataset definitions**, then open
**Join paths**. Review a proposed foreign key or enter a mapping. Confirm
each column pair, the base grain, the direction, and the join type. After
approval, use **Joined fields** to attach the path and choose readable
target fields. Publish the updated shared definition.

Table targets need an applicable primary or unique key over the complete
mapping. PostgreSQL preserves declared key order in review. Included columns
do not count as key columns. Partial, expression, and invalid indexes do
not qualify. Ordinary views require a bounded uniqueness scan.
[PostgreSQL index catalog](https://www.postgresql.org/docs/19/catalog-pg-index.html)

A left join keeps unmatched base rows, including rows with a NULL join key.
The runtime checks for repeated non-NULL target keys using the same
materialized keys as the join. You can place approved joined fields on the
pivot axes. Preserved unmatched rows appear under **Unmatched**. A missing
value on a matched row has a null member ID.

### Run a scoped PostgreSQL pivot

Open **PostgreSQL order details** in the fixture workspace. Put **Customer**
on Rows and **Sales channel** on Columns, then add **Sum of line amount**,
**Average of line amount**, **Amount per unit**, and **Row count**. To
select dates, set the **Order period** input. Both analyst
roles can run this report. The restricted analyst sees only the granted
customers.

PostgreSQL materializes the rows allowed by the row policy, report inputs,
and filters for the duration of a single statement. Every detail group,
subtotal, axis total, and grand total uses those rows. Averages and ratios
use exact components and round the final quotient. Percent-of-total uses
the matching base measure from the same statement. The result includes only detail groups
present in the selected data. A null channel appears as a detail member.
When no rows match a two-axis report, the result has no detail cells and the
grand total has a null sum and zero row count. A measure configured with a
currency field requires one valid currency code throughout the selected rows,
including when the report groups by currency. To publish weighted ratios and
percentages, use **Shared measures** in the PostgreSQL shared dataset form.
[PostgreSQL aggregate functions](https://www.postgresql.org/docs/19/functions-aggregate.html)

### Search and estimate PostgreSQL fields

Member search and field estimates apply the signed-in user's row scope and
the current report inputs. The member picker returns cursor-based pages.
An empty search lists members in source-key order, with null first and
text sorted bytewise. A blank is the empty string. Whitespace-only text and
real nulls are distinct values. PostgreSQL fixed-width character columns
follow their SQL padding rules. Members that share a label keep their own
IDs. Search matches substrings of the label or key using Unicode case
folding and canonical normalization in UTF-8 databases. Spelling with and
without accents remains distinct. Use **Is null** or **Is blank** to filter
scalar fields directly.

Under **Field estimates**, choose up to eight axis fields. RowFrame samples
up to 1,000 accessible rows under a one-second budget and counts distinct
members, including one member for null when present. These counts are sample
estimates. [PostgreSQL Unicode string functions](https://www.postgresql.org/docs/19/functions-string.html)

### Configure PostgreSQL date buckets

Date, timestamp, and timestamptz columns offer Gregorian month, quarter,
and year fields. In a shared dataset definition, open **Date buckets** to
set the reporting time zone and choose the fiscal year start month. Fiscal
labels use the year in which the fiscal year ends. Dates use their calendar
day and timestamp without time zone uses its stored local day. RowFrame
converts timestamptz instants to the reporting time zone before taking the
local day. The default zone is UTC. Null and infinite temporal values
have no finite bucket. [PostgreSQL date and time functions](https://www.postgresql.org/docs/19/functions-datetime.html)

### Dataset identity when switching connections

PostgreSQL dataset IDs include the engine and an identifier for the configured
host, port, pinned address, and database. Returning to the same source restores
its dataset IDs. Earlier PostgreSQL fixture and catalog IDs without a source
identifier must be reopened from the catalog. Existing MySQL dataset IDs
continue to resolve on MySQL.

Every successful connection save creates a new activation revision. Jobs,
result proofs, and catalog cursors from an earlier activation expire even
when the same connection is restored. Saved reports keep their original
dataset ID. A report for an inactive connection shows **source unavailable**
in the report picker and can be opened again when its source is active.

## API contract

The [OpenAPI document](../Service/Sources/RowFrameService/Resources/openapi.yaml)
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
In the browser, choose **Order details**, add **Customer** to **Rows** and
**Product line** to **Columns**, then add **Sum of line amount** and **Row count**
to **Values**. Filter Customer to **Cedar & Coast Outfitters** and select
**Run**. Its **Camping & Shelter** cell shows `USD 6,257.65` and `4`. Select **Cancel**
while a pivot is running to stop it and clear the result area.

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
See the [RF32 verification record](rf32-verification.md) for the
browser measurements and reproduction steps.

To run a pivot directly through the API, use the current session's CSRF token with
`POST /api/v1/pivots`. Poll its ID with `GET /api/v1/pivots/{queryId}` or send
`DELETE` with the session's CSRF token to cancel. Use the same optional
`X-RowFrame-Report-Scope` UUID on Run and Refresh for one open report.
A new scoped query supersedes queued or running work in that report scope
and session. Unscoped requests supersede other unscoped work in the session.
Lookup and cancellation use the session that started the query and its
current effective permissions.

The service accepts up to eight concurrent pivot, member-search, and field-preview
reads. Each pivot allows 500 result groups, 100 paths per axis, and 10,000
logical cells. The logical cell count multiplies all row paths, column paths,
and selected measures. The limits include subtotals and totals. Even a sparse
pivot counts empty intersections toward the cell budget.

Run and Refresh check the layout before execution and the actual counts before
returning a result. An over-budget layout returns HTTP 422. A query that exceeds
a limit during collection returns a failed query with the exceeded budget and
its lower bound. A failed refresh keeps the timestamped last successful grid
after the service reconfirms access. Use the builder's filter, coarser date
bucket, or move-to-Rows action when available, then run and save the edited
report to refresh it with the narrower scope.

MySQL applies a two-second execution limit and a two-second metadata-lock
wait limit. PostgreSQL pivots and member searches use a two-second statement
limit and a one-second lock wait limit. PostgreSQL field profiles use one
second for the statement and half a second for lock waits. RowFrame reports
either limit as `query_timeout` for pivots and caps a running pivot at six
seconds. Member search returns up to 100 members per
page. Use the next cursor in the same session and search while permissions
remain current. [PostgreSQL statement and lock timeouts](https://www.postgresql.org/docs/19/runtime-config-client.html)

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
null aggregate values. Both engines compute detail, subtotals, and totals
with one statement over the same authorized, filtered row set.
See the [MySQL grouping benchmark](rf43-grouping-benchmark.md) for the
strategy comparison, selection decision, and reproduction steps.

Cancellation marks the API result cancelled immediately. MySQL uses a second
connection to send `KILL QUERY`, then closes the prepared statement and
connection. PostgreSQL uses a separate TLS connection with the same reporting
role to terminate the dedicated backend. The control query checks the backend's
process ID, start time, database, and role. RowFrame discards the work
connection and keeps the statement and lock limits as a fallback. It also
closes a PostgreSQL connection that exceeds its transport deadline.
[PostgreSQL backend signaling](https://www.postgresql.org/docs/19/functions-admin.html#FUNCTIONS-ADMIN-SIGNAL)

Before publishing a completed pivot, RowFrame checks that the connection,
dataset, and permissions still match those used to start the job. A late
result from a replaced connection is discarded even when no browser poll
arrives during the query.

### Verify a completed pivot result

When the job response first reports `completed`, keep its `resultProof` with
the query ID and the exact pivot definition used for that run. Send the proof
and definition to `POST /api/v1/pivots/{queryId}/verify-result` with the
original session cookie and CSRF token. A `204` confirms that the same session
still has access to the result it already holds. Its
`X-RowFrame-Result-Proof-TTL-Ms` header gives the remaining proof lifetime.
The service checks current dataset, connection, and row permissions. It
returns no rows and leaves query execution and the completed-job cache untouched.

The proof lasts for up to 30 minutes from completion, bounded by the active
browser session. Verification requires the original definition and session,
the current dataset and connection revisions, and the same effective access.
After a failed Refresh or Refresh All, the browser checks the proof and
current saved-report access before showing the previous grid with its original
timestamp. A retained grid clears when the proof expires.

### Pivot diagnostics

Each accepted Run or Refresh writes a `Pivot diagnostics` JSON record with
the server-generated `request_id`, `query_id`, operation, and `planning_ms`.
Use the `X-Request-ID` response header or the query ID from the response to
find the record. A successful Cancel request logs its own request ID and the
same query ID. The terminal record uses the original Run or Refresh request ID
and includes `execution_ms`, status, and a fixed reason code when applicable.
Execution time runs from the start of work until the result becomes terminal.
A query cancelled while queued has zero execution time.

Successful queries record group count, row and column path counts, and logical
cells, including subtotals and totals. The records carry only these IDs, counts,
timings, and outcomes. Raw HTTP, MySQL, and PostgreSQL driver traces are
disabled to keep credentials, cookies, input and filter values, and result
rows out of logs.

Run `bash Database/check-workspace-workflow.sh` to verify pivots, customer
permissions, cancellation, and timeouts against disposable MySQL data. Use
`bash Database/check-workspace-workflow.sh --postgres-driver` for PostgreSQL
statement, lock, and service deadlines, result budgets, backend cleanup,
diagnostic redaction, and results that arrive after a connection change.

For live permission changes, a development service can read
`ROWFRAME_FIXTURE_ROW_POLICY_FILE`. The JSON file maps workspace IDs to account
subjects and arrays of customer numbers encoded as strings. An empty array
grants zero rows. Overrides narrow the restricted analyst's assigned scope.

For PostgreSQL, use a key in the form `<workspace>:postgresql:<source-id>`.
The source ID is the component after `postgres-published.` or
`postgres-source.` in the dataset ID. A legacy workspace override still
limits access. PostgreSQL requests from that account see zero rows until a
matching source override is present, then use the intersection of both grants.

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

**Connection setup** shows the active reporting engine while you edit a
connection. If a profile change makes a saved report’s source unavailable,
RowFrame clears its grid and marks it **Source unavailable**. **Refresh All**
skips that report until you restore the original connection.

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

Each RowFrame service uses one report store for every workspace, including
workspaces that use different reporting engines. Saving writes the definition
to the store. Refresh runs that definition on the workspace's active
reporting connection using the approved read-only credential.

MySQL is the default. Set `ROWFRAME_REPORT_STORE_ENGINE=mysql` to select it
explicitly. `ROWFRAME_MYSQL_HOST`, `ROWFRAME_MYSQL_PORT`, and
`ROWFRAME_MYSQL_CA` configure the MySQL store's endpoint and TLS trust.
`ROWFRAME_MYSQL_REPORT_PASSWORD_FILE` supplies the password for
`rowframe_report_store`, which needs read and write access to
`rowframe_reports.saved_reports`.

The disposable workflow verifies report refresh against SQL, versioned
settings, concurrent writes, report actions, and isolation across owners and
workspaces. For a manual refresh check, run the workflow with `--browser` and
use its printed environment settings with
`bash Database/check-browser-refresh.sh`. The script temporarily adds a
`0.05` Camping & Shelter item for customer 124 and removes it after the refresh.

### Use a PostgreSQL report store

Run the following in `psql` as a database administrator from the repository
root, starting in the `postgres` database. The schema belongs to the
administrator. The application login gets access to the saved-report table.

```sql
CREATE ROLE rowframe_report_store LOGIN;
\password rowframe_report_store
CREATE DATABASE rowframe_reports;
REVOKE ALL ON DATABASE rowframe_reports FROM PUBLIC;
GRANT CONNECT ON DATABASE rowframe_reports TO rowframe_report_store;
\connect rowframe_reports
\i Database/postgres-report-store.sql
GRANT USAGE ON SCHEMA rowframe_reports TO rowframe_report_store;
GRANT SELECT, INSERT, UPDATE, DELETE ON rowframe_reports.saved_reports TO rowframe_report_store;
```

Configure PostgreSQL 19 with TLS and a `hostssl` rule allowing
`rowframe_report_store` to connect only to `rowframe_reports` from the RowFrame
service address. Give the report writer a separate password and keep it in a
file readable only by the RowFrame service account. Use a host that matches
the server certificate and specify the numeric address to dial.

```sh
export ROWFRAME_POSTGRES_REPORT_STORE_HOST=localhost
export ROWFRAME_POSTGRES_REPORT_STORE_ADDRESS=127.0.0.1
export ROWFRAME_POSTGRES_REPORT_STORE_PORT=5432
export ROWFRAME_POSTGRES_REPORT_STORE_CA=/absolute/path/to/postgres-ca.pem
export ROWFRAME_POSTGRES_REPORT_STORE_PASSWORD_FILE=/absolute/path/to/report-store-password
bash launch-local-postgres.sh
```

The port defaults to `5432`. This setup starts with an empty saved-report
library. To reopen reports saved in MySQL, restart with
`bash launch-local-mysql.sh` and the original MySQL store settings.

### Use PostgreSQL with a MySQL report store

Use this setup to try PostgreSQL in the Test workspace and keep the existing
MySQL saved-report library. Each workspace keeps its own data connection.

Stop any running RowFrame launcher. To use the managed MySQL fixture and its
saved-report library, run both managed databases in one terminal.

```sh
bash setup-local.sh mixed
```

To use an [existing MySQL server](#local-mysql-fixture), keep it running and
pass the same MySQL host, port, CA, and password file settings you use for its
standalone launcher. If the MySQL host is a name, set
`ROWFRAME_LOCAL_MYSQL_ADDRESS` to the numeric address for the fixture network
policy. For manually maintained workspace profiles and policies, use
[database-only mode](#run-database-checks-with-the-managed-fixture) and merge
the generated PostgreSQL entries into your own files before launching RowFrame.

```sh
bash setup-local.sh mixed --existing-mysql
```

Setup selects PostgreSQL in Test when there is no saved connection and uses
the MySQL sample connection in Development. Reports saved in either workspace
go into the selected MySQL store. [Check the Test workspace](../RowFramePosgreSQLSetup.md#connect-the-test-workspace)

## Desktop browser targets

Release acceptance covers the current stable Safari and Microsoft Edge on
macOS. See the [RF45 release targets](rf45-pilot-and-release-targets.md#desktop-and-performance-targets)
for the installed baseline and performance cases. The
[RF08 verification record](rf08-verification.md) documents the earlier fixture.

Run `bash Database/check-workspace-workflow.sh` after building RowFrame and
configuring local HTTPS to verify sign-in, permissions, and connection setup
against a disposable MySQL fixture. Install the API tools with
`npm --prefix API ci` before running the workflow. On macOS, add `--browsers`
to run Safari and Microsoft Edge or use `--browser` to keep the fixture
open for manual testing. The desktop check covers keyboard search, a source
on a later catalog page, focus and draft retention, and workspace and role
access. It also compares keyboard and pointer placement, checks rejected
moves, and matches a swapped pivot to MySQL. The [RF37 verification record](rf37-verification.md)
reports the current browser workflow, accessibility checks, and renderer benchmark.
The [RF25 verification record](rf25-verification.md) covers earlier discovery checks.
The [RF15 verification record](rf15-verification.md) has the manual session
recovery and connection setup checks.
