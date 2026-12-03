--
--  postgres-report-store.sql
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

CREATE SCHEMA IF NOT EXISTS rowframe_reports;

CREATE TABLE IF NOT EXISTS rowframe_reports.saved_reports (
    id uuid PRIMARY KEY,
    workspace_id varchar(64) COLLATE "C" NOT NULL,
    owner_issuer varchar(255) COLLATE "C" NOT NULL,
    owner_id varchar(255) COLLATE "C" NOT NULL,
    dataset_id varchar(720) COLLATE "C" NOT NULL,
    name varchar(120) NOT NULL,
    definition json NOT NULL CHECK (pg_catalog.json_typeof(definition) = 'object'),
    updated_at timestamptz(6) NOT NULL
);

CREATE INDEX IF NOT EXISTS reports_by_scope ON rowframe_reports.saved_reports
    (workspace_id, owner_issuer, owner_id, updated_at DESC, id);

COMMIT;
