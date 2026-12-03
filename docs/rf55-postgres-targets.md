# RF55 PostgreSQL target and MySQL baseline

## Local rehearsal

| Item | Target |
| --- | --- |
| PostgreSQL | Major 19 for the first support target. The local fixture was verified with Postgres.app 19.0 on Apple Silicon. |
| Source | `rowframe_fixture.approved_order_details` in database `rowframe_fixture`. It uses the same view name and columns as the MySQL rehearsal, with five independently seeded synthetic rows. |
| Grain and measures | One row per order and product, keyed by `(order_number, product_code)`. Start with row count and sum of `line_amount`, an exact two-place decimal computed from quantity and unit price. The fixture has five rows and a line amount total of `734.35`. |
| Analyst cases | Use all five rows for the broad scope and customers 124 and 141 for the restricted scope. The restricted SQL reference is four rows and `675.35`. RowFrame's workspace row policy is exercised in the later service slices. |
| TLS and credentials | Generate a temporary CA and server certificate for `localhost` and `127.0.0.1`. The reporting login uses SCRAM and `psql` verifies the CA and hostname over loopback. The fixture administrator uses a Unix socket in the private temporary directory. The reporting role has SELECT on the approved view. |
| Pilot topology | Run a synthetic rehearsal on the maintainer's Mac. The first mixed-engine workflow will use one MySQL and one PostgreSQL workspace in one RowFrame instance, with the existing MySQL report store. Hosted staging and the data owner for a real-data pilot are open. |

Run the [PostgreSQL fixture check](local-development.md#run-the-postgresql-fixture-check)
to reproduce the verified TLS read, exact totals, privilege checks, and
plaintext rejection. The check creates and removes its own PostgreSQL cluster.

## Backend boundary

Select the analytics engine at the workspace connection boundary. Keep
dataset metadata, authorization, pivot definitions, and typed results common.
Keep connection setup, driver values, catalog reads, SQL generation, and
error mapping in each engine implementation. Report storage stays a separate
deployment choice. Define the shared interfaces around the MySQL and PostgreSQL
callers as RF56 and RF57 land. A future engine can supply its driver and dialect
at that boundary and run the same API acceptance checks with its own fixture.

## MySQL release baseline

The retained target is MySQL Community Server `26.10.0.1`, using the optimized
RowFrame service and compiled web assets. The MySQL release checks start two
disposable MySQL clusters, one for the workspace workflow and one for the
current-format report migration check. See the
[build and release commands](local-development.md#run-the-release-checks).

```sh
MYSQL_BIN=/usr/local/mysql/bin/mysql MYSQLD_BIN=/usr/local/mysql/bin/mysqld \
  bash Database/check-release.sh --mysql-only
```

On December 3, 2026, both workflows passed from revision `ebf46ef` on
Apple Silicon with macOS 27.2.1, Swift 6.4.2, and Node.js 26.13.1. The
workspace workflow validated 230 API examples, configured sign-in, scoped
SQL and live refresh, cancellation, TLS and grant enforcement, and diagnostic
redaction. The migration workflow applied and reapplied the current report
schema migrations, then reopened, edited, and refreshed a migrated report.
The release gate used a locally rebuilt service and web bundle. Build both
locally before running the gate from a copied checkout.
