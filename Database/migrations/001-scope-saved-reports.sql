--
--  001-scope-saved-reports.sql
--  RowFrame
--
--  Copyright (c) 2026 Jerry Hale.
--
--  This file is part of RowFrame and is licensed under the GNU Affero
--  General Public License, version 3 only. See LICENSE for the full text.
--
--  SPDX-License-Identifier: AGPL-3.0-only
--

-- Before RF11, reports could only be written in Development. The saved
-- owner_id is already the verified subject from the Development issuer.
SET @rowframe_scope_sql = IF(
    EXISTS (SELECT 1 FROM information_schema.columns
        WHERE table_schema = 'rowframe_reports' AND table_name = 'saved_reports' AND column_name = 'workspace_id'),
    'DO 0',
    'ALTER TABLE rowframe_reports.saved_reports
        ADD COLUMN workspace_id VARCHAR(64) CHARACTER SET ascii COLLATE ascii_bin NOT NULL DEFAULT ''fixture'' AFTER id,
        ADD COLUMN owner_issuer VARCHAR(255) CHARACTER SET ascii COLLATE ascii_bin NOT NULL DEFAULT ''https://127.0.0.1:8444'' AFTER workspace_id,
        DROP INDEX reports_by_owner,
        ADD INDEX reports_by_scope (workspace_id, owner_issuer, owner_id, dataset_id, updated_at, id)'
);
PREPARE rowframe_scope FROM @rowframe_scope_sql;
EXECUTE rowframe_scope;
DEALLOCATE PREPARE rowframe_scope;

-- New writes supply the full scope. This also completes a retry after the
-- first ALTER succeeded and the session ended before removing the defaults.
SET @rowframe_scope_sql = IF(
    EXISTS (SELECT 1 FROM information_schema.columns
        WHERE table_schema = 'rowframe_reports' AND table_name = 'saved_reports'
            AND column_name IN ('workspace_id', 'owner_issuer') AND column_default IS NOT NULL),
    'ALTER TABLE rowframe_reports.saved_reports ALTER COLUMN workspace_id DROP DEFAULT, ALTER COLUMN owner_issuer DROP DEFAULT',
    'DO 0'
);
PREPARE rowframe_scope FROM @rowframe_scope_sql;
EXECUTE rowframe_scope;
DEALLOCATE PREPARE rowframe_scope;
