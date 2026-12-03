--
--  postgres-benchmark-fixture.sql
--  RowFrame
--
--  Copyright (c) 2026 Jerry Hale.
--
--  This file is part of RowFrame and is licensed under the GNU Affero
--  General Public License, version 3 only. See LICENSE for the full text.
--
--  SPDX-License-Identifier: AGPL-3.0-only
--

CREATE SCHEMA rowframe_catalog;
CREATE TABLE rowframe_catalog.rf32_navigation (
    id integer PRIMARY KEY, row_group integer, row_item text, column_group integer, column_item text,
    sample_value numeric(21,2), customer_id integer, wide_row integer
);
INSERT INTO rowframe_catalog.rf32_navigation
SELECT id, (id - 1) / 8 + 1, lpad(id::text, 2, '0'), (id - 1) / 8 + 1, lpad(id::text, 2, '0'),
       CASE WHEN id = 1 THEN 9007199254740993.01 WHEN id < 48 THEN id END, id % 4, (id - 1) % 11 + 1
FROM generate_series(1, 48) AS ids(id);

CREATE SCHEMA rowframe_grouping;
CREATE TABLE rowframe_grouping.samples (
    sample integer NOT NULL, id integer NOT NULL, row_parent text COLLATE "C", row_leaf text COLLATE "C",
    column_parent text COLLATE "C", column_leaf text COLLATE "C", amount numeric(24,2), customer integer,
    PRIMARY KEY (sample, id)
);
INSERT INTO rowframe_grouping.samples
WITH shapes(sample, size) AS (VALUES (2, 60000), (3, 48000), (4, 36000)), grouped AS (
    SELECT sample, n,
           CASE sample WHEN 2 THEN (n / 6) % 12 WHEN 3 THEN (n / 80) % 3 ELSE n % 30 END AS r,
           CASE sample WHEN 2 THEN n % 6 WHEN 3 THEN n % 80 ELSE (n * 7) % 30 END AS c
    FROM shapes CROSS JOIN LATERAL generate_series(0, size - 1) AS numbers(n)
)
SELECT sample, n + 1, 'Region ' || (r / 3),
       CASE WHEN sample = 2 AND r = 0 THEN NULL WHEN sample = 2 AND r = 1 THEN 'Central'
            WHEN sample = 2 AND r = 2 THEN 'central' ELSE 'Row ' || lpad(r::text, 3, '0') END,
       'Channel ' || (c / 2), CASE WHEN sample <> 2 OR c <> 0 THEN 'Column ' || lpad(c::text, 3, '0') END,
       CASE WHEN n = 1 THEN 12345678901234567890.12 WHEN n % 17 <> 0 THEN ((n % 2001) - 1000) / 100.00 END,
       CASE WHEN n % 11 <> 0 THEN n % 997 END
FROM grouped;

GRANT USAGE ON SCHEMA rowframe_catalog, rowframe_grouping TO rowframe_query;
GRANT SELECT ON rowframe_catalog.rf32_navigation, rowframe_grouping.samples TO rowframe_query;
ANALYZE rowframe_grouping.samples;
