-- pg-delta schema apply --dry-run
-- Execute statements one at a time, in order, on one database session.
-- Stop on the first error and preserve autocommit outside BEGIN/COMMIT blocks.
-- Do not submit this as one multi-statement request or wrap it in one transaction.

BEGIN;
SET LOCAL search_path = pg_catalog;
CREATE TABLE "private"."legacy_cutover" ("at" timestamp with time zone NOT NULL DEFAULT now(), "by" text NOT NULL DEFAULT CURRENT_USER, "single" boolean NOT NULL DEFAULT true, CONSTRAINT "legacy_cutover_pkey" PRIMARY KEY (single), CONSTRAINT "legacy_cutover_single_check" CHECK (single));
ALTER TABLE "private"."legacy_cutover" ENABLE ROW LEVEL SECURITY;
COMMENT ON TABLE "private"."legacy_cutover" IS 'When this database stopped taking data from the legacy one. migrate-infra writes nothing once it has its row.';
COMMIT;
