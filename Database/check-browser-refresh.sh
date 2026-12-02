#!/usr/bin/env bash

#
#  check-browser-refresh.sh
#  RowFrame
#
#  Copyright (c) 2026 Jerry Hale.
#
#  This file is part of RowFrame and is licensed under the GNU Affero
#  General Public License, version 3 only. See LICENSE for the full text.
#
#  SPDX-License-Identifier: AGPL-3.0-only
#

# Temporarily insert fixture data so an operator can compare a browser refresh with SQL.
# Keep the script open through the final prompt so its cleanup can remove the test data.

set -euo pipefail

: "${ROWFRAME_MYSQL_TEST_ADMIN_CNF:?Set ROWFRAME_MYSQL_TEST_ADMIN_CNF to a private local MySQL administrator option file.}"
mysql=("${MYSQL_BIN:-mysql}" --defaults-file="$ROWFRAME_MYSQL_TEST_ADMIN_CNF"
    --batch --skip-column-names --connect-timeout=5)

customer_number=124
product_line_id=12
IFS=$'\t' read -r order_number product_id line_number < <("${mysql[@]}" --execute="
    SELECT orders.order_number, products.product_id,
           COALESCE((SELECT MAX(line_number) FROM rowframe_fixture.sales_order_items
                     WHERE order_number = orders.order_number), 0) + 1
    FROM rowframe_fixture.sales_orders AS orders
    JOIN rowframe_fixture.sales_products AS products ON products.product_line_id = $product_line_id
    WHERE orders.customer_number = $customer_number
      AND NOT EXISTS (SELECT 1 FROM rowframe_fixture.sales_order_items
                      WHERE order_number = orders.order_number AND product_id = products.product_id)
    ORDER BY orders.order_number, products.product_id
    LIMIT 1;")
[[ "$order_number" =~ ^[0-9]+$ && "$product_id" =~ ^[0-9]+$ && "$line_number" =~ ^[0-9]+$ ]]

totals() {
    "${mysql[@]}" --execute="
        SELECT customer_number, product_line, SUM(line_amount), COUNT(*)
        FROM rowframe_fixture.approved_order_details
        WHERE customer_number = $customer_number AND product_line_id = $product_line_id
        GROUP BY customer_number, product_line;"
}

cleanup() {
    "${mysql[@]}" --execute="
        DELETE FROM rowframe_fixture.sales_order_items
        WHERE order_number = $order_number AND product_id = $product_id
          AND quantity_ordered = 1 AND unit_price = 0.05 AND line_number = $line_number;"
    printf '\nSQL after cleanup (customer number, product line, amount, count)\n'
    totals
}

printf 'MySQL version\n'
"${mysql[@]}" --execute='SELECT VERSION()'
printf '\nInitial SQL (customer number, product line, amount, count)\n'
totals
read -rp 'Press Enter after running, saving, and reopening the browser report to add a 0.05 line. '

"${mysql[@]}" --execute="
    INSERT INTO rowframe_fixture.sales_order_items (order_number, product_id, line_number, quantity_ordered, unit_price)
    VALUES ($order_number, $product_id, $line_number, 1, 0.05);"
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

printf '\nRefreshed SQL (customer number, product line, amount, count)\n'
totals
read -rp 'Press Enter after checking the refreshed browser grid to remove the test line. '
