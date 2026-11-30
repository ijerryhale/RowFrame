--
--  measure-fixture.sql
--  RowFrame
--
--  Copyright (c) 2026 Jerry Hale.
--
--  This file is part of RowFrame and is licensed under the GNU Affero
--  General Public License, version 3 only. See LICENSE for the full text.
--
--  SPDX-License-Identifier: AGPL-3.0-only
--

CREATE DATABASE rowframe_metrics;

CREATE TABLE rowframe_metrics.samples (
    id BIGINT UNSIGNED PRIMARY KEY,
    region VARCHAR(16) NOT NULL,
    channel VARCHAR(16) NOT NULL,
    customer_id BIGINT UNSIGNED,
    units BIGINT,
    currency_code VARCHAR(3),
    line_amount DECIMAL(28, 2),
    normalized_amount DECIMAL(28, 2),
    wide_value DECIMAL(65, 0),
    wide_fraction DECIMAL(65, 2)
) ENGINE = InnoDB;

-- The normalized fixture operand is declared USD, independently of the original currency.
INSERT INTO rowframe_metrics.samples
    (id, region, channel, customer_id, units, currency_code, line_amount, normalized_amount)
VALUES
    (1, 'North', 'Direct',  9007199254740993, -5, 'USD', 1.00, 1.00),
    (2, 'North', 'Direct',  9007199254740993, -6, 'USD', 4.00, 4.00),
    (3, 'North', 'Partner', 9007199254740994, 6, 'USD', 10.00, 10.00),
    (4, 'South', 'Direct',  9007199254740993, NULL, 'USD', NULL, NULL),
    (5, 'South', 'Partner', NULL, 0, 'USD', 0.00, 0.00),
    (6, 'North', 'Direct',  9007199254740994, 8, 'EUR', 11.00, 12.10),
    (7, 'South', 'Other',   9007199254740995, 7, 'EUR', 2.15, 2.36),
    (8, 'South', 'Other',   9007199254740995, NULL, NULL, 7.80, 8.51),
    (9, 'South', 'Other',   NULL, NULL, 'usd', 2.25, 2.50),
    (10, 'North', 'Partner', 9007199254740994, -9223372036854775808, 'USD',
         123456789012345678901.25, 123456789012345678901.25);

UPDATE rowframe_metrics.samples
SET wide_value = REPEAT('9', 65), wide_fraction = CONCAT('-', REPEAT('9', 63), '.78')
WHERE id IN (1, 10);

CREATE TABLE rowframe_metrics.average_ties (
    polarity VARCHAR(8) NOT NULL,
    sample_id INT NOT NULL,
    reading DECIMAL(3, 2),
    PRIMARY KEY (polarity, sample_id)
) ENGINE = InnoDB;

INSERT INTO rowframe_metrics.average_ties
WITH RECURSIVE samples (n) AS (
    SELECT 1 UNION ALL SELECT n + 1 FROM samples WHERE n < 33
)
SELECT 'Positive', n, CASE n WHEN 1 THEN 0.01 WHEN 33 THEN NULL ELSE 0 END FROM samples
UNION ALL
SELECT 'Negative', n, CASE n WHEN 1 THEN -0.01 WHEN 33 THEN NULL ELSE 0 END FROM samples;

CREATE TABLE rowframe_metrics.column_scope (
    id INT PRIMARY KEY,
    amount DECIMAL(12, 2) NOT NULL,
    currency_code VARCHAR(3) NOT NULL
) ENGINE = InnoDB;

INSERT INTO rowframe_metrics.column_scope VALUES (1, 1.00, 'USD'), (2, 2.00, 'EUR');

GRANT SELECT ON rowframe_metrics.samples TO 'rowframe_query'@'127.0.0.1';
GRANT SELECT ON rowframe_metrics.average_ties TO 'rowframe_query'@'127.0.0.1';
GRANT SELECT (id, amount) ON rowframe_metrics.column_scope TO 'rowframe_query'@'127.0.0.1';

CREATE TABLE rowframe_metrics.sales_currency (
    id INT PRIMARY KEY,
    currency_code CHAR(3) NOT NULL,
    gross_sales DECIMAL(12, 2) NOT NULL,
    net_sales DECIMAL(12, 2) NOT NULL,
    unit_sales INT NOT NULL
) ENGINE = InnoDB;

INSERT INTO rowframe_metrics.sales_currency VALUES
    (1, 'USD', 120.25, 110.15, 3),
    (2, 'EUR', 100.00, 92.50, 2),
    (3, 'USD', 7.50, 7.00, 1);

GRANT SELECT ON rowframe_metrics.sales_currency TO 'rowframe_query'@'127.0.0.1';

CREATE TABLE rowframe_metrics.ratio_samples (
    id INT PRIMARY KEY,
    region VARCHAR(16) NOT NULL,
    channel VARCHAR(16) NOT NULL,
    activations DECIMAL(28, 3),
    visits DECIMAL(28, 2),
    precision_top DECIMAL(65, 30),
    precision_bottom DECIMAL(65, 20)
) ENGINE = InnoDB;

INSERT INTO rowframe_metrics.ratio_samples VALUES
    (1, 'North', 'Direct',     1,   2, 72057594037927937.125, 2),
    (2, 'North', 'Partner',    9,  90, 0.499999999999999999999999999999, 1),
    (3, 'North', 'Partner', NULL, 100, NULL, NULL),
    (4, 'North', 'Partner',  500, NULL, NULL, NULL),
    (5, 'South', 'Direct',     7,   0, NULL, NULL),
    (6, 'South', 'Retail',  NULL, NULL, NULL, NULL),
    (7, 'South', 'Partner',    1,   6, NULL, NULL),
    (8, 'West',  'Direct',    -1,  32, NULL, NULL),
    (9, 'East',  'Direct',     1,  32, NULL, NULL);

UPDATE rowframe_metrics.ratio_samples
SET precision_top = CONCAT('-', REPEAT('9', 35), '.', REPEAT('78', 15)), precision_bottom = 1
WHERE id IN (8, 9);

GRANT SELECT ON rowframe_metrics.ratio_samples TO 'rowframe_query'@'127.0.0.1';

CREATE TABLE rowframe_metrics.hierarchy_budget (
    sample_case INT NOT NULL,
    row_parent INT NOT NULL,
    row_leaf INT NOT NULL,
    column_parent INT NOT NULL,
    column_leaf INT NOT NULL
) ENGINE = InnoDB;

INSERT INTO rowframe_metrics.hierarchy_budget
WITH RECURSIVE sample_numbers (n) AS (
    SELECT 1 UNION ALL SELECT n + 1 FROM sample_numbers WHERE n < 100
)
SELECT 1, n, n, n, n FROM sample_numbers WHERE n <= 36
UNION ALL
SELECT 2, (r.n - 1) DIV 5, r.n, (c.n - 1) DIV 5, c.n
FROM sample_numbers r CROSS JOIN sample_numbers c WHERE r.n <= 20 AND c.n <= 20
UNION ALL
SELECT 3, IF(r.n = 1 AND c.n = 20, 1, 0), r.n, 0, c.n
FROM sample_numbers r CROSS JOIN sample_numbers c WHERE r.n <= 19 AND c.n <= 25 AND (r.n > 1 OR c.n >= 20)
UNION ALL
SELECT 4, IF(n = 100, 1, 0), n, 0, n FROM sample_numbers;

GRANT SELECT ON rowframe_metrics.hierarchy_budget TO 'rowframe_query'@'127.0.0.1';
