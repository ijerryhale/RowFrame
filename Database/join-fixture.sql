--
--  join-fixture.sql
--  RowFrame
--
--  Copyright (c) 2026 Jerry Hale.
--
--  This file is part of RowFrame and is licensed under the GNU Affero
--  General Public License, version 3 only. See LICENSE for the full text.
--
--  SPDX-License-Identifier: AGPL-3.0-only
--

CREATE TABLE rowframe_catalog_targets.location_details (
    site_id BIGINT UNSIGNED NOT NULL,
    location_id BIGINT UNSIGNED NOT NULL,
    label VARCHAR(32),
    UNIQUE KEY location_details_key (site_id, location_id),
    CONSTRAINT location_details_parent FOREIGN KEY (site_id, location_id)
        REFERENCES rowframe_catalog_targets.locations (site_id, location_id)
) ENGINE = InnoDB;

INSERT INTO rowframe_catalog_targets.location_details
VALUES (7, 9, 'Phoenix'), (8, 10, 'Tucson');

CREATE SQL SECURITY DEFINER VIEW rowframe_catalog_views.unique_locations AS
SELECT site_id, location_id FROM rowframe_catalog_targets.locations;

CREATE SQL SECURITY DEFINER VIEW rowframe_catalog_views.repeated_locations AS
SELECT site_id, location_id FROM rowframe_catalog.inspections;

CREATE SQL SECURITY DEFINER VIEW rowframe_catalog_views.unverified_locations AS
SELECT site_id, location_id FROM rowframe_catalog_targets.locations;

GRANT SELECT ON rowframe_catalog_targets.location_details TO 'rowframe_query'@'127.0.0.1';
GRANT SELECT, SHOW VIEW ON rowframe_catalog_views.unique_locations TO 'rowframe_query'@'127.0.0.1';
GRANT SELECT, SHOW VIEW ON rowframe_catalog_views.repeated_locations TO 'rowframe_query'@'127.0.0.1';
GRANT SELECT ON rowframe_catalog_views.unverified_locations TO 'rowframe_query'@'127.0.0.1';
