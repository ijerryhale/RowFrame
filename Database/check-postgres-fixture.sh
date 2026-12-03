#!/usr/bin/env bash

#
#  check-postgres-fixture.sh
#  RowFrame
#
#  Copyright (c) 2026 Jerry Hale.
#
#  This file is part of RowFrame and is licensed under the GNU Affero
#  General Public License, version 3 only. See LICENSE for the full text.
#
#  SPDX-License-Identifier: AGPL-3.0-only
#

set -euo pipefail
umask 077
cd "$(dirname "${BASH_SOURCE[0]}")/.."

if [[ $# -gt 1 ]]; then
    printf 'Usage: bash Database/check-postgres-fixture.sh [--driver|--mixed-smoke|--grouping-benchmark|--qualify-mixed|--browser=safari|--browser=edge]\n' >&2
    exit 2
fi
case ${1:-} in
    ''|--driver|--mixed-smoke|--grouping-benchmark|--qualify-mixed|--browser=safari|--browser=edge) ;;
    *) printf 'Unknown PostgreSQL fixture mode: %s\n' "$1" >&2; exit 2 ;;
esac
with_report_store=false
if [[ ${1:-} == --driver || ${1:-} == --mixed-smoke ]]; then
    with_report_store=true
fi

bin=${POSTGRES_BIN_DIR:-}
if [[ -z "$bin" ]]; then
    if ! initdb=$(command -v initdb); then
        printf 'Set POSTGRES_BIN_DIR or put PostgreSQL 19 tools on PATH.\n' >&2
        exit 1
    fi
    bin=$(dirname "$initdb")
fi
for tool in postgres initdb pg_ctl psql; do
    if [[ ! -x "$bin/$tool" ]]; then
        printf 'Missing PostgreSQL tool: %s/%s\n' "$bin" "$tool" >&2
        exit 1
    fi
done
server_version=$("$bin/postgres" --version)
case "$server_version" in
    'postgres (PostgreSQL) 19.'*) ;;
    *) printf 'Expected PostgreSQL 19, found %s.\n' "$server_version" >&2; exit 1 ;;
esac

port=${ROWFRAME_TEST_POSTGRES_PORT:-35432}
if [[ ! "$port" =~ ^[1-9][0-9]{0,4}$ ]] || (( port > 65535 )); then
    printf 'ROWFRAME_TEST_POSTGRES_PORT must be a TCP port from 1 to 65535.\n' >&2
    exit 1
fi

# A short private path also keeps the Unix socket within macOS's path limit.
work=$(mktemp -d /tmp/rowframe-postgres.XXXXXX)
data="$work/data"
cleanup() {
    if "$bin/pg_ctl" -D "$data" status >/dev/null 2>&1; then
        if ! "$bin/pg_ctl" -D "$data" -s -w -t 15 -m fast stop; then
            printf 'Could not stop the fixture. Its files are in %s.\n' "$work" >&2
            exit 1
        fi
    fi
    rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

unset PGHOSTADDR PGSERVICE PGOPTIONS PGPASSWORD
"$bin/initdb" -D "$data" --username=rowframe_fixture_admin --no-locale --encoding=UTF8 \
    --auth-local=trust --auth-host=scram-sha-256 > "$work/initdb.log" 2>&1 ||
    { cat "$work/initdb.log" >&2; exit 1; }
bash Database/make-local-tls.sh "$work/tls" 'RowFrame PostgreSQL Fixture CA' > "$work/tls.log" 2>&1 ||
    { cat "$work/tls.log" >&2; exit 1; }
cp "$work/tls/server-cert.pem" "$data/server.crt"
cp "$work/tls/server-key.pem" "$data/server.key"

cat >> "$data/postgresql.conf" <<CONFIG
listen_addresses = '127.0.0.1'
port = $port
unix_socket_directories = '$work'
ssl = on
CONFIG
cat > "$data/pg_hba.conf" <<'CONFIG'
# The administrator uses the Unix socket in the private fixture directory.
local   all               rowframe_fixture_admin                         trust
hostssl rowframe_fixture  rowframe_query          127.0.0.1/32           scram-sha-256
CONFIG
if "$with_report_store"; then
    printf 'hostssl rowframe_reports rowframe_report_store 127.0.0.1/32 scram-sha-256\n' >> "$data/pg_hba.conf"
fi

"$bin/pg_ctl" -D "$data" -s -w -t 15 -l "$work/postgresql.log" start ||
    { cat "$work/postgresql.log" >&2; exit 1; }

psql=("$bin/psql" -X -w -q -v ON_ERROR_STOP=1)
admin=("${psql[@]}" -h "$work" -p "$port" -U rowframe_fixture_admin)
"${admin[@]}" -d postgres -c 'CREATE DATABASE rowframe_fixture;'
"${admin[@]}" -d rowframe_fixture -f Database/postgres-fixture.sql
password=$(openssl rand -hex 32)
printf "ALTER ROLE rowframe_query PASSWORD '%s';\n" "$password" | "${admin[@]}" -d rowframe_fixture
printf 'localhost:%s:rowframe_fixture:rowframe_query:%s\n' "$port" "$password" > "$work/pgpass"
printf '%s\n' "$password" > "$work/reporting-password"
unset password

connection="host=localhost hostaddr=127.0.0.1 port=$port dbname=rowframe_fixture user=rowframe_query"
connection+=" passfile=$work/pgpass connect_timeout=5"
reporting=("${psql[@]}" -At -d "$connection sslmode=verify-full sslrootcert=$work/tls/ca.pem")

tls=$("${reporting[@]}" -c 'SELECT ssl FROM pg_stat_ssl WHERE pid = pg_backend_pid();')
totals=$("${reporting[@]}" -c 'SELECT count(*), sum(line_amount),
    count(*) FILTER (WHERE customer_number IN (124, 141)),
    sum(line_amount) FILTER (WHERE customer_number IN (124, 141))
    FROM rowframe_fixture.approved_order_details;')
privileges=$("${reporting[@]}" -c "SELECT has_any_column_privilege('rowframe_fixture.sales_order_items', 'SELECT'),
    has_table_privilege('rowframe_fixture.approved_order_details', 'INSERT, UPDATE, DELETE, TRUNCATE'),
    has_schema_privilege('rowframe_fixture', 'CREATE') OR has_schema_privilege('public', 'CREATE'),
    has_database_privilege(current_database(), 'CREATE, TEMPORARY');")
if [[ "$tls" != t || "$totals" != '5|734.35|4|675.35' || "$privileges" != 'f|f|f|f' ]]; then
    printf 'Unexpected fixture result: TLS=%s totals=%s base-read/view-write/schema-create/db-create-or-temp=%s\n' "$tls" "$totals" "$privileges" >&2
    exit 1
fi
if "${psql[@]}" -d "$connection sslmode=disable" -c 'SELECT 1;' > "$work/plaintext.log" 2>&1; then
    printf 'The reporting account accepted a connection without TLS.\n' >&2
    exit 1
fi

printf 'Verified %s on loopback port %s.\n' "$server_version" "$port"
printf 'Approved view over verified TLS: 5 rows totaling 734.35. Restricted SQL reference: 4 rows totaling 675.35.\n'
printf 'Base-table reads, view writes, object creation, and plaintext connections denied.\n'

export ROWFRAME_TEST_POSTGRES_FIXTURE="$work" ROWFRAME_TEST_POSTGRES_PORT="$port" ROWFRAME_TEST_POSTGRES_PSQL="$bin/psql"
if [[ ${1:-} == --grouping-benchmark || ${1:-} == --qualify-mixed ]]; then
    "${admin[@]}" -d rowframe_fixture -f Database/postgres-benchmark-fixture.sql
    if [[ $1 == --grouping-benchmark ]]; then
        node --input-type=module -e 'import { benchmarkPostgresGrouping, postgresBenchmarkSQL } from "./Database/postgres-grouping-benchmark.mjs"; benchmarkPostgresGrouping(postgresBenchmarkSQL);'
    else
        node Identity/check-staging.mjs "${ROWFRAME_TEST_STAGING_WORK:?Run the mixed release qualification.}" --qualify-mixed
    fi
fi
if [[ ${1:-} == --browser=* ]]; then
    node Database/check-mixed-browser.mjs "${1#*=}"
fi

if "$with_report_store"; then
    "${admin[@]}" -d postgres -c 'CREATE DATABASE rowframe_reports;'
    writer_password=$(openssl rand -hex 32)
    printf "CREATE ROLE rowframe_report_store LOGIN PASSWORD '%s';\n" "$writer_password" | "${admin[@]}" -d postgres
    printf '%s\n' "$writer_password" > "$work/report-store-password"
    unset writer_password
    "${admin[@]}" -d rowframe_reports -f Database/postgres-report-store.sql
    "${admin[@]}" -d rowframe_reports <<'SQL'
REVOKE ALL ON DATABASE rowframe_reports FROM PUBLIC;
GRANT CONNECT ON DATABASE rowframe_reports TO rowframe_report_store;
GRANT USAGE ON SCHEMA rowframe_reports TO rowframe_report_store;
GRANT SELECT, INSERT, UPDATE, DELETE ON rowframe_reports.saved_reports TO rowframe_report_store;
SQL
    store_privileges=$("${admin[@]}" -At -d rowframe_reports -c "SELECT
        has_database_privilege('rowframe_query', 'rowframe_reports', 'CONNECT'),
        has_database_privilege('rowframe_report_store', 'rowframe_fixture', 'CONNECT'),
        has_schema_privilege('rowframe_report_store', 'rowframe_reports', 'CREATE'),
        has_table_privilege('rowframe_report_store', 'rowframe_reports.saved_reports', 'TRUNCATE');")
    if [[ "$store_privileges" != 'f|f|f|f' ]]; then
        printf 'Unexpected reporting or report-store privileges: %s\n' "$store_privileges" >&2
        exit 1
    fi
    export ROWFRAME_POSTGRES_REPORT_STORE_HOST=localhost ROWFRAME_POSTGRES_REPORT_STORE_ADDRESS=127.0.0.1
    export ROWFRAME_POSTGRES_REPORT_STORE_PORT="$port" ROWFRAME_POSTGRES_REPORT_STORE_CA="$work/tls/ca.pem"
    export ROWFRAME_POSTGRES_REPORT_STORE_PASSWORD_FILE="$work/report-store-password"
fi

if [[ ${1:-} == --mixed-smoke ]]; then
    ROWFRAME_REPORT_STORE_ENGINE=postgresql node Database/check-mixed-workspaces.mjs
fi

if [[ ${1:-} == --driver ]]; then
    "${admin[@]}" -d rowframe_fixture -f Database/postgres-catalog-fixture.sql
    "${admin[@]}" -d rowframe_fixture -f Database/postgres-join-fixture.sql > "$work/join-fixture.log" 2>&1 ||
        { cat "$work/join-fixture.log" >&2; exit 1; }
    # Compute the API expectations from the base table using the fixture administrator and independent predicates.
    "${admin[@]}" -At -d rowframe_fixture -c 'SELECT count(*),
        count(*) FILTER (WHERE customer_number IN (124, 141)),
        count(*) FILTER (WHERE customer_number = 141),
        count(*) FILTER (WHERE FALSE)
        FROM rowframe_fixture.sales_order_items;' > "$work/row-counts"
    "${admin[@]}" -d rowframe_fixture -c 'CREATE SCHEMA rf58_setup; CREATE SCHEMA rf58_denied; GRANT USAGE ON SCHEMA rf58_setup TO rowframe_query;'
    bash Database/make-local-tls.sh "$work/other-tls" 'RowFrame Untrusted Fixture CA' > "$work/other-tls.log" 2>&1 ||
        { cat "$work/other-tls.log" >&2; exit 1; }
    mysql_port=3306
    if [[ ${ROWFRAME_TEST_MIXED_ENGINES:-} == 1 ]]; then
        : "${ROWFRAME_MYSQL_PORT:?Start the disposable MySQL fixture with --postgres-driver.}"
        mysql_port=$ROWFRAME_MYSQL_PORT
    fi
    printf '[{"host":"127.0.0.1","port":%s,"address":"127.0.0.1"}]\n' "$mysql_port" > "$work/mysql-network.json"
    status=0
    ROWFRAME_MYSQL_HOST=127.0.0.1 ROWFRAME_MYSQL_PORT="$mysql_port" \
        ROWFRAME_MYSQL_PROFILE_DIR="$work/mysql-profiles" ROWFRAME_MYSQL_NETWORK_POLICY_FILE="$work/mysql-network.json" \
        swift test --package-path Service --force-resolved-versions --filter PostgresNIOIntegrationTests > "$work/driver.log" 2>&1 || status=$?

    if grep -Fq -f "$work/reporting-password" -f "$work/report-store-password" -e 'rf68-private-filter-e42d' -e 'rf68-private-result-78a2' \
        -e 'rf68-private-server-error-1c79' "$work/driver.log"; then
        printf 'PostgreSQL driver diagnostics exposed a protected fixture value.\n' >&2
        exit 1
    fi
    cat "$work/driver.log"
    if (( status != 0 )); then exit "$status"; fi
    awk '
        /^RF68 source-change query / { stale = $NF }
        /^RF68 service-deadline query / { deadline = $NF }
        /Pivot diagnostics/ && /"event":"terminal"/ {
            if (match($0, /"query_id":"[a-f0-9-]+"/)) {
                id = substr($0, RSTART + 12, RLENGTH - 13)
                records[id]++
                if ($0 ~ /"reason":"accessChanged"/ && $0 ~ /"status":"cancelled"/) access_changed[id]++
                if ($0 ~ /"reason":"serviceDeadline"/ && $0 ~ /"status":"failed"/) exceeded_deadline[id]++
            }
        }
        END {
            if (stale == "" || deadline == "" || records[stale] != 1 || records[deadline] != 1 ||
                access_changed[stale] != 1 || exceeded_deadline[deadline] != 1) exit 1
        }
    ' "$work/driver.log" || {
        printf 'Expected a service-deadline failure and a discarded late PostgreSQL result in pivot diagnostics.\n' >&2
        exit 1
    }
    printf 'Verified PostgreSQL diagnostic redaction and terminal reasons for a service deadline and replaced connection.\n'

fi
