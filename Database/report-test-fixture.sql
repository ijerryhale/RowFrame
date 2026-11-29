--
--  report-test-fixture.sql
--  RowFrame
--
--  Copyright (c) 2026 Jerry Hale.
--
--  This file is part of RowFrame and is licensed under the GNU Affero
--  General Public License, version 3 only. See LICENSE for the full text.
--
--  SPDX-License-Identifier: AGPL-3.0-only
--

-- Disposable cases for the same order and item reporting views. The controlled
-- data covers duplicate labels, exact decimals, permissions and refreshes.
CREATE SCHEMA rowframe_fixture_cases;

CREATE TABLE IF NOT EXISTS rowframe_fixture_cases.customers (
    customer_number BIGINT UNSIGNED PRIMARY KEY,
    customer_name VARCHAR(64) NOT NULL
) ENGINE = InnoDB;

CREATE TABLE IF NOT EXISTS rowframe_fixture_cases.productlines (
    product_line_id BIGINT UNSIGNED PRIMARY KEY,
    product_line VARCHAR(64) NOT NULL
) ENGINE = InnoDB;

CREATE TABLE IF NOT EXISTS rowframe_fixture_cases.orderdetails (
    order_number BIGINT UNSIGNED PRIMARY KEY,
    customer_number BIGINT UNSIGNED NOT NULL,
    product_line_id BIGINT UNSIGNED NOT NULL,
    line_amount DECIMAL(24, 2) NOT NULL,
    FOREIGN KEY (customer_number) REFERENCES rowframe_fixture_cases.customers (customer_number),
    FOREIGN KEY (product_line_id) REFERENCES rowframe_fixture_cases.productlines (product_line_id)
) ENGINE = InnoDB;

CREATE TABLE IF NOT EXISTS rowframe_fixture_cases.order_statuses (
    status_id BIGINT UNSIGNED PRIMARY KEY,
    status_name VARCHAR(64) NOT NULL
) ENGINE = InnoDB;

CREATE TABLE IF NOT EXISTS rowframe_fixture_cases.orders (
    order_number BIGINT UNSIGNED PRIMARY KEY,
    customer_number BIGINT UNSIGNED NOT NULL,
    status_id BIGINT UNSIGNED NOT NULL,
    FOREIGN KEY (customer_number) REFERENCES rowframe_fixture_cases.customers (customer_number),
    FOREIGN KEY (status_id) REFERENCES rowframe_fixture_cases.order_statuses (status_id)
) ENGINE = InnoDB;

START TRANSACTION;

INSERT INTO rowframe_fixture_cases.customers (customer_number, customer_name)
VALUES (124, 'Twin Models'), (141, 'Twin Models'), (145, 'Other Models')
ON DUPLICATE KEY UPDATE customer_number = customer_number;

INSERT INTO rowframe_fixture_cases.productlines (product_line_id, product_line)
VALUES (12, 'Classic Cars'), (13, 'Motorcycles')
ON DUPLICATE KEY UPDATE product_line_id = product_line_id;

INSERT INTO rowframe_fixture_cases.orderdetails (order_number, customer_number, product_line_id, line_amount)
VALUES
    (1, 124, 12, 0.10),
    (2, 124, 12, 0.20),
    (3, 124, 13, 12345678901234567890.05),
    (4, 141, 13, 1.25),
    (5, 145, 12, 2.50)
ON DUPLICATE KEY UPDATE order_number = order_number;

INSERT INTO rowframe_fixture_cases.order_statuses (status_id, status_name)
VALUES (1, 'Shipped'), (2, 'In Process'), (3, 'Cancelled')
ON DUPLICATE KEY UPDATE status_id = status_id;

INSERT INTO rowframe_fixture_cases.orders (order_number, customer_number, status_id)
VALUES
    (1, 124, 1), (2, 124, 1), (3, 124, 2),
    (4, 141, 2), (5, 141, 2),
    (6, 141, 3), (7, 141, 3),
    (8, 145, 1)
ON DUPLICATE KEY UPDATE order_number = order_number;

COMMIT;

CREATE OR REPLACE SQL SECURITY DEFINER VIEW rowframe_fixture.approved_order_details AS
SELECT
    detail.order_number,
    detail.customer_number,
    customers.customer_name,
    detail.product_line_id,
    productlines.product_line,
    detail.line_amount,
    CONCAT('case-', detail.order_number) AS product_code,
    CAST(1 AS SIGNED) AS quantity_ordered,
    'USA' AS customer_country,
    CAST('2004-01-01' AS DATE) AS order_date
FROM rowframe_fixture_cases.orderdetails AS detail
JOIN rowframe_fixture_cases.customers AS customers USING (customer_number)
JOIN rowframe_fixture_cases.productlines AS productlines USING (product_line_id);

CREATE OR REPLACE SQL SECURITY DEFINER VIEW rowframe_fixture.approved_orders AS
SELECT orders.order_number, orders.customer_number, customers.customer_name,
       orders.status_id, statuses.status_name, CAST('2004-01-01' AS DATE) AS order_date
FROM rowframe_fixture_cases.orders AS orders
JOIN rowframe_fixture_cases.customers AS customers ON orders.customer_number = customers.customer_number
JOIN rowframe_fixture_cases.order_statuses AS statuses USING (status_id);
