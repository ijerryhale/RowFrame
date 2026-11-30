--
--  003-expand-report-owner-ids.sql
--  RowFrame
--
--  Copyright (c) 2026 Jerry Hale.
--
--  This file is part of RowFrame and is licensed under the GNU Affero
--  General Public License, version 3 only. See LICENSE for the full text.
--
--  SPDX-License-Identifier: AGPL-3.0-only
--

SET @rowframe_owner_id_sql = IF(
    EXISTS (SELECT 1 FROM information_schema.columns
        WHERE table_schema = 'rowframe_reports' AND table_name = 'saved_reports'
            AND column_name = 'owner_id' AND character_maximum_length < 255),
    'ALTER TABLE rowframe_reports.saved_reports
        MODIFY owner_id VARCHAR(255) CHARACTER SET ascii COLLATE ascii_bin NOT NULL',
    'DO 0'
);
PREPARE rowframe_owner_ids FROM @rowframe_owner_id_sql;
EXECUTE rowframe_owner_ids;
DEALLOCATE PREPARE rowframe_owner_ids;
