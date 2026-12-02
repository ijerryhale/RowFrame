#!/usr/bin/env bash

#
#  check-local.sh
#  RowFrame
#
#  Copyright (c) 2026 Jerry Hale.
#
#  This file is part of RowFrame and is licensed under the GNU Affero
#  General Public License, version 3 only. See LICENSE for the full text.
#
#  SPDX-License-Identifier: AGPL-3.0-only
#

# Check a provisioned local fixture using the built Swift verifier and MySQL client.
# Compare exact values, reject an unrelated CA, and exercise both runtime accounts’ grants.

set -euo pipefail
umask 077

cd "$(dirname "${BASH_SOURCE[0]}")/.."
mysql_bin=${MYSQL_BIN:-mysql}
verifier=${ROWFRAME_MYSQL_VERIFIER:-Service/.build/debug/RowFrameService}
host=${ROWFRAME_MYSQL_HOST:-127.0.0.1}
port=${ROWFRAME_MYSQL_PORT:-3306}
ca=${ROWFRAME_MYSQL_CA:-.mysql/tls/ca.pem}
query_password=${ROWFRAME_MYSQL_QUERY_PASSWORD_FILE:-.mysql/query-password}
report_password=${ROWFRAME_MYSQL_REPORT_PASSWORD_FILE:-.mysql/report-password}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export ROWFRAME_MYSQL_PROFILE_DIR="$work/default-profiles"

write_client_config() {
    local password
    password=$(< "$2")
    if [[ ! "$password" =~ ^[0-9a-f]{64}$ ]]; then
        printf 'Expected a generated fixture password in %s\n' "$2" >&2
        return 1
    fi
    printf '[client]\nuser=%s\npassword=%s\n' "$1" "$password" > "$3"
}

write_client_config rowframe_query "$query_password" "$work/query.cnf"
write_client_config rowframe_report_store "$report_password" "$work/report.cnf"
options=(--protocol=TCP --connect-timeout=5 --host="$host" --port="$port"
    --ssl-mode=VERIFY_IDENTITY --ssl-ca="$ca" --batch --skip-column-names)
mysql_query=("$mysql_bin" --defaults-file="$work/query.cnf" "${options[@]}")
mysql_reports=("$mysql_bin" --defaults-file="$work/report.cnf" "${options[@]}")

"$verifier" verify-mysql > "$work/probe.json"
"${mysql_query[@]}" --execute="
    SELECT customer_number, product_line_id, SUM(line_amount), COUNT(*)
    FROM rowframe_fixture.approved_order_details
    WHERE customer_number = 124 AND product_line_id = 12
    GROUP BY customer_number, product_line_id;
    SELECT line_amount FROM rowframe_fixture.approved_order_details WHERE order_number = 10001 AND product_code = 'CAMP_TENT_2';
" > "$work/mysql.tsv"
node --input-type=module - "$work/probe.json" "$work/mysql.tsv" <<'JS'
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";

const probe = JSON.parse(readFileSync(process.argv[2], "utf8"));
const [totals, exactLineAmount] = readFileSync(process.argv[3], "utf8").trimEnd().split("\n");
const [customerNumber, productLineId, sumLineAmount, rowCount] = totals.split("\t");
assert.equal(customerNumber, "124");
assert.equal(exactLineAmount, "909.65");
assert.deepEqual(
  [probe.customerNumber, probe.productLineId, probe.sumLineAmount, probe.rowCount, probe.exactLineAmount],
  [customerNumber, productLineId, sumLineAmount, rowCount, exactLineAmount],
);
assert.match(probe.tlsVersion, /^TLSv1\.[23]$/);
assert.ok(probe.tlsCipher);
console.log(JSON.stringify(probe));
JS

openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj '/CN=Unrelated fixture test CA' \
    -addext 'basicConstraints=critical,CA:TRUE' -addext 'keyUsage=critical,keyCertSign' \
    -out "$work/untrusted.pem" -keyout "$work/untrusted-key.pem" 2> "$work/openssl.log"
if ROWFRAME_MYSQL_CA="$work/untrusted.pem" "$verifier" verify-mysql > "$work/trust.log" 2>&1; then
    printf 'The connector accepted an unrelated CA.\n' >&2
    exit 1
fi
if ! grep -q 'tls_verification_failed' "$work/trust.log"; then
    cat "$work/trust.log" >&2
    exit 1
fi

expect_denied() {
    local statement=$1
    shift
    if "$@" --execute="$statement" > "$work/denied.log" 2>&1; then
        printf 'The restricted account unexpectedly accepted: %s\n' "$statement" >&2
        return 1
    fi
    if ! grep -q 'ERROR 1142' "$work/denied.log"; then
        cat "$work/denied.log" >&2
        return 1
    fi
}

expect_denied 'UPDATE rowframe_fixture.approved_order_details SET line_amount = line_amount WHERE 1 = 0' "${mysql_query[@]}"
expect_denied 'SELECT order_number FROM rowframe_fixture.sales_order_items LIMIT 0' "${mysql_query[@]}"
expect_denied 'SELECT order_number FROM rowframe_fixture.approved_order_details LIMIT 0' "${mysql_reports[@]}"
expect_denied 'UPDATE rowframe_reports.saved_reports SET name = name WHERE 1 = 0' "${mysql_query[@]}"
expect_denied "INSERT INTO rowframe_reports.saved_reports (id) SELECT '00000000-0000-0000-0000-000000000000' WHERE 1 = 0" "${mysql_query[@]}"
expect_denied 'DELETE FROM rowframe_reports.saved_reports WHERE 1 = 0' "${mysql_query[@]}"
"${mysql_reports[@]}" --execute='SELECT id FROM rowframe_reports.saved_reports LIMIT 0'
"${mysql_reports[@]}" --execute='DELETE FROM rowframe_reports.saved_reports WHERE 1 = 0'
printf 'Verified exact JSON values, certificate rejection, and both account boundaries.\n'
