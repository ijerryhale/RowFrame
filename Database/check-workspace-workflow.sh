#!/usr/bin/env bash

#
#  check-workspace-workflow.sh
#  RowFrame
#
#  Copyright (c) 2026 Jerry Hale.
#
#  This file is part of RowFrame and is licensed under the GNU Affero
#  General Public License, version 3 only. See LICENSE for the full text.
#
#  SPDX-License-Identifier: AGPL-3.0-only
#

# Start a disposable MySQL fixture and local services for end-to-end checks.
# The selected mode determines which SQL, API, migration, or browser scenarios run.

set -euo pipefail
umask 077

cd "$(dirname "${BASH_SOURCE[0]}")/.."
unset ROWFRAME_OIDC_CONFIG_FILE
if [[ $# -gt 1 ]]; then
    printf 'Usage: bash Database/check-workspace-workflow.sh [--browser|--browser=safari|--browser=edge|--browsers|--report-migrations|--staging|--pilot-sql|--qualify|--qualify-mixed|--postgres-driver|--mixed-smoke|--postgres-browser=safari|--postgres-browser=edge]\n' >&2
    exit 2
fi
verification_mode=${1:-}
case "$verification_mode" in
    ''|--browser|--browser=safari|--browser=edge|--browsers|--report-migrations|--staging|--pilot-sql|--qualify|--qualify-mixed|--postgres-driver|--mixed-smoke|--postgres-browser=safari|--postgres-browser=edge) ;;
    *) printf 'Unknown verification mode: %s\n' "$verification_mode" >&2; exit 2 ;;
esac

export MYSQL_BIN=${MYSQL_BIN:-mysql}
mysqld_bin=${MYSQLD_BIN:-mysqld}
verifier=${ROWFRAME_MYSQL_VERIFIER:-Service/.build/debug/RowFrameService}
export ROWFRAME_TLS_CERT=${ROWFRAME_TLS_CERT:-"$PWD/.tls/localhost.pem"}
export ROWFRAME_TLS_KEY=${ROWFRAME_TLS_KEY:-"$PWD/.tls/localhost-key.pem"}
export ROWFRAME_WEB_ROOT="$PWD/Web/dist"
export NODE_EXTRA_CA_CERTS=${NODE_EXTRA_CA_CERTS:-${ROWFRAME_OIDC_TRUST_FILE:-"$ROWFRAME_TLS_CERT"}}
export ROWFRAME_OIDC_TRUST_FILE="$NODE_EXTRA_CA_CERTS"
if [[ "$verification_mode" != --postgres-driver ]]; then
    for path in "$verifier" "$ROWFRAME_TLS_CERT" "$ROWFRAME_TLS_KEY" "$NODE_EXTRA_CA_CERTS" Web/dist/index.html; do
        if [[ ! -r "$path" ]]; then
            printf 'Missing %s. Build RowFrame and configure local HTTPS first.\n' "$path" >&2
            exit 1
        fi
    done
    npm --prefix API run check
fi

export ROWFRAME_MYSQL_HOST=127.0.0.1
export ROWFRAME_MYSQL_PORT=${ROWFRAME_RF15_MYSQL_PORT:-33306}
export MYSQLDUMP_BIN=${MYSQLDUMP_BIN:-"$(dirname "$(command -v "$mysqld_bin")")/mysqldump"}
node --input-type=module - "$verification_mode" <<'JS'
import { createServer } from "node:net";
const mode = process.argv[2];
const httpsPorts = mode === "--postgres-driver" ? [] :
  ["--staging", "--pilot-sql", "--qualify", "--qualify-mixed"].includes(mode) ? [8446, 8447] : [8443, 8444, 8445];
const ports = [...httpsPorts, Number(process.env.ROWFRAME_MYSQL_PORT)];
for (const port of ports) {
  if (!Number.isInteger(port) || port < 1 || port > 65535) throw new Error("Invalid fixture port.");
  const server = createServer();
  await new Promise((resolve, reject) => server.once("error", reject).listen(port, "127.0.0.1", resolve));
  await new Promise((resolve) => server.close(resolve));
}
if (new Set(ports).size !== ports.length) throw new Error("Each service needs its own fixture port.");
JS

work=$(mktemp -d "${TMPDIR:-/tmp}/rowframe-workflow.XXXXXX")
database_pid= provider_pid= service_pid=
cleanup() {
    for pid in "$service_pid" "$provider_pid" "$database_pid"; do
        if [[ -n "$pid" ]]; then kill "$pid" 2>/dev/null || true; fi
    done
    wait || true
    rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

if [[ ${ROWFRAME_RF37_BENCHMARK:-0} == 1 ]]; then
    mkdir "$work/web"
    cp -R Web/dist/. "$work/web/"
    for renderer in table virtual; do
        variant="$work/$renderer"
        mkdir "$variant"
        cp -R Web/src Web/tsconfig.json Web/index.html Web/package.json "$variant/"
        ln -s "$PWD/Web/node_modules" "$variant/node_modules"
        node --input-type=module - "$variant/src/reports/PivotTable.tsx" "$renderer" <<'JS'
import assert from "node:assert/strict";
import { readFileSync, writeFileSync } from "node:fs";
const [, , path, renderer] = process.argv;
const source = readFileSync(path, "utf8");
const cutoff = /const semanticCellLimit = \d+;/;
assert.match(source, cutoff);
writeFileSync(path, source.replace(cutoff,
  `const semanticCellLimit = ${renderer === "table" ? "Number.POSITIVE_INFINITY" : "0"};`));
JS
        npm --prefix "$variant" run build
        cp -R "$variant/dist/assets/." "$work/web/assets/"
        cp "$variant/dist/index.html" "$work/web/rf37-$renderer.html"
    done
    export ROWFRAME_WEB_ROOT="$work/web"
fi

export ROWFRAME_OIDC_SECRET_FILE="$work/oidc-client-secret"
export ROWFRAME_MYSQL_CA="$work/tls/ca.pem"
export ROWFRAME_MYSQL_QUERY_PASSWORD_FILE="$work/query-password"
export ROWFRAME_MYSQL_REPORT_PASSWORD_FILE="$work/report-password"
export ROWFRAME_MYSQL_PROFILE_DIR="$work/profiles"
export ROWFRAME_MYSQL_PROFILE_RESOURCES_FILE="$work/resources.json"
export ROWFRAME_MYSQL_NETWORK_POLICY_FILE="$work/network.json"
export ROWFRAME_MYSQL_TEST_ADMIN_CNF="$work/admin.cnf"
export ROWFRAME_FIXTURE_ROW_POLICY_FILE="$work/row-policy.json"
export ROWFRAME_RF12_TEST_POLICY_FILE="$ROWFRAME_FIXTURE_ROW_POLICY_FILE"
mkdir "$work/data" "$ROWFRAME_MYSQL_PROFILE_DIR"
printf '{}\n' > "$ROWFRAME_FIXTURE_ROW_POLICY_FILE"
for file in "$ROWFRAME_OIDC_SECRET_FILE" "$ROWFRAME_MYSQL_QUERY_PASSWORD_FILE" "$ROWFRAME_MYSQL_REPORT_PASSWORD_FILE" "$work/root-password"; do
    openssl rand -hex 32 > "$file"
done
bash Database/make-local-tls.sh "$work/tls" > "$work/tls.log" 2>&1 || { cat "$work/tls.log" >&2; exit 1; }
bash Database/make-local-tls.sh "$work/other" > "$work/other.log" 2>&1 || { cat "$work/other.log" >&2; exit 1; }

root_password=$(< "$work/root-password")
printf "ALTER USER 'root'@'localhost' IDENTIFIED BY '%s';\n" "$root_password" > "$work/init.sql"
printf '[client]\nprotocol=socket\nuser=root\npassword=%s\nsocket=%s/mysql.sock\n' \
    "$root_password" "$work" > "$ROWFRAME_MYSQL_TEST_ADMIN_CNF"
mysql=("$MYSQL_BIN" --defaults-file="$ROWFRAME_MYSQL_TEST_ADMIN_CNF")
"$mysqld_bin" --no-defaults --initialize-insecure --datadir="$work/data" > "$work/mysql-init.log" 2>&1 ||
    { cat "$work/mysql-init.log" >&2; exit 1; }
"$mysqld_bin" --no-defaults --datadir="$work/data" --socket="$work/mysql.sock" --log-error="$work/mysql.log" \
    --pid-file="$work/mysql.pid" --bind-address="$ROWFRAME_MYSQL_HOST" --port="$ROWFRAME_MYSQL_PORT" \
    --mysqlx=OFF --skip-name-resolve --local-infile=OFF --ssl-ca="$ROWFRAME_MYSQL_CA" \
    --ssl-cert="$work/tls/server-cert.pem" --ssl-key="$work/tls/server-key.pem" --init-file="$work/init.sql" &
database_pid=$!
for ((attempt = 0; attempt < 80; attempt++)); do
    if "${mysql[@]}" --execute='SELECT 1' >/dev/null 2>&1; then break; fi
    if ! kill -0 "$database_pid" 2>/dev/null; then tail -20 "$work/mysql.log" >&2; exit 1; fi
    sleep 0.25
done
if [[ -n ${ROWFRAME_TEST_MYSQL_VERSION:-} ]]; then
    actual_version=$("${mysql[@]}" --batch --skip-column-names --execute='SELECT VERSION_WITH_UPDATE()')
    if [[ "$actual_version" != "$ROWFRAME_TEST_MYSQL_VERSION" ]]; then
        printf 'Expected MySQL %s, found %s.\n' "$ROWFRAME_TEST_MYSQL_VERSION" "$actual_version" >&2
        exit 1
    fi
    printf 'Verified MySQL %s.\n' "$actual_version"
fi
"${mysql[@]}" < Database/fixture.sql
"${mysql[@]}" < Database/report-store.sql
if [[ "$verification_mode" == --report-migrations ]]; then
    # Recreate the scoped store before its dataset and subject columns were widened.
    "${mysql[@]}" --execute='ALTER TABLE rowframe_reports.saved_reports
        MODIFY owner_id VARCHAR(64) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
        MODIFY dataset_id VARCHAR(64) CHARACTER SET ascii COLLATE ascii_bin NOT NULL'
else
    for migration in Database/migrations/*.sql; do
        "${mysql[@]}" < "$migration"
    done
fi
"${mysql[@]}" <<SQL
CREATE USER 'rowframe_query'@'127.0.0.1' IDENTIFIED BY '$(< "$ROWFRAME_MYSQL_QUERY_PASSWORD_FILE")' REQUIRE SSL;
CREATE USER 'rowframe_report_store'@'127.0.0.1' IDENTIFIED BY '$(< "$ROWFRAME_MYSQL_REPORT_PASSWORD_FILE")' REQUIRE SSL;
GRANT SELECT ON rowframe_fixture.approved_order_details TO 'rowframe_query'@'127.0.0.1';
GRANT SELECT ON rowframe_fixture.approved_orders TO 'rowframe_query'@'127.0.0.1';
GRANT SELECT, INSERT, UPDATE, DELETE ON rowframe_reports.saved_reports TO 'rowframe_report_store'@'127.0.0.1';
CREATE SCHEMA rowframe_fixture_test;
CREATE SQL SECURITY DEFINER VIEW rowframe_fixture_test.approved_order_details AS
    SELECT * FROM rowframe_fixture.approved_order_details WHERE customer_number = 145;
GRANT SELECT ON rowframe_fixture_test.approved_order_details TO 'rowframe_query'@'127.0.0.1';
CREATE SQL SECURITY DEFINER VIEW rowframe_fixture_test.approved_orders AS
    SELECT * FROM rowframe_fixture.approved_orders WHERE customer_number = 145;
GRANT SELECT ON rowframe_fixture_test.approved_orders TO 'rowframe_query'@'127.0.0.1';
CREATE SCHEMA rowframe_fixture_rf15;
CREATE SQL SECURITY DEFINER VIEW rowframe_fixture_rf15.approved_order_details AS
    SELECT * FROM rowframe_fixture.approved_order_details WHERE order_number <> 1;
GRANT SELECT ON rowframe_fixture_rf15.approved_order_details TO 'rowframe_query'@'127.0.0.1';
CREATE SQL SECURITY DEFINER VIEW rowframe_fixture_rf15.approved_orders AS
    SELECT * FROM rowframe_fixture.approved_orders WHERE order_number <> 1;
GRANT SELECT ON rowframe_fixture_rf15.approved_orders TO 'rowframe_query'@'127.0.0.1';
SQL
"${mysql[@]}" < Database/catalog-fixture.sql
rm "$work/init.sql" "$work/root-password"

case "$verification_mode" in
    --postgres-driver)
        ROWFRAME_TEST_MIXED_ENGINES=1 bash Database/check-postgres-fixture.sh --driver
        exit
        ;;
    --mixed-smoke)
        ROWFRAME_TEST_MIXED_ENGINES=1 ROWFRAME_MYSQL_VERIFIER="$verifier" bash Database/check-postgres-fixture.sh --mixed-smoke
        exit
        ;;
    --staging|--pilot-sql|--qualify|--qualify-mixed)
        bash Service/package-release.sh "$work/releases/initial"
        if [[ "$verification_mode" == --staging ]]; then
            bash Service/package-release.sh "$work/releases/candidate"
        elif [[ "$verification_mode" == --pilot-sql ]]; then
            "${mysql[@]}" < Database/pilot-currency-fixture.sql
        else
            "${mysql[@]}" < Database/grid-benchmark-fixture.sql
            "${mysql[@]}" < Database/grouping-benchmark-fixture.sql
        fi
        if [[ "$verification_mode" == --qualify-mixed ]]; then
            ROWFRAME_TEST_STAGING_WORK="$work" bash Database/check-postgres-fixture.sh --qualify-mixed
        else
            node Identity/check-staging.mjs "$work" "$verification_mode"
        fi
        exit
        ;;
esac

node --input-type=module - "$work" <<'JS'
import { writeFileSync } from "node:fs";
const work = process.argv[2];
const target = { port: Number(process.env.ROWFRAME_MYSQL_PORT), address: "127.0.0.1" };
writeFileSync(process.env.ROWFRAME_MYSQL_NETWORK_POLICY_FILE, JSON.stringify([
  { host: "127.0.0.1", ...target },
  { host: "wrong-name.example", ...target },
  { host: "localhost", ...target, workspaceProfiles: {
    fixture: [{ tlsTrust: "rf13-trusted", secretRef: "rf14-development-only" }],
    "fixture-test": ["rf13-trusted", "rf13-untrusted"].map((tlsTrust) => ({ tlsTrust, secretRef: "rf13-reporting" })),
  } },
]));
const reader = { username: "rowframe_query", passwordFile: process.env.ROWFRAME_MYSQL_QUERY_PASSWORD_FILE };
writeFileSync(process.env.ROWFRAME_MYSQL_PROFILE_RESOURCES_FILE, JSON.stringify({
  secrets: { "rf13-reporting": reader, "rf14-development-only": reader },
  trust: { "rf13-trusted": process.env.ROWFRAME_MYSQL_CA, "rf13-untrusted": work + "/other/ca.pem" },
}));
JS

node Identity/provider.mjs > "$work/provider.log" 2>&1 &
provider_pid=$!
export ROWFRAME_TEST_SERVICE_LOG="$work/service.log"
if [[ "$verification_mode" == --postgres-browser=* ]]; then
    export ROWFRAME_REPORT_STORE_ENGINE=mysql
fi
"$verifier" serve --log trace > "$ROWFRAME_TEST_SERVICE_LOG" 2>&1 &
service_pid=$!
curl_tls=(curl -fsS --cacert "$NODE_EXTRA_CA_CERTS" --retry 8 --retry-connrefused --retry-delay 1 --connect-timeout 2 --max-time 5)
for port in 8444 8445; do
    "${curl_tls[@]}" "https://127.0.0.1:$port/.well-known/openid-configuration" -o /dev/null
done
"${curl_tls[@]}" https://127.0.0.1:8443/api/v1/openapi.yaml | cmp - Service/Sources/RowFrameService/Resources/openapi.yaml
kill -0 "$provider_pid" "$service_pid"

if [[ "$verification_mode" == --report-migrations ]]; then
    node Database/check-reports.mjs --migrations
    exit
fi

if [[ "$verification_mode" == --postgres-browser=* ]]; then
    ROWFRAME_TEST_MIXED_ENGINES=1 bash Database/check-postgres-fixture.sh "--browser=${verification_mode#*=}"
    exit
fi

node Identity/check-sign-in.mjs
node Identity/check-configured-sign-in.mjs --mysql
bash Database/check-local.sh
node Database/check-sales-fixture.mjs
"${mysql[@]}" < Database/report-test-fixture.sql
node Database/check-pivots.mjs
node Database/check-reports.mjs
node Database/check-connection-profiles.mjs
node Database/check-connection-setup.mjs
node Database/check-row-permissions.mjs --saved-profile
node Database/check-published-datasets.mjs
node Database/check-catalog.mjs
node Database/check-discovered-datasets.mjs
"${mysql[@]}" < Database/field-profile-fixture.sql
node Database/check-field-profiles.mjs
"${mysql[@]}" < Database/measure-fixture.sql
node Database/check-aggregations.mjs
tzinfo_bin=${MYSQL_TZINFO_TO_SQL_BIN:-"$(dirname "$(command -v "$mysqld_bin")")/mysql_tzinfo_to_sql"}
zoneinfo_dir=${ROWFRAME_TEST_ZONEINFO_DIR:-/usr/share/zoneinfo}
"$tzinfo_bin" "$zoneinfo_dir/America/New_York" America/New_York | "${mysql[@]}" mysql
"${mysql[@]}" < Database/date-bucket-fixture.sql
node Database/check-date-buckets.mjs
"${mysql[@]}" < Database/join-fixture.sql
node Database/check-joins.mjs
"${mysql[@]}" < Database/joined-pivot-fixture.sql
node Database/check-joined-pivots.mjs
node Database/check-query-diagnostics.mjs

if [[ ${ROWFRAME_GROUPING_BENCHMARK:-0} == 1 ]]; then
    "${mysql[@]}" < Database/grouping-benchmark-fixture.sql
    swift test --package-path Service --filter MySQLGroupingBenchmark
fi

case "$verification_mode" in
    --browser)
        "${mysql[@]}" < Database/fixture.sql
        printf '\nBrowser fixture running at https://127.0.0.1:8443/\n'
        printf 'export MYSQL_BIN=%q\nexport ROWFRAME_MYSQL_TEST_ADMIN_CNF=%q\n' "$MYSQL_BIN" "$ROWFRAME_MYSQL_TEST_ADMIN_CNF"
        read -rp 'Press Enter when browser verification is complete. '
        ;;
    --browsers)
        node Database/check-discovery-browser.mjs safari
        node Database/check-discovery-browser.mjs edge
        ;;
    --browser=*) node Database/check-discovery-browser.mjs "${verification_mode#--browser=}" ;;
esac

node --input-type=module - "$work/service.log" <<'JS'
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
const log = readFileSync(process.argv[2], "utf8");
for (const key of ["ROWFRAME_MYSQL_QUERY_PASSWORD_FILE", "ROWFRAME_MYSQL_REPORT_PASSWORD_FILE"]) {
  assert.ok(!log.includes(readFileSync(process.env[key], "utf8").trim()), "The service trace included a database credential.");
}
console.log("Verified the HTTPS contract and credential-free service trace.");
JS
