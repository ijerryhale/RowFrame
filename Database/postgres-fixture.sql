--
--  postgres-fixture.sql
--  RowFrame
--
--  Copyright (c) 2026 Jerry Hale.
--
--  This file is part of RowFrame and is licensed under the GNU Affero
--  General Public License, version 3 only. See LICENSE for the full text.
--
--  SPDX-License-Identifier: AGPL-3.0-only
--

BEGIN;

CREATE SCHEMA rowframe_fixture;

CREATE TABLE rowframe_fixture.sales_order_items (
    order_number BIGINT NOT NULL,
    product_code TEXT NOT NULL,
    customer_number BIGINT NOT NULL,
    customer_name TEXT NOT NULL,
    customer_country TEXT NOT NULL,
    product_line_id BIGINT NOT NULL,
    product_line TEXT NOT NULL,
    order_date DATE NOT NULL,
    quantity_ordered INTEGER NOT NULL,
    unit_price NUMERIC(10, 2) NOT NULL,
    sales_channel TEXT,
    PRIMARY KEY (order_number, product_code)
);

INSERT INTO rowframe_fixture.sales_order_items VALUES
    (10001, 'CAMP_TENT_2', 124, 'Cedar & Coast Outfitters', 'USA', 12, 'Camping & Shelter', '2024-02-12', 2, 149.95, 'web'),
    (10001, 'CAMP_TARP_10', 124, 'Cedar & Coast Outfitters', 'USA', 12, 'Camping & Shelter', '2024-02-12', 1, 48.50, NULL),
    (10002, 'PACK_DAY_18', 141, 'Harbor Trail Supply', 'Canada', 13, 'Packs & Storage', '2024-03-10', 3, 59.00, 'store'),
    (10003, 'PACK_DAY_18', 145, 'Juniper Market', 'USA', 13, 'Packs & Storage', '2024-03-12', 1, 59.00, 'web'),
    (10004, 'CAMP_TENT_2', 141, 'Harbor Trail Supply', 'Canada', 12, 'Camping & Shelter', '2024-04-21', 1, 149.95, NULL);

CREATE VIEW rowframe_fixture.approved_order_details AS
SELECT order_number, product_code, customer_number, customer_name, customer_country,
       product_line_id, product_line, order_date, quantity_ordered,
       CAST(quantity_ordered * unit_price AS NUMERIC(24, 2)) AS line_amount, sales_channel
FROM rowframe_fixture.sales_order_items;

COMMENT ON VIEW rowframe_fixture.approved_order_details IS
    'Synthetic wholesale order details, one row per order and product.';

CREATE ROLE rowframe_query LOGIN NOINHERIT NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS;
REVOKE CONNECT, TEMPORARY ON DATABASE rowframe_fixture FROM PUBLIC;
REVOKE CREATE ON SCHEMA public FROM PUBLIC;
GRANT CONNECT ON DATABASE rowframe_fixture TO rowframe_query;
GRANT USAGE ON SCHEMA rowframe_fixture TO rowframe_query;
GRANT SELECT ON rowframe_fixture.approved_order_details TO rowframe_query;

COMMIT;
