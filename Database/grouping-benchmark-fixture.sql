--
--  grouping-benchmark-fixture.sql
--  RowFrame
--
--  Copyright (c) 2026 Jerry Hale.
--
--  This file is part of RowFrame and is licensed under the GNU Affero
--  General Public License, version 3 only. See LICENSE for the full text.
--
--  SPDX-License-Identifier: AGPL-3.0-only
--

CREATE SCHEMA rowframe_grouping;
CREATE TABLE rowframe_grouping.samples (
    sample INT NOT NULL,
    id INT NOT NULL,
    row_parent VARCHAR(16),
    row_leaf VARCHAR(16),
    column_parent VARCHAR(16),
    column_leaf VARCHAR(16),
    amount DECIMAL(24, 2),
    customer INT,
    PRIMARY KEY (sample, id)
) ENGINE=InnoDB;

INSERT INTO rowframe_grouping.samples
WITH digits AS (
    SELECT 0 AS d UNION ALL SELECT 1 UNION ALL SELECT 2 UNION ALL SELECT 3 UNION ALL SELECT 4
    UNION ALL SELECT 5 UNION ALL SELECT 6 UNION ALL SELECT 7 UNION ALL SELECT 8 UNION ALL SELECT 9
), numbers AS (
    SELECT a.d + 10*b.d + 100*c.d + 1000*d.d + 10000*e.d AS n
    FROM digits a CROSS JOIN digits b CROSS JOIN digits c CROSS JOIN digits d CROSS JOIN digits e
), shapes AS (
    SELECT 1 AS sample, 4096 AS size UNION ALL SELECT 2, 60000 UNION ALL SELECT 3, 48000
    UNION ALL SELECT 4, 36000 UNION ALL SELECT 5, 1000 UNION ALL SELECT 6, 1000
    UNION ALL SELECT 7, 2000 UNION ALL SELECT 8, 3
), grouped AS (
    SELECT sample, n,
        CASE sample
            WHEN 2 THEN (n DIV 6) % 12 WHEN 3 THEN (n DIV 80) % 3 WHEN 4 THEN n % 30
            WHEN 5 THEN n % 101 WHEN 6 THEN n % 60 WHEN 7 THEN (n DIV 24) % 24 ELSE n % 12
        END AS r,
        CASE sample
            WHEN 2 THEN n % 6 WHEN 3 THEN n % 80 WHEN 4 THEN (n * 7) % 30
            WHEN 6 THEN n % 60 WHEN 7 THEN n % 24 ELSE n % 6
        END AS c
    FROM shapes JOIN numbers ON n < size
)
SELECT sample, n + 1, CONCAT('Region ', r DIV 3),
    CASE WHEN sample = 2 AND r = 0 THEN NULL
         WHEN sample = 2 AND r = 1 THEN 'Central' WHEN sample = 2 AND r = 2 THEN 'central'
         ELSE CONCAT('Row ', LPAD(r, 3, '0')) END,
    CONCAT('Channel ', c DIV 2), IF(sample = 2 AND c = 0, NULL, CONCAT('Column ', LPAD(c, 3, '0'))),
    CASE WHEN n = 1 THEN 12345678901234567890.12
         WHEN n % 17 = 0 THEN NULL ELSE ((n % 2001) - 1000) / 100 END,
    IF(n % 11 = 0, NULL, n % 997)
FROM grouped;

-- Gate one aggregate read after it has fetched an InnoDB row. The second
-- connection commits before releasing the gate, while the UNION is in flight.
CREATE SQL SECURITY DEFINER VIEW rowframe_grouping.snapshot_samples AS
SELECT sample, id, row_parent, row_leaf, column_parent, column_leaf, customer,
    amount + IF(id = 2, IF(GET_LOCK('rowframe_rf43_snapshot', 4), RELEASE_LOCK('rowframe_rf43_snapshot') - 1, NULL), 0) AS amount
FROM rowframe_grouping.samples WHERE sample = 8;

GRANT SELECT ON rowframe_grouping.* TO 'rowframe_query'@'127.0.0.1';
GRANT SELECT, UPDATE, LOCK TABLES ON rowframe_grouping.* TO 'rowframe_report_store'@'127.0.0.1';
