#!/usr/bin/env bash
set -euo pipefail

: "${ROWFRAME_MYSQL_TEST_ADMIN_CNF:?Set ROWFRAME_MYSQL_TEST_ADMIN_CNF to a private local MySQL administrator option file.}"
mysql=("${MYSQL_BIN:-mysql}" --defaults-file="$ROWFRAME_MYSQL_TEST_ADMIN_CNF"
    --batch --skip-column-names --connect-timeout=5)

region=9007199254740993
channel=12
line_id=$(node -p 'String(require("node:crypto").randomBytes(8).readBigUInt64BE() | (1n << 63n))')

totals() {
    "${mysql[@]}" --execute='
        SELECT region_id, channel_id, SUM(line_amount), COUNT(*)
        FROM rowframe_fixture.approved_order_lines
        GROUP BY region_id, channel_id
        ORDER BY region_id, channel_id'
}

cleanup() {
    "${mysql[@]}" --execute="
        DELETE FROM rowframe_fixture.order_lines
        WHERE order_line_id = $line_id AND region_id = $region AND channel_id = $channel AND line_amount = 0.05"
    printf '\nSQL after cleanup (region ID, channel ID, amount, count)\n'
    totals
}

amounts=$("${mysql[@]}" --execute="
    SELECT line_amount FROM rowframe_fixture.approved_order_lines
    WHERE region_id = $region AND channel_id = $channel
    ORDER BY order_line_id")
if [[ "$amounts" != $'0.10\n0.20' ]]; then
    printf 'Expected the seeded West/Direct rows of 0.10 and 0.20. Check the fixture before continuing.\n' >&2
    exit 1
fi

printf 'MySQL version\n'
"${mysql[@]}" --execute='SELECT VERSION()'
printf '\nInitial SQL (region ID, channel ID, amount, count)\n'
totals
read -rp 'Press Enter after running, saving, and reopening the browser report to add a 0.05 row. '

"${mysql[@]}" --execute="
    INSERT INTO rowframe_fixture.order_lines (order_line_id, region_id, channel_id, line_amount)
    VALUES ($line_id, $region, $channel, 0.05)"
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

printf '\nRefreshed SQL (region ID, channel ID, amount, count)\n'
totals
read -rp 'Press Enter after checking the refreshed browser grid to remove the test row. '
