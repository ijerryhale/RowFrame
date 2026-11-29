--
--  002-expand-report-dataset-ids.sql
--  RowFrame
--
--  Copyright (c) 2026 Jerry Hale.
--
--  This file is part of RowFrame and is licensed under the GNU Affero
--  General Public License, version 3 only. See LICENSE for the full text.
--
--  SPDX-License-Identifier: AGPL-3.0-only
--

SET @rowframe_dataset_id_sql = IF(
    EXISTS (SELECT 1 FROM information_schema.columns
        WHERE table_schema = 'rowframe_reports' AND table_name = 'saved_reports'
            AND column_name = 'dataset_id' AND character_maximum_length < 720),
    'ALTER TABLE rowframe_reports.saved_reports
        MODIFY dataset_id VARCHAR(720) CHARACTER SET ascii COLLATE ascii_bin NOT NULL',
    'DO 0'
);
PREPARE rowframe_dataset_ids FROM @rowframe_dataset_id_sql;
EXECUTE rowframe_dataset_ids;
DEALLOCATE PREPARE rowframe_dataset_ids;
