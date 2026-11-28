#!/usr/bin/env bash
set -euo pipefail
umask 077

repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
private_dir="$repo/.mysql"
mysql_bin=${MYSQL_BIN:-mysql}
mkdir -p "$private_dir"

make_password() {
    if [[ ! -e "$1" ]]; then
        openssl rand -hex 32 > "$1"
    fi
    local password
    password=$(< "$1")
    if [[ ! "$password" =~ ^[0-9a-f]{64}$ ]]; then
        printf 'Invalid fixture password file %s\n' "$1" >&2
        return 1
    fi
    printf '%s' "$password"
}

query_password=$(make_password "$private_dir/query-password")
report_password=$(make_password "$private_dir/report-password")
statements=$(mktemp "$private_dir/provision.XXXXXX")
trap 'rm -f "$statements"' EXIT

cat "$repo/Database/fixture.sql" "$repo/Database/migrations/001-scope-saved-reports.sql" > "$statements"
cat >> "$statements" <<SQL

CREATE USER IF NOT EXISTS 'rowframe_query'@'127.0.0.1' IDENTIFIED BY '$query_password' REQUIRE SSL;
CREATE USER IF NOT EXISTS 'rowframe_report_store'@'127.0.0.1' IDENTIFIED BY '$report_password' REQUIRE SSL;
GRANT SELECT ON rowframe_fixture.approved_order_lines TO 'rowframe_query'@'127.0.0.1';
GRANT SELECT ON rowframe_fixture.approved_order_events TO 'rowframe_query'@'127.0.0.1';
GRANT SELECT, INSERT, UPDATE ON rowframe_reports.saved_reports TO 'rowframe_report_store'@'127.0.0.1';
SQL

"$mysql_bin" --no-defaults --protocol=SOCKET --user=root --password --batch < "$statements"
printf 'Provisioned the fixture schemas and loopback accounts. Password files are in %s.\n' "$private_dir"
