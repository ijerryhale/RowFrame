--
--  fixture.sql
--  RowFrame
--
--  Copyright (c) 2026 Jerry Hale.
--
--  This file is part of RowFrame and is licensed under the GNU Affero
--  General Public License, version 3 only. See LICENSE for the full text.
--
--  SPDX-License-Identifier: AGPL-3.0-only
--

-- Original synthetic wholesale data for an outdoor equipment supplier.
CREATE DATABASE IF NOT EXISTS rowframe_fixture;
CREATE DATABASE IF NOT EXISTS rowframe_reports;

CREATE TABLE IF NOT EXISTS rowframe_reports.saved_reports (
    id CHAR(36) CHARACTER SET ascii COLLATE ascii_bin PRIMARY KEY,
    workspace_id VARCHAR(64) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    owner_issuer VARCHAR(255) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    owner_id VARCHAR(255) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    dataset_id VARCHAR(64) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    name VARCHAR(120) NOT NULL,
    definition JSON NOT NULL,
    updated_at DATETIME(6) NOT NULL,
    INDEX reports_by_scope (workspace_id, owner_issuer, owner_id, dataset_id, updated_at, id)
) ENGINE = InnoDB DEFAULT CHARACTER SET utf8mb4;

USE rowframe_fixture;

CREATE TABLE IF NOT EXISTS sales_customers (
    customer_number BIGINT UNSIGNED PRIMARY KEY,
    customer_name VARCHAR(64) NOT NULL,
    country VARCHAR(64) NOT NULL
) ENGINE = InnoDB DEFAULT CHARACTER SET utf8mb4;

CREATE TABLE IF NOT EXISTS sales_product_lines (
    product_line_id BIGINT UNSIGNED PRIMARY KEY,
    name VARCHAR(64) NOT NULL UNIQUE
) ENGINE = InnoDB DEFAULT CHARACTER SET utf8mb4;

CREATE TABLE IF NOT EXISTS sales_products (
    product_id SMALLINT UNSIGNED PRIMARY KEY,
    product_code VARCHAR(24) NOT NULL UNIQUE,
    product_name VARCHAR(80) NOT NULL,
    product_line_id BIGINT UNSIGNED NOT NULL,
    list_price DECIMAL(10, 2) NOT NULL,
    FOREIGN KEY (product_line_id) REFERENCES sales_product_lines (product_line_id)
) ENGINE = InnoDB DEFAULT CHARACTER SET utf8mb4;

CREATE TABLE IF NOT EXISTS sales_order_statuses (
    status_id BIGINT UNSIGNED PRIMARY KEY,
    name VARCHAR(32) NOT NULL UNIQUE
) ENGINE = InnoDB DEFAULT CHARACTER SET utf8mb4;

CREATE TABLE IF NOT EXISTS sales_orders (
    order_number BIGINT UNSIGNED PRIMARY KEY,
    customer_number BIGINT UNSIGNED NOT NULL,
    order_date DATE NOT NULL,
    status_id BIGINT UNSIGNED NOT NULL,
    INDEX sales_orders_customer_date (customer_number, order_date),
    FOREIGN KEY (customer_number) REFERENCES sales_customers (customer_number),
    FOREIGN KEY (status_id) REFERENCES sales_order_statuses (status_id)
) ENGINE = InnoDB DEFAULT CHARACTER SET utf8mb4;

CREATE TABLE IF NOT EXISTS sales_order_items (
    order_number BIGINT UNSIGNED NOT NULL,
    product_id SMALLINT UNSIGNED NOT NULL,
    line_number SMALLINT UNSIGNED NOT NULL,
    quantity_ordered INT NOT NULL,
    unit_price DECIMAL(10, 2) NOT NULL,
    PRIMARY KEY (order_number, product_id),
    UNIQUE (order_number, line_number),
    FOREIGN KEY (order_number) REFERENCES sales_orders (order_number),
    FOREIGN KEY (product_id) REFERENCES sales_products (product_id)
) ENGINE = InnoDB DEFAULT CHARACTER SET utf8mb4;

START TRANSACTION;

-- Fixed IDs for the local permission examples and the TLS probe.
INSERT INTO sales_customers (customer_number, customer_name, country) VALUES
    (124, 'Cedar & Coast Outfitters', 'USA'),
    (141, 'Harbor Trail Supply', 'Canada'),
    (145, 'Juniper Market', 'USA')
ON DUPLICATE KEY UPDATE customer_number = sales_customers.customer_number;

-- Six recurring wholesale accounts in each market. Keep this ID range in sync with WorkspaceRowPolicy.
INSERT INTO sales_customers (customer_number, customer_name, country)
WITH markets AS (
    SELECT 0 AS market_id, 'Denver' AS city, 'USA' AS country
    UNION ALL SELECT 1, 'Portland', 'USA'
    UNION ALL SELECT 2, 'Vancouver', 'Canada'
    UNION ALL SELECT 3, 'Calgary', 'Canada'
    UNION ALL SELECT 4, 'Bristol', 'United Kingdom'
    UNION ALL SELECT 5, 'Munich', 'Germany'
    UNION ALL SELECT 6, 'Melbourne', 'Australia'
    UNION ALL SELECT 7, 'Christchurch', 'New Zealand'
), retailers AS (
    SELECT 0 AS retailer_id, 'Alder Ridge Outdoor' AS name
    UNION ALL SELECT 1, 'North Basin Gear'
    UNION ALL SELECT 2, 'Switchback Supply'
    UNION ALL SELECT 3, 'Pine Route Outfitters'
    UNION ALL SELECT 4, 'Summit Corner'
    UNION ALL SELECT 5, 'Clearwater Trail Shop'
)
SELECT 1000 + markets.market_id * 6 + retailers.retailer_id,
       CONCAT(retailers.name, ' - ', markets.city), markets.country
FROM markets CROSS JOIN retailers
WHERE TRUE
ON DUPLICATE KEY UPDATE customer_number = sales_customers.customer_number;

INSERT INTO sales_product_lines (product_line_id, name) VALUES
    (12, 'Camping & Shelter'), (13, 'Packs & Storage'), (14, 'Hydration'),
    (15, 'Camp Kitchen'), (16, 'Lighting & Power'), (17, 'Trail Equipment')
ON DUPLICATE KEY UPDATE product_line_id = sales_product_lines.product_line_id;

INSERT INTO sales_products (product_id, product_code, product_name, product_line_id, list_price) VALUES
    (1, 'CAMP_TENT_2', 'Two-person dome tent', 12, 149.95),
    (2, 'CAMP_TENT_4', 'Four-person dome tent', 12, 249.00),
    (3, 'CAMP_TARP_10', 'Ten-foot rain tarp', 12, 48.50),
    (4, 'CAMP_MAT', 'Insulated sleeping mat', 12, 64.95),
    (5, 'PACK_DAY_18', '18-liter daypack', 13, 59.00),
    (6, 'PACK_TRAIL_45', '45-liter overnight pack', 13, 139.50),
    (7, 'PACK_DRY_12', '12-liter roll-top dry bag', 13, 22.95),
    (8, 'PACK_CUBE_3', 'Packing cube set', 13, 29.50),
    (9, 'WATER_BOTTLE_1', 'One-liter insulated bottle', 14, 34.95),
    (10, 'WATER_FILTER', 'Gravity water filter', 14, 79.95),
    (11, 'WATER_RES_2', 'Two-liter hydration reservoir', 14, 27.50),
    (12, 'WATER_CUP', 'Collapsible trail cup', 14, 12.95),
    (13, 'COOK_STOVE', 'Compact camp stove', 15, 63.95),
    (14, 'COOK_POT_15', '1.5-liter cook pot', 15, 38.50),
    (15, 'COOK_SKILLET', 'Folding-handle skillet', 15, 45.95),
    (16, 'COOK_SET_2', 'Two-person mess kit', 15, 31.95),
    (17, 'LIGHT_HEAD_400', '400-lumen headlamp', 16, 36.95),
    (18, 'LIGHT_LANTERN', 'Rechargeable camp lantern', 16, 58.50),
    (19, 'POWER_BANK_10', '10,000 mAh power bank', 16, 49.00),
    (20, 'POWER_SOLAR_20', '20-watt folding solar panel', 16, 94.95),
    (21, 'TRAIL_POLES', 'Adjustable trekking pole pair', 17, 76.00),
    (22, 'TRAIL_GAITERS', 'Low trail gaiter pair', 17, 27.95),
    (23, 'TRAIL_REPAIR', 'Field repair kit', 17, 19.50),
    (24, 'TRAIL_FIRST_AID', 'Compact trail first aid kit', 17, 32.95)
ON DUPLICATE KEY UPDATE product_id = sales_products.product_id;

INSERT INTO sales_order_statuses (status_id, name) VALUES
    (1, 'Shipped'), (2, 'In Process'), (3, 'Cancelled'), (4, 'Disputed'), (5, 'On Hold'), (6, 'Resolved')
ON DUPLICATE KEY UPDATE status_id = sales_order_statuses.status_id;

INSERT INTO sales_orders (order_number, customer_number, order_date, status_id)
VALUES (10001, 124, '2024-02-12', 1)
ON DUPLICATE KEY UPDATE order_number = sales_orders.order_number;

-- Each retailer reorders across six periods. Recent orders include more open statuses.
INSERT INTO sales_orders (order_number, customer_number, order_date, status_id)
WITH periods AS (
    SELECT 0 AS period UNION ALL SELECT 1 UNION ALL SELECT 2
    UNION ALL SELECT 3 UNION ALL SELECT 4 UNION ALL SELECT 5
)
SELECT 20000 + customers.customer_number * 10 + periods.period,
       customers.customer_number,
       DATE_ADD('2024-01-08', INTERVAL (periods.period * 70 + MOD(customers.customer_number * 17 + periods.period * 13, 57)) DAY),
       CASE
           WHEN MOD(customers.customer_number + periods.period * 7, 29) = 0 THEN 3
           WHEN MOD(customers.customer_number + periods.period * 5, 41) = 0 THEN IF(periods.period >= 4, 4, 6)
           WHEN periods.period = 5 AND MOD(customers.customer_number, 8) = 0 THEN 5
           WHEN periods.period = 5 AND MOD(customers.customer_number, 3) = 0 THEN 2
           ELSE 1
       END
FROM sales_customers AS customers CROSS JOIN periods
WHERE customers.customer_number IN (124, 141, 145) OR customers.customer_number BETWEEN 1000 AND 1047
ON DUPLICATE KEY UPDATE order_number = sales_orders.order_number;

INSERT INTO sales_order_items (order_number, product_id, line_number, quantity_ordered, unit_price) VALUES
    (10001, 1, 1, 7, 129.95),
    (10001, 5, 2, 8, 51.00),
    (10001, 17, 3, 12, 32.50)
ON DUPLICATE KEY UPDATE order_number = sales_order_items.order_number;

-- Vary basket size, product mix, quantity and wholesale discounts deterministically.
INSERT INTO sales_order_items (order_number, product_id, line_number, quantity_ordered, unit_price)
WITH positions AS (
    SELECT 0 AS line_index UNION ALL SELECT 1 UNION ALL SELECT 2 UNION ALL SELECT 3
), restock_orders AS (
    SELECT order_number, customer_number, MOD(order_number, 10) AS period
    FROM sales_orders
    WHERE order_number = 20000 + customer_number * 10 + MOD(order_number, 10)
      AND MOD(order_number, 10) < 6
      AND (customer_number IN (124, 141, 145) OR customer_number BETWEEN 1000 AND 1047)
)
SELECT orders.order_number, products.product_id, positions.line_index + 1,
       1 + MOD(orders.customer_number + orders.period * 3 + positions.line_index * 5, 12),
       ROUND(products.list_price * (100 - 5 * MOD(orders.customer_number + orders.period + positions.line_index, 4)) / 100, 2)
FROM restock_orders AS orders
JOIN positions ON positions.line_index < 2 + MOD(orders.customer_number + orders.period, 3)
JOIN sales_products AS products
  ON products.product_id = 1 + MOD(orders.customer_number * 11 + orders.period * 5 + positions.line_index * 7, 24)
ON DUPLICATE KEY UPDATE order_number = sales_order_items.order_number;

COMMIT;

CREATE OR REPLACE SQL SECURITY DEFINER VIEW rowframe_fixture.approved_order_details AS
SELECT items.order_number,
       products.product_code,
       customers.customer_number,
       customers.customer_name,
       customers.country AS customer_country,
       product_lines.product_line_id,
       product_lines.name AS product_line,
       orders.order_date,
       items.quantity_ordered,
       CAST(items.quantity_ordered * items.unit_price AS DECIMAL(24, 2)) AS line_amount
FROM rowframe_fixture.sales_order_items AS items
JOIN rowframe_fixture.sales_orders AS orders USING (order_number)
JOIN rowframe_fixture.sales_customers AS customers USING (customer_number)
JOIN rowframe_fixture.sales_products AS products USING (product_id)
JOIN rowframe_fixture.sales_product_lines AS product_lines USING (product_line_id);

CREATE OR REPLACE SQL SECURITY DEFINER VIEW rowframe_fixture.approved_orders AS
SELECT orders.order_number,
       customers.customer_number,
       customers.customer_name,
       orders.order_date,
       statuses.status_id,
       statuses.name AS status_name
FROM rowframe_fixture.sales_orders AS orders
JOIN rowframe_fixture.sales_customers AS customers USING (customer_number)
JOIN rowframe_fixture.sales_order_statuses AS statuses USING (status_id);
