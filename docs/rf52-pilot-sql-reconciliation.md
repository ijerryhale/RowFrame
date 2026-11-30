<!--
  rf52-pilot-sql-reconciliation.md
  RowFrame

  Copyright (c) 2026 Jerry Hale.

  This file is part of RowFrame and is licensed under the GNU Affero
  General Public License, version 3 only. See LICENSE for the full text.

  SPDX-License-Identifier: AGPL-3.0-only
-->

# RF52 pilot SQL reconciliation

The approved rehearsal source is `rowframe_fixture.approved_order_details`.
The check runs the optimized service with configured OIDC over HTTPS and
MySQL Community Server `26.10.0.1`. It uses the synthetic wholesale data from
RF45. A real-data reconciliation remains open until a data owner supplies
the approved pilot source, grants, and measure rules. [RF45 targets](rf45-pilot-and-release-targets.md)

## Source and access contract

| Item | Rehearsal rule |
| --- | --- |
| Grain and keys | One product per order. The base line key is `(order_number, product_id)`, exposed by the approved view as `(order_number, product_code)`. `product_code` is unique in the product master. `(order_number, line_number)` is also unique in the base table. The fresh view has 921 rows and 921 distinct exposed keys. |
| Join paths | `sales_order_items.order_number` joins `sales_orders.order_number`, then `sales_orders.customer_number` joins `sales_customers.customer_number`. `sales_order_items.product_id` joins `sales_products.product_id`, then `sales_products.product_line_id` joins `sales_product_lines.product_line_id`. Each join targets a unique key. Base foreign keys enforce these paths. The reports use the published view with these joins already applied. |
| Timezone | `order_date` is a MySQL `DATE`. It represents a calendar day with no time-of-day or timezone conversion. The publication uses Gregorian month buckets and the reference SQL fixes the session timezone to UTC. |
| SQL grants | The source credential has read access to the approved view. The service uses a separate MySQL account to write saved reports. Reference SQL reads the base tables under the disposable database administrator account. |
| Broad analyst | All approved view columns and rows are available. The sales report applies its own country and date filters. A workspace administrator publishes the USD measure definitions. |
| Restricted analyst | The configured row binding admits only customer IDs `124` and `141` and the columns `customer_number`, `product_line`, and `quantity_ordered`. This role uses the read-only discovered view. Line amounts, the curated USD report source, and the unbound currency test table are unavailable. |
| Report ownership | Each analyst can reopen their own report after signing in again. Reports from the other account are unavailable. |

The base unit price and the view’s sole monetary field, `line_amount`, are
USD by fixture convention. `line_amount` equals `quantity_ordered * unit_price`.
The published sum and average declare USD because the source already uses
that currency. The average is per source line. Distinct customers count
unique `customer_number` values at each grouping level. The sales share
divides each group’s USD sum by the selected rows’ USD sum and rounds to four
decimal places. Quantity and row counts use the same role-scoped source rows.

## Reports and expected results

| Report | Scope and layout | Independent SQL coverage |
| --- | --- | --- |
| Monthly USD sales | Broad analyst, USA and Canada, January 1 to March 31, 2024 inclusive. Rows are country → customer number. Columns are order month → product line ID. | All nine row and column prefix pairs. USD sum, average line sale, distinct customers, and share of selected sales. |
| Customer line sizes | Restricted analyst, customers `124` and `141`. Rows are customer number. Columns are product line → quantity ordered. | All six prefix pairs. Source line count, sum of units, and distinct customers. |
| Currency edge cases | Broad analyst, supplemental table `rowframe_catalog.pilot_currency_cases`. Rows are customer label → customer number. Columns are product line key. | All six prefix pairs for each single-currency run. The check covers USD and EUR, two IDs with the same label, a NULL line amount under a missing product-line key, and a sparse intersection. Run rejects the unscoped selection. Both Run and saved Refresh reject a selection containing USD and EUR, with `currency_scope_required`. |

The check runs, saves, reopens, and refreshes the broad and restricted
reports after increasing one order line’s quantity by one. These are the
exact grand totals before the edit and after saved refresh.

| Report measure | Initial | Refreshed |
| --- | ---: | ---: |
| Broad USD sales | `44547.57` | `44677.52` |
| Broad USD average line sale | `436.740882` | `438.014902` |
| Broad distinct customers | `27` | `27` |
| Broad sales share | `1.0000` | `1.0000` |
| Restricted line count | `39` | `39` |
| Restricted units | `257` | `258` |
| Restricted distinct customers | `2` | `2` |

The currency supplement applies an explicit `currency_code` filter and
performs no exchange-rate conversion. Its USD sum moves from `30.00` to
`30.05` after a source edit. The EUR sum is `24.00`. The primary view has no
NULL amounts or missing customer or product-line keys. The separate table
supplies those cases without changing the approved view.

## Reproduce the comparison

Build the optimized service and web assets using the release build commands,
then run the pilot SQL mode. The command provisions a fresh MySQL instance,
loads the supplemental records, packages the release, signs in through the
configured OIDC issuer, and fails on any SQL difference. This mode exercises
the Run and saved-report HTTP APIs. [Release build commands](local-development.md#run-the-release-checks)

```sh
MYSQL_BIN=/usr/local/mysql/bin/mysql MYSQLD_BIN=/usr/local/mysql/bin/mysqld \
  bash Database/check-release.sh --pilot-sql
```

The detail query below illustrates the broad SQL reference directly over the
base tables. Keep the same filtered rows and remove trailing keys from each
axis to obtain the subtotals and axis totals. Drop both `GROUP BY` axes for
the grand total. The comparison helper runs each prefix pair and checks exact
decimal strings, grouping keys, and NULLs. [Report definitions and SQL expressions](../Database/check-pilot-sql.mjs) · [Grouping comparison](../Database/check-pivot-hierarchy.mjs)

```sql
SET SESSION time_zone = '+00:00';
SET SESSION div_precision_increment = 4;

WITH scoped AS (
    SELECT BINARY c.country AS country, o.customer_number,
           DATE_FORMAT(o.order_date, '%Y-%m-01') AS order_month,
           p.product_line_id, i.quantity_ordered * i.unit_price AS amount
    FROM rowframe_fixture.sales_order_items AS i
    JOIN rowframe_fixture.sales_orders AS o ON o.order_number = i.order_number
    JOIN rowframe_fixture.sales_customers AS c ON c.customer_number = o.customer_number
    JOIN rowframe_fixture.sales_products AS p ON p.product_id = i.product_id
    JOIN rowframe_fixture.sales_product_lines AS l ON l.product_line_id = p.product_line_id
    WHERE BINARY c.country IN ('USA', 'Canada')
      AND o.order_date BETWEEN '2024-01-01' AND '2024-03-31'
)
SELECT country, customer_number, order_month, product_line_id,
       SUM(amount), AVG(amount), COUNT(DISTINCT customer_number),
       ROUND(CAST(SUM(amount) AS DECIMAL(65,20)) /
             NULLIF((SELECT SUM(amount) FROM scoped), 0), 4) AS sales_share
FROM scoped
GROUP BY country, customer_number, order_month, product_line_id;
```

For the restricted reference, use the same joins with
`WHERE o.customer_number IN (124, 141)`. Group by `o.customer_number`,
`BINARY l.name`, and `i.quantity_ordered`. Compute `COUNT(*)`,
`SUM(i.quantity_ordered)`, and `COUNT(DISTINCT o.customer_number)` on every
prefix pair. The edge-case records and grants are checked in as SQL.
[Currency fixture](../Database/pilot-currency-fixture.sql)
