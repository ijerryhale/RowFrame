CREATE DATABASE IF NOT EXISTS rowframe_fixture;
CREATE DATABASE IF NOT EXISTS rowframe_reports;

CREATE TABLE IF NOT EXISTS rowframe_reports.saved_reports (
    id CHAR(36) CHARACTER SET ascii COLLATE ascii_bin PRIMARY KEY,
    workspace_id VARCHAR(64) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    owner_issuer VARCHAR(255) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    owner_id VARCHAR(64) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    dataset_id VARCHAR(64) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
    name VARCHAR(120) NOT NULL,
    definition JSON NOT NULL,
    updated_at DATETIME(6) NOT NULL,
    INDEX reports_by_scope (workspace_id, owner_issuer, owner_id, dataset_id, updated_at, id)
) ENGINE = InnoDB DEFAULT CHARACTER SET utf8mb4;

CREATE TABLE IF NOT EXISTS rowframe_fixture.regions (
    region_id BIGINT UNSIGNED PRIMARY KEY,
    region_label VARCHAR(64) NOT NULL
) ENGINE = InnoDB;

CREATE TABLE IF NOT EXISTS rowframe_fixture.channels (
    channel_id BIGINT UNSIGNED PRIMARY KEY,
    channel_label VARCHAR(64) NOT NULL
) ENGINE = InnoDB;

CREATE TABLE IF NOT EXISTS rowframe_fixture.order_lines (
    order_line_id BIGINT UNSIGNED PRIMARY KEY,
    region_id BIGINT UNSIGNED NOT NULL,
    channel_id BIGINT UNSIGNED NOT NULL,
    line_amount DECIMAL(24, 2) NOT NULL,
    FOREIGN KEY (region_id) REFERENCES rowframe_fixture.regions (region_id),
    FOREIGN KEY (channel_id) REFERENCES rowframe_fixture.channels (channel_id)
) ENGINE = InnoDB;

CREATE TABLE IF NOT EXISTS rowframe_fixture.order_event_types (
    event_type_id BIGINT UNSIGNED PRIMARY KEY,
    event_type_name VARCHAR(64) NOT NULL
) ENGINE = InnoDB;

CREATE TABLE IF NOT EXISTS rowframe_fixture.order_events (
    event_id BIGINT UNSIGNED PRIMARY KEY,
    territory_id BIGINT UNSIGNED NOT NULL,
    event_type_id BIGINT UNSIGNED NOT NULL,
    FOREIGN KEY (territory_id) REFERENCES rowframe_fixture.regions (region_id),
    FOREIGN KEY (event_type_id) REFERENCES rowframe_fixture.order_event_types (event_type_id)
) ENGINE = InnoDB;

START TRANSACTION;

INSERT INTO rowframe_fixture.regions (region_id, region_label)
VALUES (9007199254740993, 'West'), (9007199254740994, 'West'), (9007199254740995, 'East')
ON DUPLICATE KEY UPDATE region_id = region_id;

INSERT INTO rowframe_fixture.channels (channel_id, channel_label)
VALUES (12, 'Direct'), (13, 'Partner')
ON DUPLICATE KEY UPDATE channel_id = channel_id;

INSERT INTO rowframe_fixture.order_lines (order_line_id, region_id, channel_id, line_amount)
VALUES
    (1, 9007199254740993, 12, 0.10),
    (2, 9007199254740993, 12, 0.20),
    (3, 9007199254740993, 13, 12345678901234567890.05),
    (4, 9007199254740994, 13, 1.25),
    (5, 9007199254740995, 12, 2.50)
ON DUPLICATE KEY UPDATE order_line_id = order_line_id;

INSERT INTO rowframe_fixture.order_event_types (event_type_id, event_type_name)
VALUES (1, 'Received'), (2, 'Packed'), (3, 'Shipped')
ON DUPLICATE KEY UPDATE event_type_id = event_type_id;

INSERT INTO rowframe_fixture.order_events (event_id, territory_id, event_type_id)
VALUES
    (1, 9007199254740993, 1), (2, 9007199254740993, 1), (3, 9007199254740993, 2),
    (4, 9007199254740994, 2), (5, 9007199254740994, 2),
    (6, 9007199254740994, 3), (7, 9007199254740994, 3),
    (8, 9007199254740995, 1)
ON DUPLICATE KEY UPDATE event_id = event_id;

COMMIT;

CREATE OR REPLACE SQL SECURITY DEFINER VIEW rowframe_fixture.approved_order_lines AS
SELECT
    order_line.order_line_id,
    order_line.region_id,
    regions.region_label,
    order_line.channel_id,
    channels.channel_label,
    order_line.line_amount
FROM rowframe_fixture.order_lines AS order_line
JOIN rowframe_fixture.regions AS regions USING (region_id)
JOIN rowframe_fixture.channels AS channels USING (channel_id);

CREATE OR REPLACE SQL SECURITY DEFINER VIEW rowframe_fixture.approved_order_events AS
SELECT events.event_id, events.territory_id, regions.region_label AS territory_name,
       events.event_type_id, types.event_type_name
FROM rowframe_fixture.order_events AS events
JOIN rowframe_fixture.regions AS regions ON events.territory_id = regions.region_id
JOIN rowframe_fixture.order_event_types AS types USING (event_type_id);
