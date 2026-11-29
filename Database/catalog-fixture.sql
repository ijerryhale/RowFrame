--
--  catalog-fixture.sql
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
CREATE SCHEMA rowframe_catalog_targets;
CREATE SCHEMA rowframe_catalog_views;
CREATE SCHEMA rowframe_catalog_outside;

CREATE TABLE rowframe_catalog_targets.locations (
    location_id BIGINT UNSIGNED NOT NULL,
    site_id BIGINT UNSIGNED NOT NULL,
    code VARCHAR(32) NOT NULL,
    PRIMARY KEY (site_id, location_id),
    UNIQUE KEY location_code (code, site_id)
) ENGINE = InnoDB;

CREATE TABLE rowframe_catalog_targets.hidden_location (
    id BIGINT UNSIGNED PRIMARY KEY
) ENGINE = InnoDB;

CREATE TABLE rowframe_catalog_outside.outside_location (
    id BIGINT UNSIGNED PRIMARY KEY
) ENGINE = InnoDB;

CREATE TABLE rowframe_catalog.inspections (
    inspection_id BIGINT UNSIGNED PRIMARY KEY,
    location_id BIGINT UNSIGNED NOT NULL,
    site_id BIGINT UNSIGNED NOT NULL,
    hidden_id BIGINT UNSIGNED,
    outside_id BIGINT UNSIGNED,
    reading DECIMAL(12, 3),
    reference VARCHAR(32),
    UNIQUE KEY reading_reference (reference(5), location_id),
    CONSTRAINT inspection_location FOREIGN KEY (site_id, location_id)
        REFERENCES rowframe_catalog_targets.locations (site_id, location_id),
    CONSTRAINT inspection_hidden FOREIGN KEY (hidden_id)
        REFERENCES rowframe_catalog_targets.hidden_location (id),
    CONSTRAINT inspection_outside FOREIGN KEY (outside_id)
        REFERENCES rowframe_catalog_outside.outside_location (id)
) ENGINE = InnoDB COMMENT = 'Recorded site inspections and readings.';

CREATE TABLE rowframe_catalog.column_scope (
    visible_id INT PRIMARY KEY,
    hidden_text VARCHAR(20),
    UNIQUE KEY mixed_key (visible_id, hidden_text)
) ENGINE = InnoDB;

CREATE TABLE rowframe_catalog.write_only (id INT PRIMARY KEY) ENGINE = InnoDB;
CREATE TABLE rowframe_catalog_views.table_in_view_list (id INT PRIMARY KEY) ENGINE = InnoDB;

CREATE SQL SECURITY DEFINER VIEW rowframe_catalog_views.inspection_summary AS
SELECT site_id, reading FROM rowframe_catalog.inspections;

INSERT INTO rowframe_catalog_targets.locations (location_id, site_id, code)
VALUES (9, 7, 'PHX'), (10, 8, 'TUS'), (11, 7, 'MESA');
INSERT INTO rowframe_catalog.inspections (inspection_id, location_id, site_id, reading, reference)
VALUES (9007199254740993, 9, 7, 2.125, 'West'),
       (9007199254740994, 10, 8, 3.500, 'West'),
       (9007199254740995, 9, 7, NULL, NULL);
INSERT INTO rowframe_catalog.column_scope (visible_id, hidden_text) VALUES (12, 'Private fixture text');

GRANT SELECT ON rowframe_catalog.inspections TO 'rowframe_query'@'127.0.0.1';
GRANT SELECT (visible_id) ON rowframe_catalog.column_scope TO 'rowframe_query'@'127.0.0.1';
GRANT INSERT ON rowframe_catalog.write_only TO 'rowframe_query'@'127.0.0.1';
GRANT SELECT ON rowframe_catalog_targets.locations TO 'rowframe_query'@'127.0.0.1';
GRANT SELECT ON rowframe_catalog_views.inspection_summary TO 'rowframe_query'@'127.0.0.1';
GRANT SELECT ON rowframe_catalog_views.table_in_view_list TO 'rowframe_query'@'127.0.0.1';
GRANT SELECT ON rowframe_catalog_outside.outside_location TO 'rowframe_query'@'127.0.0.1';
