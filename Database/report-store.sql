--
--  report-store.sql
--  RowFrame
--
--  Copyright (c) 2026 Jerry Hale.
--
--  This file is part of RowFrame and is licensed under the GNU Affero
--  General Public License, version 3 only. See LICENSE for the full text.
--
--  SPDX-License-Identifier: AGPL-3.0-only
--

CREATE DATABASE IF NOT EXISTS rowframe_reports;

CREATE TABLE IF NOT EXISTS rowframe_reports.saved_reports (
    id CHAR(36) CHARACTER SET ascii COLLATE ascii_bin PRIMARY KEY,
    workspace_id VARCHAR(64) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    owner_issuer VARCHAR(255) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    owner_id VARCHAR(255) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    dataset_id VARCHAR(720) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    name VARCHAR(120) NOT NULL,
    definition JSON NOT NULL,
    updated_at DATETIME(6) NOT NULL,
    INDEX reports_by_scope (workspace_id, owner_issuer, owner_id, dataset_id, updated_at, id)
) ENGINE = InnoDB DEFAULT CHARACTER SET utf8mb4;
