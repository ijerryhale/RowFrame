--
--  postgres-join-fixture.sql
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

CREATE SCHEMA rf64_joins;
GRANT USAGE ON SCHEMA rf64_joins TO rowframe_query;
CREATE TABLE rf64_joins."Location Directory" (
    loc INTEGER,
    zone TEXT COLLATE "C",
    badge TEXT,
    private_note TEXT,
    PRIMARY KEY (loc, zone) INCLUDE (badge)
);
INSERT INTO rf64_joins."Location Directory" VALUES
    (7, 'north', 'North', 'private N'), (7, 'south', 'South', 'private S'),
    (9, 'north', NULL, 'private U'), (8, 'south', 'Remote', 'private R');
GRANT SELECT (loc, zone, badge) ON rf64_joins."Location Directory" TO rowframe_query;

CREATE TABLE rf64_joins.visits (
    visit_id BIGINT PRIMARY KEY,
    z_location INTEGER,
    a_region TEXT COLLATE "C",
    badge TEXT,
    CONSTRAINT visit_location_fk FOREIGN KEY (z_location, a_region)
        REFERENCES rf64_joins."Location Directory" (loc, zone)
);
INSERT INTO rf64_joins.visits VALUES
    (1, 7, 'north', 'North'), (2, 7, 'south', 'South'), (3, NULL, 'north', 'Unmatched'),
    (4, 9, 'north', NULL), (5, 8, 'south', 'Remote');
GRANT SELECT ON rf64_joins.visits TO rowframe_query;

CREATE TABLE rf64_joins.view_rows (
    loc INTEGER, zone TEXT COLLATE "C", badge TEXT
);
INSERT INTO rf64_joins.view_rows SELECT loc, zone, badge FROM rf64_joins."Location Directory";
CREATE VIEW rf64_joins.location_view AS SELECT loc, zone, badge FROM rf64_joins.view_rows;
GRANT SELECT ON rf64_joins.location_view TO rowframe_query;

CREATE TABLE rf64_joins.partial_key (loc INTEGER, zone TEXT COLLATE "C", enabled BOOLEAN);
CREATE UNIQUE INDEX partial_location_key ON rf64_joins.partial_key (loc, zone) WHERE enabled;
CREATE TABLE rf64_joins.expression_key (loc INTEGER, zone TEXT COLLATE "C");
CREATE UNIQUE INDEX expression_location_key ON rf64_joins.expression_key ((loc + 0), zone);
CREATE TABLE rf64_joins.collation_key (loc INTEGER, zone TEXT COLLATE "C");
CREATE UNIQUE INDEX other_collation_key ON rf64_joins.collation_key (loc, zone COLLATE "POSIX");
CREATE TABLE rf64_joins.invalid_key (loc INTEGER, zone TEXT COLLATE "C");
INSERT INTO rf64_joins.invalid_key VALUES (7, 'north'), (7, 'north');
GRANT SELECT ON rf64_joins.partial_key, rf64_joins.expression_key, rf64_joins.collation_key, rf64_joins.invalid_key TO rowframe_query;

CREATE TABLE rf64_joins.partitioned_locations (loc INTEGER, zone TEXT COLLATE "C", PRIMARY KEY (loc, zone))
    PARTITION BY LIST (zone);
CREATE TABLE rf64_joins.partitioned_locations_north PARTITION OF rf64_joins.partitioned_locations FOR VALUES IN ('north');
GRANT SELECT ON rf64_joins.partitioned_locations TO rowframe_query;

CREATE TABLE rf64_joins.standalone_unique (loc INTEGER, zone TEXT COLLATE "C", description TEXT);
CREATE UNIQUE INDEX standalone_location_key ON rf64_joins.standalone_unique (zone, loc) INCLUDE (description);
GRANT SELECT ON rf64_joins.standalone_unique TO rowframe_query;

COMMIT;

-- PostgreSQL leaves an invalid index entry when the concurrent uniqueness check fails.
\set ON_ERROR_STOP off
CREATE UNIQUE INDEX CONCURRENTLY invalid_location_key ON rf64_joins.invalid_key (loc, zone);
\set ON_ERROR_STOP on
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_index
        WHERE indexrelid = 'rf64_joins.invalid_location_key'::pg_catalog.regclass AND NOT indisvalid) THEN
        RAISE EXCEPTION 'Expected an invalid unique index';
    END IF;
END $$;
