create table "private"."legacy_sync_rows" (
  "table_name" text not null,
  "row_key" text not null,
  "row_hash" text not null,
  constraint "legacy_sync_rows_pkey" primary key (table_name, row_key)
);

comment on table "private"."legacy_sync_rows" is 'md5 of each raw legacy row tracked by the sync, keyed by its primary or unique key; unkeyed tables use a row-hash fingerprint and duplicate ordinal.';

alter table "private"."legacy_sync_rows"
  enable row level security;
