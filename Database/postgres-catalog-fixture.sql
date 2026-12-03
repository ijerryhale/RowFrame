--
--  postgres-catalog-fixture.sql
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

CREATE SCHEMA "Catalog Sales";
GRANT USAGE ON SCHEMA "Catalog Sales" TO rowframe_query;

CREATE TABLE "Catalog Sales"."Orders. Q4" (
    "Order ID" BIGINT NOT NULL,
    "Amount" NUMERIC(12, 2),
    label VARCHAR(40),
    is_paid BOOLEAN NOT NULL,
    shipped_on DATE,
    metadata JSONB,
    secret TEXT,
    discarded TEXT
);
ALTER TABLE "Catalog Sales"."Orders. Q4" DROP COLUMN discarded;
COMMENT ON TABLE "Catalog Sales"."Orders. Q4" IS 'Quarterly order catalog.';
COMMENT ON COLUMN "Catalog Sales"."Orders. Q4"."Amount" IS 'Amount before tax.';
COMMENT ON COLUMN "Catalog Sales"."Orders. Q4".secret IS 'Hidden shipping instructions.';
GRANT SELECT ("Order ID", "Amount", label, is_paid, shipped_on, metadata)
    ON "Catalog Sales"."Orders. Q4" TO rowframe_query;

CREATE TABLE "Catalog Sales".unreadable (id BIGINT);
GRANT UPDATE (id) ON "Catalog Sales".unreadable TO rowframe_query;
CREATE TABLE "Catalog Sales".unsupported (external_id UUID);
GRANT SELECT ON "Catalog Sales".unsupported TO rowframe_query;

CREATE MATERIALIZED VIEW "Catalog Sales".materialized_orders AS SELECT "Order ID" FROM "Catalog Sales"."Orders. Q4";
GRANT SELECT ON "Catalog Sales".materialized_orders TO rowframe_query;

CREATE SCHEMA rf61_denied;
CREATE TABLE rf61_denied.hidden (id BIGINT);
GRANT SELECT ON rf61_denied.hidden TO rowframe_query;

CREATE SCHEMA rf61_views;
GRANT USAGE ON SCHEMA rf61_views TO rowframe_query;
CREATE VIEW rf61_views."Current ""Orders""" AS SELECT "Order ID", secret FROM "Catalog Sales"."Orders. Q4";
COMMENT ON VIEW rf61_views."Current ""Orders""" IS 'Approved subset of order fields.';
GRANT SELECT ("Order ID") ON rf61_views."Current ""Orders""" TO rowframe_query;
CREATE VIEW rf61_views.unapproved AS SELECT "Order ID" FROM "Catalog Sales"."Orders. Q4";
GRANT SELECT ON rf61_views.unapproved TO rowframe_query;

DO $$
DECLARE
    relation TEXT;
BEGIN
    FOR index IN 1..53 LOOP
        relation := 'page_' || pg_catalog.lpad(index::text, 2, '0');
        EXECUTE pg_catalog.format('CREATE TABLE "Catalog Sales".%I (value INTEGER)', relation);
        EXECUTE pg_catalog.format('GRANT SELECT ON "Catalog Sales".%I TO rowframe_query', relation);
    END LOOP;
    EXECUTE 'CREATE TABLE "Catalog Sales".too_wide (' || (
        SELECT pg_catalog.string_agg(pg_catalog.format('column_%s INTEGER', i), ',')
        FROM pg_catalog.generate_series(1, 257) AS i
    ) || ')';
END $$;
GRANT SELECT ON "Catalog Sales".too_wide TO rowframe_query;

CREATE SCHEMA rf63_sales;
GRANT USAGE ON SCHEMA rf63_sales TO rowframe_query;
CREATE TABLE rf63_sales.curated_orders (
    order_id BIGINT PRIMARY KEY,
    "Order Date" DATE NOT NULL,
    quantity INTEGER NOT NULL,
    amount NUMERIC(12, 2) NOT NULL,
    currency_code CHAR(3) NOT NULL,
    public_note TEXT,
    private_note TEXT
);
GRANT SELECT (order_id, "Order Date", quantity, amount, currency_code, public_note)
    ON rf63_sales.curated_orders TO rowframe_query;
INSERT INTO rf63_sales.curated_orders VALUES
    (1, '2024-02-12', 2, 299.90, 'USD', 'Fulfilled', 'Internal'),
    (2, '2024-02-13', 1, 59.00, 'USD', 'Fulfilled', 'Internal');

CREATE TABLE rf63_sales.calendar_events (
    id INTEGER PRIMARY KEY,
    business_date DATE,
    wall_at TIMESTAMP,
    event_at TIMESTAMPTZ
);
INSERT INTO rf63_sales.calendar_events VALUES
    (1, '2024-02-29', '2024-02-29 23:59:59', '2024-03-01 04:59:59+00'),
    (2, '2024-03-01', '2024-03-01 00:00:00', '2024-03-01 05:00:00+00'),
    (3, '2024-03-10', '2024-03-10 01:59:59', '2024-03-10 06:59:59+00'),
    (4, '2024-03-10', '2024-03-10 03:00:00', '2024-03-10 07:00:00+00'),
    (5, '2024-03-31', '2024-03-31 23:59:59', '2024-04-01 03:59:59+00'),
    (6, '2024-04-01', '2024-04-01 00:00:00', '2024-04-01 04:00:00+00'),
    (7, '2024-11-03', '2024-11-03 01:30:00', '2024-11-03 05:30:00+00'),
    (8, '2024-11-03', '2024-11-03 01:30:00', '2024-11-03 06:30:00+00'),
    (9, '2024-11-30', '2024-11-30 23:59:59', '2024-12-01 04:59:59+00'),
    (10, '2024-12-01', '2024-12-01 00:00:00', '2024-12-01 05:00:00+00'),
    (11, NULL, NULL, NULL);
CREATE TABLE rf63_sales.profile_sample AS SELECT n AS sample_id FROM generate_series(1, 1005) AS n;
CREATE TABLE rf63_sales.search_sample (choice TEXT);
INSERT INTO rf63_sales.search_sample VALUES
    (NULL), (''), ('Café'), (U&'Cafe\0301'), ('Straße'), (repeat('z', 4096)), (repeat('z', 4097));
GRANT SELECT ON rf63_sales.calendar_events, rf63_sales.profile_sample, rf63_sales.search_sample TO rowframe_query;

CREATE TABLE rf63_sales.measure_checks (
    customer_number BIGINT NOT NULL,
    area TEXT NOT NULL,
    amount NUMERIC(90, 20),
    currency_code TEXT,
    numerator NUMERIC(90, 20),
    denominator NUMERIC(90, 20)
);
INSERT INTO rf63_sales.measure_checks VALUES
    (124, 'sales', 900719925474099312345678901234567890.12345678901234567891, 'USD', 1, 6),
    (141, 'sales', 0.00000000000000000009, 'USD', NULL, 50),
    (145, 'sales', 17, 'EUR', 1000, 2),
    (124, 'rounding', 4.005, 'USD', -1.2345, 1),
    (124, 'rounding', NULL, 'USD', 100, NULL),
    (124, 'near-tie', NULL, 'USD', 246899999999999999999.99999999999999999999, 200000000000000000000),
    (141, 'zero', NULL, 'USD', 1, 0),
    (124, 'mixed', 6, 'EUR', 1, 2),
    (141, 'mixed', 5, 'USD', 1, 2),
    (124, 'unknown', 1, NULL, 1, 2),
    (141, 'unknown', 1, 'USD', 1, 2),
    (124, 'malformed', 1, 'usd', 1, 2);
GRANT SELECT ON rf63_sales.measure_checks TO rowframe_query;

CREATE SCHEMA rf68_limits;
GRANT USAGE ON SCHEMA rf68_limits TO rowframe_query;

CREATE TABLE rf68_limits.lock_target (n INTEGER NOT NULL);
INSERT INTO rf68_limits.lock_target VALUES (1);
CREATE VIEW rf68_limits.slow_read AS
    SELECT 1 AS n FROM pg_catalog.pg_sleep(20);
CREATE VIEW rf68_limits.delayed_read AS
    SELECT 1 AS n FROM pg_catalog.pg_sleep(0.8);
CREATE VIEW rf68_limits.redaction AS
    SELECT 'rf68-private-result-78a2'::text AS label, 'rf68-private-filter-e42d'::text AS scope;
CREATE VIEW rf68_limits.bad_value AS
    SELECT (pg_catalog.current_setting('application_name') || 'rf68-private-server-error-1c79')::integer AS n;
CREATE TABLE rf68_limits.private_rows (n INTEGER NOT NULL);
INSERT INTO rf68_limits.private_rows VALUES (1);
CREATE VIEW rf68_limits.revoked_source WITH (security_invoker = true) AS SELECT n FROM rf68_limits.private_rows;

DO $$
BEGIN
    EXECUTE 'CREATE VIEW rf68_limits.axes AS SELECT n, n AS lane, ' ||
        (SELECT string_agg(pg_catalog.format('n AS dimension_%s', column_number), ', ' ORDER BY column_number)
         FROM pg_catalog.generate_series(1, 44) AS column_number) ||
        ' FROM pg_catalog.generate_series(1, 180) AS n';
END $$;

GRANT SELECT ON rf68_limits.lock_target, rf68_limits.slow_read, rf68_limits.delayed_read,
    rf68_limits.redaction, rf68_limits.bad_value, rf68_limits.revoked_source, rf68_limits.axes TO rowframe_query;

COMMIT;
