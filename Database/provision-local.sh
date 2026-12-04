#!/usr/bin/env bash

#
#  provision-local.sh
#  RowFrame
#
#  Copyright (c) 2026 Jerry Hale.
#
#  This file is part of RowFrame and is licensed under the GNU Affero
#  General Public License, version 3 only. See LICENSE for the full text.
#
#  SPDX-License-Identifier: AGPL-3.0-only
#

# Prompt for MySQL root access over the local socket to seed the persistent fixture,
# apply report migrations, and grant the two loopback accounts their runtime permissions.
# Reuse the passwords in .mysql so the service can authenticate after provisioning.

set -euo pipefail
umask 077

repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
private_dir="$repo/.mysql"
mysql_bin=${MYSQL_BIN:-mysql}
mysql_admin=("$mysql_bin" --no-defaults --protocol=SOCKET --user=root --password)
if [[ $# -ne 0 ]]; then
    if [[ $# -ne 3 || $1 != --managed || ! -r $2 || ! -d $3 ]]; then
        printf 'Usage: bash Database/provision-local.sh [--managed ADMIN_CNF STATE_DIR]\n' >&2
        exit 2
    fi
    mysql_admin=("$mysql_bin" --defaults-file="$2" --protocol=SOCKET)
    private_dir=$3
fi
mkdir -p "$private_dir"

make_password() {
    if [[ ! -e "$1" ]]; then
        openssl rand -hex 32 > "$1.tmp"
        mv "$1.tmp" "$1"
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

cat "$repo/Database/fixture.sql" "$repo/Database/report-store.sql" "$repo"/Database/migrations/*.sql > "$statements"
cat >> "$statements" <<SQL

CREATE USER IF NOT EXISTS 'rowframe_query'@'127.0.0.1' IDENTIFIED BY '$query_password' REQUIRE SSL;
CREATE USER IF NOT EXISTS 'rowframe_report_store'@'127.0.0.1' IDENTIFIED BY '$report_password' REQUIRE SSL;
GRANT SELECT ON rowframe_fixture.approved_order_details TO 'rowframe_query'@'127.0.0.1';
GRANT SELECT ON rowframe_fixture.approved_orders TO 'rowframe_query'@'127.0.0.1';
GRANT SELECT, INSERT, UPDATE, DELETE ON rowframe_reports.saved_reports TO 'rowframe_report_store'@'127.0.0.1';
SQL

"${mysql_admin[@]}" --batch < "$statements"
printf 'Provisioned the fixture schemas and loopback accounts. Password files are in %s.\n' "$private_dir"
