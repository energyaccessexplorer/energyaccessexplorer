-- pg-delta schema apply --dry-run
-- Execute statements one at a time, in order, on one database session.
-- Stop on the first error and preserve autocommit outside BEGIN/COMMIT blocks.
-- Do not submit this as one multi-statement request or wrap it in one transaction.

BEGIN;
SET LOCAL search_path = pg_catalog;
CREATE TABLE "private"."legacy_sync_rows" ("table_name" text NOT NULL, "row_key" text NOT NULL, "row_hash" text NOT NULL, CONSTRAINT "legacy_sync_rows_pkey" PRIMARY KEY (table_name, row_key));
COMMENT ON TABLE "private"."legacy_sync_rows" IS 'md5 of each raw legacy row tracked by the sync, keyed by its primary or unique key; unkeyed tables use a row-hash fingerprint and duplicate ordinal.';
ALTER TABLE "private"."legacy_sync_rows" ENABLE ROW LEVEL SECURITY;
COMMIT;
