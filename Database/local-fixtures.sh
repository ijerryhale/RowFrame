#!/usr/bin/env bash

# Copyright (c) 2026 Jerry Hale.
# SPDX-License-Identifier: AGPL-3.0-only

# Sourced by setup-local.sh. Data stays in the checkout, sockets in the private run directory.

valid_fixture_port() {
    [[ $1 =~ ^[1-9][0-9]{0,4}$ ]] && (( $1 <= 65535 )) || fail "Invalid fixture port: $1"
    case "$1" in 8443|8444|8445) fail "Port $1 is reserved for RowFrame HTTPS." ;; esac
}

fixture_port() {
    local file=$1 requested=$2 port=${2:-$3}
    if [[ -e $file ]]; then
        port=$(< "$file")
        if [[ -n $requested && $requested != "$port" ]]; then
            fail "This fixture uses port $port. Keep that port to preserve saved workspace connections."
        fi
    fi
    valid_fixture_port "$port"
    printf '%s' "$port"
}

remember_fixture_port() {
    local file=$1 port=$2
    if [[ ! -e $file ]]; then
        printf '%s\n' "$port" > "$file.tmp"
        mv "$file.tmp" "$file"
    fi
}

fixture_password() {
    local file=$1 password
    if [[ ! -e $file ]]; then
        openssl rand -hex 32 > "$file.tmp"
        mv "$file.tmp" "$file"
    fi
    password=$(< "$file")
    [[ $password =~ ^[0-9a-f]{64}$ ]] || fail "Invalid fixture password file: $file"
    printf '%s' "$password"
}

database_client_password() {
    local file=$1 engine=$2 password= confirmation
    if [[ -e $file ]]; then
        password=$(< "$file")
        [[ -n $password && $password != *$'\n'* ]] || fail "Invalid database client password file: $file"
    elif [[ -t 0 ]]; then
        while :; do
            IFS= read -rs -p "$engine password for your database client (Enter to generate): " password ||
                fail 'Could not read the database client password.'
            printf '\n' >&2
            if [[ -z $password ]]; then break; fi
            IFS= read -rs -p 'Confirm password: ' confirmation || fail 'Could not read the database client password confirmation.'
            printf '\n' >&2
            if [[ $password == "$confirmation" ]]; then break; fi
            printf 'Passwords did not match. Try again.\n' >&2
        done
    fi
    if [[ -z $password ]]; then password=$(openssl rand -hex 32); fi
    printf '%s' "$password"
}

finish_database_client_setup() {
    local engine=$1 fixture=$2 port=$3 password=$4
    local file="$fixture/client-password"
    if [[ ! -e $file ]]; then
        printf '%s\n' "$password" > "$file.tmp"
        mv "$file.tmp" "$file"
    fi
    printf '%s database client (read-only)\n  Host: 127.0.0.1\n  Port: %s\n  Database: rowframe_fixture\n  Username: rowframe_inspect\n  TLS CA: %s/tls/ca.pem\n  Password file: %s\n' \
        "$engine" "$port" "$fixture" "$file"
}

fixture_tls() {
    local dir=$1 name=$2 file
    if [[ ! -e $dir ]]; then
        staging_dir=$(mktemp -d "$(dirname "$dir")/initialize.XXXXXX")
        if ! bash Database/make-local-tls.sh "$staging_dir/tls" "$name" > "$staging_dir/tls.log" 2>&1; then
            cat "$staging_dir/tls.log" >&2
            fail "Could not generate fixture certificates in $dir."
        fi
        mv "$staging_dir/tls" "$dir"
        rm "$staging_dir/tls.log"
        rmdir "$staging_dir"
        staging_dir=
    fi
    for file in ca.pem server-cert.pem server-key.pem; do
        [[ -s $dir/$file ]] || fail "Missing fixture TLS file: $dir/$file"
    done
}

configure_mysql_client() {
    local fixture=$1 port=$2 mysql=$3 password sql_password client_password
    password=$(database_client_password "$fixture/client-password" MySQL)
    sql_password=${password//\'/\'\'}
    # Treat backslashes literally in SQL and keep the password out of the command line.
    if ! {
        cat <<'SQL'
SET SESSION sql_mode = 'NO_BACKSLASH_ESCAPES';
CREATE USER IF NOT EXISTS 'rowframe_inspect'@'127.0.0.1' REQUIRE SSL ACCOUNT LOCK;
GRANT SELECT ON rowframe_fixture.sales_customers TO 'rowframe_inspect'@'127.0.0.1';
GRANT SELECT ON rowframe_fixture.sales_order_items TO 'rowframe_inspect'@'127.0.0.1';
GRANT SELECT ON rowframe_fixture.sales_order_statuses TO 'rowframe_inspect'@'127.0.0.1';
GRANT SELECT ON rowframe_fixture.sales_orders TO 'rowframe_inspect'@'127.0.0.1';
GRANT SELECT ON rowframe_fixture.sales_product_lines TO 'rowframe_inspect'@'127.0.0.1';
GRANT SELECT ON rowframe_fixture.sales_products TO 'rowframe_inspect'@'127.0.0.1';
GRANT SELECT, SHOW VIEW ON rowframe_fixture.approved_order_details TO 'rowframe_inspect'@'127.0.0.1';
GRANT SELECT, SHOW VIEW ON rowframe_fixture.approved_orders TO 'rowframe_inspect'@'127.0.0.1';
SQL
        printf "ALTER USER 'rowframe_inspect'@'127.0.0.1' IDENTIFIED BY '%s' REQUIRE SSL ACCOUNT UNLOCK;\n" "$sql_password"
    } | "$mysql" --defaults-file="$work/mysql-admin.cnf" --binary-mode --default-character-set=utf8mb4 \
        --batch --connect-timeout=2 >/dev/null 2>&1; then
        fail 'Could not configure the MySQL client account with that password.'
    fi

    client_password=${password//\\/\\\\}
    client_password=${client_password//\"/\\\"}
    printf '[client]\nuser=rowframe_inspect\npassword="%s"\n' "$client_password" > "$work/mysql-client.cnf"
    "$mysql" --defaults-file="$work/mysql-client.cnf" --protocol=TCP --host=127.0.0.1 --port="$port" \
        --ssl-mode=VERIFY_IDENTITY --ssl-ca="$fixture/tls/ca.pem" --connect-timeout=5 \
        --execute='SELECT order_number FROM rowframe_fixture.sales_order_items LIMIT 0'
    finish_database_client_setup MySQL "$fixture" "$port" "$password"
}

start_local_mysql() {
    local fixture="$state/mysql" port
    local mysql=${MYSQL_BIN:-mysql} mysqld=${MYSQLD_BIN:-mysqld}
    local root_password attempt ready=false
    local init_args=() admin=("$mysql" --defaults-file="$work/mysql-admin.cnf" --batch --connect-timeout=2)
    port=$(fixture_port "$fixture/port" "${ROWFRAME_LOCAL_MYSQL_PORT:-}" 33307)
    command -v "$mysql" >/dev/null && command -v "$mysqld" >/dev/null || fail 'MySQL client or server is missing.'
    mkdir -p "$fixture"
    if [[ -d $fixture/data && ! -s $fixture/root-password ]]; then
        fail "Restore the generated MySQL root password file at $fixture/root-password."
    fi
    root_password=$(fixture_password "$fixture/root-password")
    fixture_tls "$fixture/tls" 'RowFrame Local MySQL CA'
    if [[ ! -d $fixture/data ]]; then
        staging_dir=$(mktemp -d "$fixture/initialize.XXXXXX")
        if ! "$mysqld" --no-defaults --initialize-insecure --datadir="$staging_dir/data" > "$fixture/mysql-init.log" 2>&1; then
            tail -20 "$fixture/mysql-init.log" >&2
            fail 'Could not initialize the MySQL fixture.'
        fi
        mv "$staging_dir/data" "$fixture/data"
        rmdir "$staging_dir"
        staging_dir=
    fi
    printf '[client]\nprotocol=socket\nsocket=%s/mysql.sock\nuser=root\npassword=%s\n' \
        "$work" "$root_password" > "$work/mysql-admin.cnf"
    if [[ ! -e $fixture/root-configured ]]; then
        printf "ALTER USER 'root'@'localhost' IDENTIFIED BY '%s';\n" "$root_password" > "$work/mysql-init.sql"
        init_args=(--init-file="$work/mysql-init.sql")
    fi
    "$mysqld" --no-defaults --datadir="$fixture/data" --socket="$work/mysql.sock" \
        --log-error="$fixture/mysql.log" --pid-file="$fixture/mysql.pid" --bind-address=127.0.0.1 --port="$port" \
        --mysqlx=OFF --skip-name-resolve --local-infile=OFF --require-secure-transport=ON \
        --ssl-ca="$fixture/tls/ca.pem" --ssl-cert="$fixture/tls/server-cert.pem" --ssl-key="$fixture/tls/server-key.pem" \
        ${init_args[@]+"${init_args[@]}"} &
    mysql_pid=$!
    for ((attempt = 0; attempt < 80; attempt++)); do
        if "${admin[@]}" --execute='SELECT 1' >/dev/null 2>&1; then ready=true; break; fi
        if ! kill -0 "$mysql_pid" 2>/dev/null; then break; fi
        sleep 0.25
    done
    if ! "$ready"; then
        if [[ -r $fixture/mysql.log ]]; then tail -20 "$fixture/mysql.log" >&2; fi
        fail "MySQL did not accept connections. See $fixture/mysql.log."
    fi
    touch "$fixture/root-configured"
    rm -f "$work/mysql-init.sql"
    MYSQL_BIN="$mysql" bash Database/provision-local.sh --managed "$work/mysql-admin.cnf" "$fixture"

    export MYSQL_BIN="$mysql" MYSQLD_BIN="$mysqld"
    export ROWFRAME_MYSQL_HOST=127.0.0.1 ROWFRAME_MYSQL_PORT="$port" ROWFRAME_MYSQL_CA="$fixture/tls/ca.pem"
    export ROWFRAME_MYSQL_QUERY_PASSWORD_FILE="$fixture/query-password" ROWFRAME_MYSQL_REPORT_PASSWORD_FILE="$fixture/report-password"
    mkdir -p "$fixture/profiles"
    export ROWFRAME_MYSQL_PROFILE_DIR="$fixture/profiles"
    unset ROWFRAME_MYSQL_NETWORK_POLICY_FILE ROWFRAME_MYSQL_PROFILE_RESOURCES_FILE

    local role password query
    for role in query report; do
        password=$(< "$fixture/$role-password")
        if [[ $role == query ]]; then
            printf '[client]\nuser=rowframe_query\npassword=%s\n' "$password" > "$work/mysql-probe.cnf"
            query='SELECT order_number FROM rowframe_fixture.approved_order_details LIMIT 0'
        else
            printf '[client]\nuser=rowframe_report_store\npassword=%s\n' "$password" > "$work/mysql-probe.cnf"
            query='SELECT id FROM rowframe_reports.saved_reports LIMIT 0'
        fi
        "$mysql" --defaults-file="$work/mysql-probe.cnf" --protocol=TCP --host=127.0.0.1 --port="$port" \
            --ssl-mode=VERIFY_IDENTITY --ssl-ca="$ROWFRAME_MYSQL_CA" --connect-timeout=5 --execute="$query"
    done
    remember_fixture_port "$fixture/port" "$port"
    configure_mysql_client "$fixture" "$port" "$mysql"
    printf 'MySQL fixture ready on 127.0.0.1:%s.\n' "$port"
}

configure_postgres_client() {
    local fixture=$1 port=$2 connection=$3 password sql_password client_password
    shift 3
    password=$(database_client_password "$fixture/client-password" PostgreSQL)
    sql_password=${password//\'/\'\'}
    if ! {
        cat <<'SQL'
BEGIN;
SELECT 'CREATE ROLE rowframe_inspect' WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'rowframe_inspect') \gexec
SET LOCAL standard_conforming_strings = on;
SET LOCAL password_encryption = 'scram-sha-256';
GRANT CONNECT ON DATABASE rowframe_fixture TO rowframe_inspect;
GRANT USAGE ON SCHEMA rowframe_fixture TO rowframe_inspect;
GRANT SELECT ON rowframe_fixture.sales_order_items, rowframe_fixture.approved_order_details TO rowframe_inspect;
SQL
        printf "ALTER ROLE rowframe_inspect LOGIN NOINHERIT NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS PASSWORD '%s';\n" "$sql_password"
        printf 'COMMIT;\n'
    } | "$@" -d rowframe_fixture >/dev/null 2>&1; then
        fail 'Could not configure the PostgreSQL client account with that password.'
    fi

    client_password=${password//\\/\\\\}
    client_password=${client_password//:/\\:}
    printf 'localhost:%s:rowframe_fixture:rowframe_inspect:%s\n' "$port" "$client_password" > "$work/postgres-client.pgpass"
    PGPASSFILE="$work/postgres-client.pgpass" PGSSLROOTCERT="$fixture/tls/ca.pem" \
        "$pg_bin/psql" -Xwq -v ON_ERROR_STOP=1 -d "$connection dbname=rowframe_fixture user=rowframe_inspect" \
        -c 'SELECT order_number FROM rowframe_fixture.sales_order_items LIMIT 0' >/dev/null
    finish_database_client_setup PostgreSQL "$fixture" "$port" "$password"
}

start_local_postgres() {
    local fixture="$state/postgres" port
    local version reader_password writer_password
    pg_bin=${POSTGRES_BIN_DIR:-$pg_bin}
    port=$(fixture_port "$fixture/port" "${ROWFRAME_LOCAL_POSTGRES_PORT:-}" 35433)
    local tool
    for tool in postgres initdb pg_ctl psql; do
        [[ -x $pg_bin/$tool ]] || fail "Missing PostgreSQL tool: $pg_bin/$tool"
    done
    version=$("$pg_bin/postgres" --version)
    [[ $version == 'postgres (PostgreSQL) 19.'* ]] || fail "Expected PostgreSQL 19, found $version."
    mkdir -p "$fixture/profiles"
    fixture_tls "$fixture/tls" 'RowFrame Local PostgreSQL CA'
    if [[ ! -d $fixture/data ]]; then
        staging_dir=$(mktemp -d "$fixture/initialize.XXXXXX")
        if ! "$pg_bin/initdb" -D "$staging_dir/data" --username=rowframe_fixture_admin \
            --no-locale --encoding=UTF8 --auth-local=trust --auth-host=scram-sha-256 > "$fixture/initdb.log" 2>&1; then
            tail -20 "$fixture/initdb.log" >&2
            fail 'Could not initialize the PostgreSQL fixture.'
        fi
        cat >> "$staging_dir/data/postgresql.conf" <<'CONFIG'
listen_addresses = '127.0.0.1'
ssl = on
CONFIG
        cat > "$staging_dir/data/pg_hba.conf" <<'CONFIG'
local   all               rowframe_fixture_admin                        trust
hostssl rowframe_fixture  rowframe_query         127.0.0.1/32           scram-sha-256
hostssl rowframe_reports  rowframe_report_store  127.0.0.1/32           scram-sha-256
CONFIG
        mv "$staging_dir/data" "$fixture/data"
        rmdir "$staging_dir"
        staging_dir=
    fi
    if "$pg_bin/pg_ctl" -D "$fixture/data" status >/dev/null 2>&1; then
        fail "PostgreSQL is already running in $fixture/data. Stop it before starting setup."
    fi
    local client_rule='hostssl rowframe_fixture rowframe_inspect 127.0.0.1/32 scram-sha-256'
    local hba="$fixture/data/pg_hba.conf"
    if ! grep -Fxq "$client_rule" "$hba"; then
        { cat "$hba"; printf '\n%s\n' "$client_rule"; } > "$hba.tmp"
        mv "$hba.tmp" "$hba"
    fi
    cp "$fixture/tls/server-cert.pem" "$fixture/data/server.crt"
    cp "$fixture/tls/server-key.pem" "$fixture/data/server.key"
    chmod 600 "$fixture/data/server.key"
    pg_data="$fixture/data"
    if ! "$pg_bin/pg_ctl" -D "$pg_data" -s -w -t 30 -o "-k $work -p $port" -l "$fixture/postgresql.log" start; then
        tail -20 "$fixture/postgresql.log" >&2
        fail 'Could not start the PostgreSQL fixture.'
    fi

    unset PGHOSTADDR PGSERVICE PGOPTIONS PGPASSWORD
    local admin=("$pg_bin/psql" -X -w -q -v ON_ERROR_STOP=1 -h "$work" -p "$port" -U rowframe_fixture_admin)
    reader_password=$(fixture_password "$fixture/reporting-password")
    writer_password=$(fixture_password "$fixture/report-store-password")
    "${admin[@]}" -d postgres <<'SQL'
SELECT 'CREATE DATABASE rowframe_fixture' WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = 'rowframe_fixture') \gexec
SELECT 'CREATE DATABASE rowframe_reports' WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = 'rowframe_reports') \gexec
SQL
    "${admin[@]}" -d rowframe_fixture <<'SQL'
SELECT to_regclass('rowframe_fixture.approved_order_details') IS NULL AS needs_seed \gset
\if :needs_seed
\i Database/postgres-fixture.sql
\endif
SQL
    printf "ALTER ROLE rowframe_query PASSWORD '%s';\n" "$reader_password" | "${admin[@]}" -d rowframe_fixture
    "${admin[@]}" -d rowframe_reports <<'SQL'
SELECT 'CREATE ROLE rowframe_report_store LOGIN' WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'rowframe_report_store') \gexec
\i Database/postgres-report-store.sql
REVOKE ALL ON DATABASE rowframe_reports FROM PUBLIC;
GRANT CONNECT ON DATABASE rowframe_reports TO rowframe_report_store;
GRANT USAGE ON SCHEMA rowframe_reports TO rowframe_report_store;
GRANT SELECT, INSERT, UPDATE, DELETE ON rowframe_reports.saved_reports TO rowframe_report_store;
SQL
    printf "ALTER ROLE rowframe_report_store PASSWORD '%s';\n" "$writer_password" | "${admin[@]}" -d rowframe_reports

    printf 'localhost:%s:rowframe_fixture:rowframe_query:%s\nlocalhost:%s:rowframe_reports:rowframe_report_store:%s\n' \
        "$port" "$reader_password" "$port" "$writer_password" > "$work/pgpass"
    local connection="host=localhost hostaddr=127.0.0.1 port=$port sslmode=verify-full sslnegotiation=direct connect_timeout=5"
    local probe=("$pg_bin/psql" -X -w -q -v ON_ERROR_STOP=1)
    PGPASSFILE="$work/pgpass" PGSSLROOTCERT="$fixture/tls/ca.pem" "${probe[@]}" \
        -d "$connection dbname=rowframe_fixture user=rowframe_query" -c 'SELECT order_number FROM rowframe_fixture.approved_order_details LIMIT 0' >/dev/null
    PGPASSFILE="$work/pgpass" PGSSLROOTCERT="$fixture/tls/ca.pem" "${probe[@]}" \
        -d "$connection dbname=rowframe_reports user=rowframe_report_store" -c 'SELECT id FROM rowframe_reports.saved_reports LIMIT 0' >/dev/null

    node --input-type=module - "$fixture" "$port" "$mode" <<'JS'
import { randomUUID } from 'node:crypto';
import { existsSync, linkSync, renameSync, unlinkSync, writeFileSync } from 'node:fs';
import { isIP } from 'node:net';

const [dir, port, mode] = process.argv.slice(2);
const refs = { tlsTrust: 'local-pg-ca', secretRef: 'local-pg-reader' };
const targets = [{ engine: 'postgresql', host: 'localhost', port: Number(port), address: '127.0.0.1',
    workspaceProfiles: { 'fixture-test': [refs] } }];
if (mode === 'mixed') {
    const host = process.env.ROWFRAME_MYSQL_HOST ?? '127.0.0.1';
    const address = process.env.ROWFRAME_LOCAL_MYSQL_ADDRESS ?? host;
    const mysqlPort = Number(process.env.ROWFRAME_MYSQL_PORT ?? 3306);
    if (!isIP(address)) throw new Error('Set ROWFRAME_LOCAL_MYSQL_ADDRESS to the numeric address of your MySQL host.');
    if (!Number.isInteger(mysqlPort) || mysqlPort < 1 || mysqlPort > 65535) throw new Error('Invalid ROWFRAME_MYSQL_PORT.');
    targets.push({ engine: 'mysql', host, port: mysqlPort, address });
}
function write(file, value) {
    const path = `${dir}/${file}`;
    writeFileSync(`${path}.tmp`, `${JSON.stringify(value, null, 2)}\n`, { mode: 0o600 });
    renameSync(`${path}.tmp`, path);
}
write('network.json', targets);
write('resources.json', {
    trust: { [refs.tlsTrust]: `${dir}/tls/ca.pem` },
    secrets: { [refs.secretRef]: { username: 'rowframe_query', passwordFile: `${dir}/reporting-password` } },
});

const profile = `${dir}/profiles/fixture-test.json`;
if (process.env.ROWFRAME_POSTGRES_ACTIVATION_ENABLED !== '0' && !existsSync(profile)) {
    const pending = `${profile}.tmp`;
    writeFileSync(pending, `${JSON.stringify({
        engine: 'postgresql', name: 'Local PostgreSQL', host: 'localhost', port: Number(port),
        database: 'rowframe_fixture', schema: 'rowframe_fixture', ...refs,
        allowedSchemas: [], allowedViews: [{ schema: 'rowframe_fixture', view: 'approved_order_details' }],
        activation: randomUUID(),
    }, null, 2)}\n`, { mode: 0o600 });
    // Publish the complete profile without replacing a saved workspace connection.
    try {
        linkSync(pending, profile);
    } catch (error) {
        if (error.code !== 'EEXIST') throw error;
    } finally {
        unlinkSync(pending);
    }
}
JS
    export ROWFRAME_MYSQL_PROFILE_DIR="$fixture/profiles" ROWFRAME_MYSQL_NETWORK_POLICY_FILE="$fixture/network.json"
    export ROWFRAME_MYSQL_PROFILE_RESOURCES_FILE="$fixture/resources.json"
    export POSTGRES_BIN_DIR="$pg_bin"
    export ROWFRAME_POSTGRES_REPORT_STORE_HOST=localhost ROWFRAME_POSTGRES_REPORT_STORE_ADDRESS=127.0.0.1
    export ROWFRAME_POSTGRES_REPORT_STORE_PORT="$port" ROWFRAME_POSTGRES_REPORT_STORE_CA="$fixture/tls/ca.pem"
    export ROWFRAME_POSTGRES_REPORT_STORE_PASSWORD_FILE="$fixture/report-store-password"
    remember_fixture_port "$fixture/port" "$port"
    configure_postgres_client "$fixture" "$port" "$connection" "${admin[@]}"
    printf 'PostgreSQL fixture ready on localhost:%s.\n' "$port"
}
