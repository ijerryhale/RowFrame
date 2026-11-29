--
--  date-bucket-fixture.sql
--  RowFrame
--
--  Copyright (c) 2026 Jerry Hale.
--
--  This file is part of RowFrame and is licensed under the GNU Affero
--  General Public License, version 3 only. See LICENSE for the full text.
--
--  SPDX-License-Identifier: AGPL-3.0-only
--

SET SESSION time_zone = '+00:00';
CREATE DATABASE rowframe_calendar;

CREATE TABLE rowframe_calendar.events (
    id INT PRIMARY KEY,
    booked_on DATE,
    occurred_at TIMESTAMP(6) NULL,
    wall_clock DATETIME(6),
    note VARCHAR(32)
) ENGINE = InnoDB;

INSERT INTO rowframe_calendar.events (id, booked_on, occurred_at) VALUES
    (1,  '2024-03-01', '2024-03-01 04:59:59.999999'),
    (2,  '2024-03-01', '2024-03-01 05:00:00.000000'),
    (3,  '2024-03-10', '2024-03-10 06:59:59.999999'),
    (4,  '2024-03-10', '2024-03-10 07:00:00.000000'),
    (5,  '2024-04-01', '2024-04-01 03:59:59.999999'),
    (6,  '2024-04-01', '2024-04-01 04:00:00.000000'),
    (7,  '2024-11-03', '2024-11-03 05:30:00.000000'),
    (8,  '2024-11-03', '2024-11-03 06:30:00.000000'),
    (9,  '2025-01-01', '2025-01-01 04:59:59.999999'),
    (10, '2025-01-01', '2025-01-01 05:00:00.000000'),
    (11, NULL, NULL),
    (12, NULL, '2025-04-01 04:00:00.000000'),
    (13, '2023-12-31', NULL);

UPDATE rowframe_calendar.events SET note = '' WHERE id = 4;
UPDATE rowframe_calendar.events SET note = ' ' WHERE id = 5;

CREATE SQL SECURITY DEFINER VIEW rowframe_calendar.recent_events AS
    SELECT id, booked_on, occurred_at FROM rowframe_calendar.events WHERE id <= 6;

GRANT SELECT ON rowframe_calendar.events TO 'rowframe_query'@'127.0.0.1';
GRANT SELECT (id, booked_on) ON rowframe_calendar.recent_events TO 'rowframe_query'@'127.0.0.1';
