--
--  joined-pivot-fixture.sql
--  RowFrame
--
--  Copyright (c) 2026 Jerry Hale.
--
--  This file is part of RowFrame and is licensed under the GNU Affero
--  General Public License, version 3 only. See LICENSE for the full text.
--
--  SPDX-License-Identifier: AGPL-3.0-only
--

CREATE SCHEMA rowframe_join_base;
CREATE SCHEMA rowframe_join_target;

CREATE TABLE rowframe_join_target.orders (
    site_id BIGINT UNSIGNED NOT NULL,
    order_id BIGINT UNSIGNED NOT NULL,
    customer_label VARCHAR(32),
    parent_amount DECIMAL(24, 2),
    currency_code CHAR(3) NOT NULL DEFAULT 'USD',
    internal_label VARCHAR(32),
    PRIMARY KEY (site_id, order_id)
) ENGINE = InnoDB;

INSERT INTO rowframe_join_target.orders (site_id, order_id, customer_label, parent_amount, internal_label) VALUES
    (1, 42, 'Retail', 200, 'Hidden 1'), (2, 42, 'Business', 300, 'Hidden 2'),
    (1, 43, NULL, 5, 'Hidden 3'), (2, 45, 'Retail', 400, 'Hidden 4'),
    (3, 99, 'Outside', 500, 'Hidden 5');

CREATE TABLE rowframe_join_base.order_lines (
    line_id BIGINT UNSIGNED PRIMARY KEY,
    site_id BIGINT UNSIGNED,
    order_id BIGINT UNSIGNED NOT NULL,
    channel VARCHAR(16) NOT NULL,
    batch CHAR(1) NOT NULL,
    line_amount DECIMAL(24, 2),
    currency_code CHAR(3) NOT NULL DEFAULT 'USD',
    rf_join_column_0 VARCHAR(16) NOT NULL DEFAULT 'base field',
    `order``group` VARCHAR(32) NOT NULL DEFAULT 'Owner''s group'
) ENGINE = InnoDB;

INSERT INTO rowframe_join_base.order_lines (line_id, site_id, order_id, channel, batch, line_amount) VALUES
    (1, 1, 42, 'Web', 'A', 0.10), (2, 1, 42, 'Store', 'A', 0.20), (3, 2, 42, 'Web', 'A', 10.05),
    (4, 1, 99, 'Web', 'A', 5.05), (5, NULL, 42, 'Store', 'A', 7.00), (6, 1, 43, 'Web', 'A', NULL),
    (7, 2, 45, 'Store', 'A', 12345678901234567890.25), (8, 3, 99, 'Web', 'B', 20.00),
    (9, 1, 42, 'Web', 'B', 2.00);

UPDATE rowframe_join_base.order_lines SET `order``group` = 'Other group' WHERE line_id = 2;

CREATE SQL SECURITY DEFINER VIEW rowframe_join_target.order_directory AS
SELECT site_id, order_id, customer_label FROM rowframe_join_target.orders;

-- Division lets the fixture present different data to metadata and data-read sessions.
CREATE SQL SECURITY DEFINER VIEW rowframe_join_target.session_directory AS
SELECT site_id, order_id, customer_label FROM rowframe_join_target.orders
UNION ALL
SELECT site_id, order_id, customer_label FROM rowframe_join_target.orders
WHERE site_id = 1 AND order_id = 42 AND (1 / 10000) > 0;

GRANT SELECT ON rowframe_join_base.order_lines TO 'rowframe_query'@'127.0.0.1';
GRANT SELECT ON rowframe_join_target.orders TO 'rowframe_query'@'127.0.0.1';
GRANT SELECT, SHOW VIEW ON rowframe_join_target.order_directory TO 'rowframe_query'@'127.0.0.1';
GRANT SELECT, SHOW VIEW ON rowframe_join_target.session_directory TO 'rowframe_query'@'127.0.0.1';
