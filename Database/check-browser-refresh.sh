#!/usr/bin/env bash
set -euo pipefail

: "${ROWFRAME_MYSQL_TEST_ADMIN_CNF:?Set ROWFRAME_MYSQL_TEST_ADMIN_CNF to a private local MySQL administrator option file.}"
mysql=("${MYSQL_BIN:-mysql}" --defaults-file="$ROWFRAME_MYSQL_TEST_ADMIN_CNF"
    --batch --skip-column-names --connect-timeout=5)

customer_number=124
product_line_id=12
IFS=$'\t' read -r order_number product_code line_number < <("${mysql[@]}" --execute="
    SELECT orders.orderNumber, products.productCode,
           COALESCE((SELECT MAX(orderLineNumber) FROM rowframe_fixture.orderdetails
                     WHERE orderNumber = orders.orderNumber), 0) + 1
    FROM rowframe_fixture.orders AS orders
    JOIN rowframe_fixture.products AS products ON products.productLine = 'Classic Cars'
    WHERE orders.customerNumber = $customer_number
      AND NOT EXISTS (SELECT 1 FROM rowframe_fixture.orderdetails
                      WHERE orderNumber = orders.orderNumber AND productCode = products.productCode)
    ORDER BY orders.orderNumber, products.productCode
    LIMIT 1;")
[[ "$order_number" =~ ^[0-9]+$ && "$product_code" =~ ^[[:alnum:]_]+$ && "$line_number" =~ ^[0-9]+$ ]]

totals() {
    "${mysql[@]}" --execute="
        SELECT customer_number, product_line, SUM(line_amount), COUNT(*)
        FROM rowframe_fixture.approved_order_details
        WHERE customer_number = $customer_number AND product_line_id = $product_line_id
        GROUP BY customer_number, product_line;"
}

cleanup() {
    "${mysql[@]}" --execute="
        DELETE FROM rowframe_fixture.orderdetails
        WHERE orderNumber = $order_number AND productCode = '$product_code'
          AND quantityOrdered = 1 AND priceEach = 0.05 AND orderLineNumber = $line_number;"
    printf '\nSQL after cleanup (customer number, product line, amount, count)\n'
    totals
}

printf 'MySQL version\n'
"${mysql[@]}" --execute='SELECT VERSION()'
printf '\nInitial SQL (customer number, product line, amount, count)\n'
totals
read -rp 'Press Enter after running, saving, and reopening the browser report to add a 0.05 line. '

"${mysql[@]}" --execute="
    INSERT INTO rowframe_fixture.orderdetails (orderNumber, productCode, quantityOrdered, priceEach, orderLineNumber)
    VALUES ($order_number, '$product_code', 1, 0.05, $line_number);"
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

printf '\nRefreshed SQL (customer number, product line, amount, count)\n'
totals
read -rp 'Press Enter after checking the refreshed browser grid to remove the test line. '
