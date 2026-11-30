--
--  grid-benchmark-fixture.sql
--  RowFrame
--
--  Copyright (c) 2026 Jerry Hale.
--
--  This file is part of RowFrame and is licensed under the GNU Affero
--  General Public License, version 3 only. See LICENSE for the full text.
--
--  SPDX-License-Identifier: AGPL-3.0-only
--

CREATE TABLE rowframe_catalog.rf32_navigation (
    id INT PRIMARY KEY, row_group INT, row_item CHAR(2), column_group INT, column_item CHAR(2),
    sample_value DECIMAL(21,2), customer_id INT, wide_row INT
);

INSERT INTO rowframe_catalog.rf32_navigation
WITH RECURSIVE items (id) AS (SELECT 1 UNION ALL SELECT id + 1 FROM items WHERE id < 48)
SELECT id, (id - 1) DIV 8 + 1, LPAD(id, 2, '0'), (id - 1) DIV 8 + 1, LPAD(id, 2, '0'),
       IF(id = 1, 9007199254740993.01, IF(id = 48, NULL, id)), id MOD 4, (id - 1) MOD 11 + 1
FROM items;

GRANT SELECT ON rowframe_catalog.rf32_navigation TO 'rowframe_query'@'127.0.0.1';
