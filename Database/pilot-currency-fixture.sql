--
--  pilot-currency-fixture.sql
--  RowFrame
--
--  Copyright (c) 2026 Jerry Hale.
--
--  This file is part of RowFrame and is licensed under the GNU Affero
--  General Public License, version 3 only. See LICENSE for the full text.
--
--  SPDX-License-Identifier: AGPL-3.0-only
--

CREATE TABLE rowframe_catalog.pilot_currency_cases (
    line_id INT UNSIGNED PRIMARY KEY,
    customer_number BIGINT UNSIGNED NOT NULL,
    customer_label VARCHAR(64) NOT NULL,
    product_line_key INT UNSIGNED,
    currency_code CHAR(3) CHARACTER SET ascii COLLATE ascii_bin,
    line_amount DECIMAL(16, 2)
) ENGINE = InnoDB DEFAULT CHARACTER SET utf8mb4;

INSERT INTO rowframe_catalog.pilot_currency_cases VALUES
    (1, 124, 'Twin Outfitters', 12, 'USD', 10.00),
    (2, 124, 'Twin Outfitters', NULL, 'USD', NULL),
    (3, 141, 'Twin Outfitters', 13, 'USD', 20.00),
    (4, 141, 'Twin Outfitters', 12, 'EUR', 9.00),
    (5, 145, 'Other Outfitters', 14, 'EUR', 15.00),
    (6, 145, 'Other Outfitters', NULL, NULL, 7.00);

GRANT SELECT ON rowframe_catalog.pilot_currency_cases TO 'rowframe_query'@'127.0.0.1';
