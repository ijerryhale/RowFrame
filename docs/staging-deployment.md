# Deploy and verify a RowFrame release

The RF51 target is one RowFrame instance on the maintainer’s Mac over HTTPS,
using configured OIDC and MySQL Community Server `26.10.0.1` with synthetic
data. Keep each release in its own directory. Keep the MySQL data directory,
workspace profiles, configuration, certificates, secrets, and backups outside
those release directories. [RF45 rehearsal targets](rf45-pilot-and-release-targets.md)

## Build and run the local rehearsal

Build the optimized service and web client with the RF50 build commands.
With Microsoft Edge installed on macOS, run the staging rehearsal from the
repository root. [Release build commands](local-development.md#run-the-release-checks)

```sh
MYSQL_BIN=/usr/local/mysql/bin/mysql MYSQLD_BIN=/usr/local/mysql/bin/mysqld \
  bash Database/check-release.sh --staging
```

The rehearsal uses the MySQL client, server, and dump utility from the pinned
installation. It checks the running server’s full version. It starts the
configured OIDC issuer on loopback port `8446`, serves the release on `8447`,
and starts disposable MySQL on `33306`. The command creates temporary TLS and
credentials and removes its fixtures when it finishes.

Edge exercises OIDC sign-in, session expiry, recovery of the same account’s
unsaved draft, access revocation and denied sign-in, account and workspace
switches, and sign-out. The rehearsal also activates MySQL profiles over
verified TLS, checks a saved report against SQL, replaces the running release,
rolls back to the initial release directory, and restores a MySQL backup. Both
release directories use the build under test. The database remains available
across service restarts.

For the Safari and Edge workflow and performance budgets, run the browser
qualification after building the release. [Browser qualification](rf53-browser-qualification.md)

Use the mixed-engine qualification to run the same browser budgets with both
reporting engines and rehearse pausing new PostgreSQL activations.
[Mixed-engine staging qualification](rf73-mixed-staging-qualification.md)

## Prepare the instance

Package the binary, Swift resource bundles, and compiled web assets together.
Use a new destination for each build you deploy.

```sh
bash Service/package-release.sh /absolute/rowframe/releases/BUILD_ID
```

1. Choose the public HTTPS origin, bind address, and port. Install a server
   certificate and key for the origin. Register that origin plus
   `/auth/callback` with the identity provider. Prepare the OIDC JSON with the
   issuer’s exact endpoints, client ID, a private client-secret file, and the
   workspace membership file. Set `trustFile` for an issuer whose CA is
   managed privately. [Configured OIDC and memberships](local-development.md#configured-oidc-rehearsal)
2. Provision a TLS MySQL account with read access to each workspace’s approved
   sources. Record its password-file and CA references in the profile resources
   and approve its host and address in the network policy. Place workspace
   profiles and curated datasets in the durable profile directory. Activate
   each profile through the deployed binary and check the returned TLS version.
   [Connection profile format and policy](local-development.md#workspace-connection-profiles)
3. Provision a persistent `rowframe_reports` database. Use a separate
   `rowframe_report_store` account that requires TLS and has `SELECT`, `INSERT`,
   `UPDATE`, and `DELETE` on `rowframe_reports.saved_reports`. Apply the schema
   and migrations with a database administrator credential. The source accounts
   need only the approved source grants.

Use absolute paths in the configuration and run these commands as the service
account. The example uses direct TLS termination in RowFrame and a loopback
bind for the rehearsal. For a hosted instance, supply the deployment’s bind
address and port and its registered origin in `oidc.json`.

```sh
release=/absolute/rowframe/releases/BUILD_ID
state=/absolute/rowframe/state
export ROWFRAME_WEB_ROOT="$release/web"
export ROWFRAME_TLS_CERT="$state/tls/server-cert.pem"
export ROWFRAME_TLS_KEY="$state/tls/server-key.pem"
export ROWFRAME_OIDC_CONFIG_FILE="$state/oidc.json"
export ROWFRAME_MYSQL_HOST=127.0.0.1 ROWFRAME_MYSQL_PORT=3306
export ROWFRAME_MYSQL_CA="$state/mysql-ca.pem"
export ROWFRAME_MYSQL_REPORT_PASSWORD_FILE="$state/report-password"
export ROWFRAME_MYSQL_PROFILE_DIR="$state/profiles"
export ROWFRAME_MYSQL_PROFILE_RESOURCES_FILE="$state/mysql-resources.json"
export ROWFRAME_MYSQL_NETWORK_POLICY_FILE="$state/mysql-network.json"

"$release/RowFrameService" configure-mysql-profile sales-staging "$state/sales-staging.json" --save
"$release/RowFrameService" serve --env production --hostname 127.0.0.1 --port 8447
```

Use the same environment when restarting the service. Validate
`/api/v1/health`, load the browser UI from the same origin, and sign in as an
authorized user. Open and refresh a saved report. Browser sessions live in
the service process and require a new sign-in after restart. The default
session lifetime is one hour. Set `ROWFRAME_SESSION_LIFETIME_SECONDS` to a
value from `1` to `3600` to shorten it for the instance.

## Back up, migrate, and roll back

Put the administrator connection details in a private MySQL option file.
For TCP, configure `ssl-mode=VERIFY_IDENTITY` and the server CA. To create a
fresh store, run `Database/report-store.sql` with that account before the
migrations. On an existing store, stop the application and create a backup
before applying migrations. Keep the existing release directory and record
its configuration and profile revision alongside the backup.

```sh
umask 077
admin=/absolute/rowframe/state/mysql-admin.cnf
backup=/absolute/rowframe/backups/rowframe-reports-before-release.sql

# Fresh store only
mysql --defaults-file="$admin" < Database/report-store.sql

mysqldump --defaults-file="$admin" --single-transaction --no-tablespaces \
  --set-gtid-purged=OFF --databases rowframe_reports > "$backup"
for migration in Database/migrations/*.sql; do
  mysql --defaults-file="$admin" < "$migration" || exit 1
done
```

Start the new release with the same state paths. Verify health, sign-in,
workspace access, and that a known report reopens and refreshes. When the
previous release supports the migrated schema, stop the candidate, point
`release` and `ROWFRAME_WEB_ROOT` back to the previous directory, and restart.
This preserves reports created or edited since the upgrade. If the database
also needs to roll back, stop the service and restore the pre-release dump
with `mysql --defaults-file="$admin" < "$backup"` before starting the prior
release. Restoring the dump replaces report changes made after the backup.

Hosted staging still needs a host, registered identity provider, and deployed
MySQL instance to run these checks with their actual settings.
