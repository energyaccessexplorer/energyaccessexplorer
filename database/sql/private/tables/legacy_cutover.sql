create table "private"."legacy_cutover" (
  "at" timestamp with time zone not null default now(),
  "by" text not null default current_user,
  "single" boolean primary key default true,
  constraint "legacy_cutover_single_check" check (single)
);

comment on table "private"."legacy_cutover" is 'When this database stopped taking data from the legacy one. migrate-infra writes nothing once it has its row.';

alter table "private"."legacy_cutover"
  enable row level security;
