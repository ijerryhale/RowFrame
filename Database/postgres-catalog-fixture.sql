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

COMMIT;
