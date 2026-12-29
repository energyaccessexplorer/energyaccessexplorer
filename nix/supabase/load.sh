# supabase-load — incrementally synchronize the legacy database into a
# Supabase project; the db step of migrate-data.
#
# Reads one consistent legacy snapshot (through an ssh tunnel to SOURCE_SSH or
# SOURCE_DB_URL), stages it in legacy_sync on TARGET_DB_URL, consolidates
# case-duplicate users there, and applies only changed rows in one transaction.
# Primary and unique keys identify rows. snapshots and events_queue have no
# usable key: their row multisets are compared and either left alone or fully
# replaced. The apply keeps session_replication_role = replica because the
# staged snapshot is already complete and self-references and legacy audit
# values must load without trigger side effects.
#
# Active URL mappings in MIGRATE_DIR/repoints.jsonl are replayed onto staged
# datasets before comparison, so repave/originals changes survive a sync and a
# changed legacy description can update without restoring old endpoints.
# A new legacy URL has no mapping and is written as-is until the next repave.
#
# datasets.paver_params is merged, not synced: legacy records an admin's
# parameters when it paves, and the target adds inferred ones and its own
# checks. A legacy admin record replaces the target's when they differ in more
# than the check; otherwise the target keeps its own, except that inferred ones
# are cleared when legacy replaces the files they were inferred from.
#
# private.legacy_sync_rows records the raw legacy hash of every synced row.
# Target edit detection reverses active dataset repoints on a scratch target
# copy, so repave between runs neither looks like an edit nor hides a real one.
# A rerun stops before changing synced data when it finds target edits,
# deletions, or unexplained target-only rows. LOAD_OVERWRITE_TARGET_EDITS=1
# makes the source win. With no previous hashes, identical rows are adopted;
# conflicting rows still require the override. public.users backed by Auth
# accounts created on the project are preserved and never treated as legacy
# rows. Scratch schemas and hashes make a merged user stable on the next run.
#
# After the transaction, only new users and users whose role changed go through
# the Auth admin API; missing accounts and wrong roles are repaired too.
# LOAD_AUTH_FULL=1 checks every user through the API. Existing Auth accounts
# keep their password; new accounts get no password unless LOAD_PASSWORD is
# set. Auth-only users are then copied into public.users, and the usual user
# invariants run.
#
# Checksums tie the target to the source. The staged copy must equal the
# snapshot as the source server renders it, before anything transforms it. A
# source table with rows that is neither synced nor in NOT_MIGRATED stops the
# run before it writes. After the apply, every synced target row must equal the
# staged rows after duplicate consolidation and repoint replay, excluding only
# preserved Auth-only users; any difference rolls the whole apply back.
#
# LOAD_CHECK_ONLY=1 writes nothing: it stages and compares the same way, rolls
# back, and fails unless the target already holds the source exactly -- no
# pending insert, update or delete, no target edit, no Auth account to create
# or repair, and checksums equal to the staged rows'.
#
# Refuses to start unless the target has every migration committed here.
#
# Run through migrate-data, which sets these from the flake's migrate-targets:
#
#   TARGET_DB_URL       postgresql://postgres.<ref>@<pooler>:<port>/postgres
#   TARGET_DB_PASSWORD  its password, if it takes one (kept out of the URL: it needs no encoding)
#   TARGET_URL          https://<ref>.supabase.co
#   TARGET_SECRET_KEY   a secret API key (sb_secret_…)
#   SOURCE_DB_URL       the legacy database; production's, through SOURCE_SSH, when empty
#   SOURCE_NAME         what to call it in the output
#   SOURCE_SSH          ssh host whose /etc/postgrest/ea.conf names production
#   SOURCE_TUNNEL_PORT  local port of the tunnel to production
#   MIGRATE_DIR         repoints.jsonl written by repave/originals, when present
#   LOAD_OVERWRITE_TARGET_EDITS  let legacy replace conflicting target rows
#   LOAD_CHECK_ONLY     compare without writing; fail on any difference
#   LOAD_AUTH_FULL      refresh every Auth account, not only new or changed roles
#   LOAD_PASSWORD       optional password for every account it creates
#   LOAD_TEST_USERS     optional comma-separated emails that get LOAD_TEST_PASSWORD

set -euo pipefail

: "${TARGET_DB_URL:?}" "${TARGET_URL:?}" "${TARGET_SECRET_KEY:?}"
TARGET_DB_PASSWORD=${TARGET_DB_PASSWORD:-}
: "${SOURCE_NAME:?}"
SOURCE_DB_URL=${SOURCE_DB_URL:-}
[ -n "$SOURCE_DB_URL" ] || : "${SOURCE_SSH:?}" "${SOURCE_TUNNEL_PORT:?}"
LOAD_OVERWRITE_TARGET_EDITS=${LOAD_OVERWRITE_TARGET_EDITS:-}
LOAD_CHECK_ONLY=${LOAD_CHECK_ONLY:-}
LOAD_AUTH_FULL=${LOAD_AUTH_FULL:-}
LOAD_PASSWORD=${LOAD_PASSWORD:-}
LOAD_TEST_USERS=${LOAD_TEST_USERS:-}
TABLES=(categories geographies users datasets access datasets_permissions follows snapshots events_queue)
# Source tables left behind on purpose: the before-images of one-off data fixes.
NOT_MIGRATED=(backfill_literal_newline_backup_20260731 fix_truncated_backup_20260731)
# Production keeps every table in public; the Supabase schema moved these.
declare -A MOVED=([events_queue]=private)
declare -A KEYS=(
	[categories]=id
	[geographies]=id
	[users]=id
	[datasets]=id
	[access]="user_id, circle, deployment"
	[datasets_permissions]="user_id, dataset_id"
	[follows]="user_id, dataset_id"
	[snapshots]=""
	[events_queue]=""
)
target_table() {
	echo "${MOVED[$1]:-public}.$1"
}
REPO=${REPO:-$PWD}

WORK=$(mktemp -d)
close_tunnel() {
	[ ! -S "$WORK/ssh.sock" ] || ssh -S "$WORK/ssh.sock" -O exit "$SOURCE_SSH" 2>/dev/null || true
}
cleanup() {
	close_tunnel
	rm -rf "$WORK"
}
trap cleanup EXIT

step() {
	printf '[%4ss] %s\n' "$SECONDS" "$*"
}

target() {
	PGPASSWORD=$TARGET_DB_PASSWORD psql "$TARGET_DB_URL" -X -q -v ON_ERROR_STOP=1 "$@"
}

step "Checking that $TARGET_URL has every committed migration..."
PGPASSWORD=$TARGET_DB_PASSWORD supabase-schema-guard "$TARGET_DB_URL"

if [ -n "$SOURCE_DB_URL" ]; then
	source_uri=$SOURCE_DB_URL
else
	step "Reading production's connection from $SOURCE_SSH..."
	prod_uri=$(ssh "$SOURCE_SSH" "awk -F'\"' '/^db-uri/{print \$2}' /etc/postgrest/ea.conf")
	prod_addr=$(sed -E 's|^[^@]*@([^/?]*).*|\1|' <<<"$prod_uri")
	prod_host=${prod_addr%:*}
	prod_port=5432
	[ "$prod_addr" = "$prod_host" ] || prod_port=${prod_addr##*:}
	ssh -f -N -M -S "$WORK/ssh.sock" -o ExitOnForwardFailure=yes \
		-L "$SOURCE_TUNNEL_PORT:$prod_host:$prod_port" "$SOURCE_SSH"
	source_uri=$(sed -E "s|@[^/?]*|@localhost:$SOURCE_TUNNEL_PORT|" <<<"$prod_uri")
fi

# Legacy RLS reads the role from this GUC; root sees every row. Not pg_dump:
# its empty search_path breaks policies whose functions name tables unqualified.
prod() {
	PGOPTIONS="-c user.role=root" psql "$source_uri" -X -q -v ON_ERROR_STOP=1 "$@"
}

# Same text output on both servers, so the dump keeps every digit and the
# checksums compare values. Set per session: the pooler drops startup options,
# and Supabase defaults extra_float_digits to 0, which rounds doubles.
OUTPUT_FORMAT="set timezone = 'UTC'; set datestyle = 'ISO, MDY'; set extra_float_digits = 3;"

declare -A COLS
for t in "${TABLES[@]}"; do
	COLS[$t]=$(prod -At -c "select string_agg(quote_ident(column_name), ', ' order by ordinal_position)
		from information_schema.columns where table_schema = 'public' and table_name = '$t'")
done

declare -A SYNCED
for t in "${TABLES[@]}"; do
	SYNCED[$t]=$(sed -E 's/(^|, )paver_params(, |$)/\1/; s/, $//' <<<"${COLS[$t]}")
done
LEGACY_PARAMS=
[ "${SYNCED[datasets]}" = "${COLS[datasets]}" ] || LEGACY_PARAMS=1

# Rows, and an md5 over every row's text in a collation-independent order: of
# every copied column with "copied", else of the synced ones. On the target,
# keyed tables include only rows owned by the sync.
summary() {
	local side=$1 table join cols
	for t in "${TABLES[@]}"; do
		join=
		case $side in
			source) table=public.$t ;;
			scratch) table=legacy_sync.$t ;;
			target)
				table=$(target_table "$t")
				if [ -n "${KEYS[$t]}" ]; then
					join="join private.legacy_sync_rows h on h.table_name = '$t'
						and h.row_key = row(${KEYS[$t]})::text"
				fi
				;;
		esac
		cols=${SYNCED[$t]}
		[ "${2:-}" != copied ] || cols=${COLS[$t]}
		printf '%s\n' "select '$t', count(*), md5(coalesce(string_agg(r, E'\\n' order by r collate \"C\"), ''))
			from (select row($cols)::text r from $table $join) x union all"
	done
	echo "select null, null, null where false order by 1;"
}

step "Dumping ${#TABLES[@]} tables from $SOURCE_NAME..."
{
	echo "begin isolation level repeatable read read only;"
	echo "$OUTPUT_FORMAT"
	for t in "${TABLES[@]}"; do
		printf '%s\n' "\\echo '         $t'" "\\copy (select ${COLS[$t]} from public.$t) to '$WORK/$t.copy'"
	done
	printf '%s\n' "\\echo '         checksums'" "\\o $WORK/source-summary"
	summary source copied
	printf '%s\n' "\\o $WORK/source-skipped"
	echo "select table_name, (xpath('/row/c/text()', query_to_xml(format('select count(*) as c from public.%I', table_name), false, true, '')))[1]
		from information_schema.tables where table_schema = 'public' and table_type = 'BASE TABLE'
		and table_name <> all ('{$(IFS=,; echo "${TABLES[*]}")}') order by 1;"
	printf '%s\n' "\\o $WORK/source-emails"
	echo "select distinct lower(email) from public.users order by 1;"
	printf '%s\n' "\\o"
	echo "commit;"
} | prod -At -F ' '
close_tunnel
if [ -s "$WORK/source-skipped" ]; then
	step "Not copied, not in the Supabase schema: $(awk '{printf "%s%s (%s rows)", sep, $1, $2; sep=", "}' "$WORK/source-skipped")."
fi
unaccounted=$(awk -v known=" ${NOT_MIGRATED[*]} " '$2 > 0 && !index(known, " " $1 " ") {print "         " $1 " (" $2 " rows)"}' "$WORK/source-skipped")
if [ -n "$unaccounted" ]; then
	printf '%s tables hold rows with no place on the target:\n%s\n' "$SOURCE_NAME" "$unaccounted" >&2
	echo "Sync each through TABLES, or list it in NOT_MIGRATED if it stays behind; nothing was changed." >&2
	exit 1
fi

# The scratch merge uses the same routine as the target, against a scratch
# copy of Auth accounts, and records the Auth losers for the apply.
sed -e 's/public\./legacy_sync./g' -e 's/auth\./legacy_sync_auth./g' \
	"$REPO/database/scripts/dedupe-users.sql" >"$WORK/dedupe-users.sql"

: >"$WORK/repoints"
if [ -n "${MIGRATE_DIR:-}" ] && [ -s "$MIGRATE_DIR/repoints.jsonl" ]; then
	# A reference moved twice maps straight to where it ended.
	jq -sr 'group_by([.dataset, (.column // "processed_files"), .from]) | map(last | select(.status == "applied"))
		| group_by([.dataset, (.column // "processed_files")]) | .[]
		| (map({key: .from, value: .to}) | from_entries) as $to
		| (map({key: .to, value: true}) | from_entries) as $moved
		| .[] | [.dataset, (.column // "processed_files"), .from,
			last(limit(8; .to | recurse($to[.] // empty))), .at, ($moved[.from] // false)] | @tsv' \
		"$MIGRATE_DIR/repoints.jsonl" >"$WORK/repoints"
fi
# Without the log every repaved dataset reads as a target edit.
in_storage=$(target -At -v public="$TARGET_URL/storage/v1/object/public/" <<'SQL'
select count(*) from public.datasets d
cross join lateral (values (d.processed_files), (d.source_files)) c(files)
cross join lateral jsonb_array_elements(coalesce(c.files, '[]')) f
where starts_with(f->>'endpoint', :'public');
SQL
)
if [ "$in_storage" != 0 ] && [ ! -s "$WORK/repoints" ]; then
	echo "$in_storage dataset file references point into $TARGET_URL's Storage, but there is no repoint log at ${MIGRATE_DIR:-<MIGRATE_DIR unset>}/repoints.jsonl." >&2
	echo "Set MIGRATE_DIR to the directory repave and originals wrote; nothing was changed." >&2
	exit 1
fi

# The datasets whose legacy admin paver_params the target lacks: absent there,
# or different in more than the check.
params_sql() {
	cat <<'SQL'
create temp table sync_params as
select s.id, s.paver_params from legacy_sync.datasets s join public.datasets t using (id)
where jsonb_typeof(s.paver_params) = 'object'
	and (case when jsonb_typeof(t.paver_params) = 'object' then t.paver_params - 'check' end)
		is distinct from s.paver_params - 'check';
SQL
}

# The sync's writes, inside its transaction. Children first on delete, parents
# first on insert/update; replica also keeps self-references and cross-table
# merge moves inside one transaction.
apply_sql() {
	local i t table target_cols source_cols target_keys source_keys
	cat <<'SQL'
-- Auth accounts conflicting with a legacy address are not target-only users.
delete from auth.users where id in (select id from sync_discarded_auth);
SQL
	for ((i=${#TABLES[@]}-1; i>=0; i--)); do
		t=${TABLES[$i]}
		[ -n "${KEYS[$t]}" ] || continue
		table=$(target_table "$t")
		echo "delete from $table t where row(${KEYS[$t]})::text in (
			select tr.row_key from sync_target_rows tr
			left join sync_source_rows sr using (table_name, row_key)
			left join sync_preserved_users p on p.row_key = tr.row_key and tr.table_name = 'users'
			where tr.table_name = '$t' and sr.row_key is null and p.row_key is null);"
	done

	# Compared after repoint replay: files moved into Storage are not replaced ones.
	cat <<'SQL'
update public.datasets t set paver_params = null from legacy_sync.datasets s
where s.id = t.id and t.paver_params->>'origin' = 'inferred'
	and (t.source_files, t.processed_files) is distinct from (s.source_files, s.processed_files);
SQL

	for t in "${TABLES[@]}"; do
		table=$(target_table "$t")
		if [ -n "${KEYS[$t]}" ]; then
			cat <<SQL
insert into $table (${SYNCED[$t]})
select ${SYNCED[$t]} from legacy_sync.$t s
where row(${KEYS[$t]})::text in (
	select s.row_key from sync_source_rows s
	left join sync_target_rows t using (table_name, row_key)
	where s.table_name = '$t' and t.row_key is null);

SQL
			target_cols=t.${SYNCED[$t]//, /, t.}
			source_cols=s.${SYNCED[$t]//, /, s.}
			target_keys=t.${KEYS[$t]//, /, t.}
			source_keys=s.${KEYS[$t]//, /, s.}
			echo "update $table as t set (${SYNCED[$t]}) = ($source_cols) from legacy_sync.$t as s
				where row($target_keys)::text = row($source_keys)::text
				and md5(row($target_cols)::text) <> md5(row($source_cols)::text);"
		else
			cat <<SQL
delete from $table t where exists (
	select from sync_target_rows tr
	left join sync_source_rows sr using (table_name, row_key)
	where tr.table_name = '$t' and sr.row_key is null)
	or exists (
	select from sync_source_rows sr
	left join sync_target_rows tr using (table_name, row_key)
	where sr.table_name = '$t' and tr.row_key is null);
insert into $table (${SYNCED[$t]})
select ${SYNCED[$t]} from legacy_sync.$t s
where exists (
	select from sync_target_rows tr
	left join sync_source_rows sr using (table_name, row_key)
	where tr.table_name = '$t' and sr.row_key is null)
	or exists (
	select from sync_source_rows sr
	left join sync_target_rows tr using (table_name, row_key)
	where sr.table_name = '$t' and tr.row_key is null);
SQL
		fi
	done

	if [ -n "$LEGACY_PARAMS" ]; then
		params_sql
		echo "update public.datasets t set paver_params = p.paver_params from sync_params p where p.id = t.id;"
	fi

	cat <<'SQL'
delete from private.legacy_sync_rows h
where not exists (
	select from sync_source_rows s
	where s.table_name = h.table_name and s.row_key = h.row_key);
insert into private.legacy_sync_rows
select s.table_name, s.row_key,
	case when s.table_name = 'datasets' then r.row_hash else s.row_hash end
from sync_source_rows s
left join sync_legacy_dataset_rows r on s.table_name = 'datasets' and r.row_key = s.row_key
on conflict (table_name, row_key) do update set row_hash = excluded.row_hash;
SQL

	# The real merge should be a no-op: staging applied the same decisions.
	printf '%s\n' "\\i $REPO/database/scripts/dedupe-users.sql"
}

step "Synchronizing with $TARGET_URL..."
{
	echo "begin;"
	echo "set local statement_timeout = 0;"
	echo "set local session_replication_role = replica;"
	echo "$OUTPUT_FORMAT"
	echo "drop schema if exists legacy_sync cascade;"
	echo "drop schema if exists legacy_sync_auth cascade;"
	echo "create schema legacy_sync; create schema legacy_sync_auth;"
	for t in "${TABLES[@]}"; do
		echo "create table legacy_sync.$t (like $(target_table "$t") including defaults including constraints including indexes);"
		printf '%s\n' "\\echo '         staged $t ($(wc -l <"$WORK/$t.copy" | tr -d ' ') rows)'"
		echo "copy legacy_sync.$t (${COLS[$t]}) from stdin;"
		cat "$WORK/$t.copy"
		echo '\.'
	done

	# Before anything transforms them, the staged rows must be the snapshot's.
	printf '%s\n' "\\o $WORK/staged-summary"
	summary scratch copied
	printf '%s\n' "\\o"
	cat <<'SQL'
create temp table sync_snapshot_check (table_name text, row_count bigint, checksum text);
create temp table sync_staged_check (like sync_snapshot_check);
SQL
	printf '%s\n' "\\copy sync_snapshot_check from '$WORK/source-summary' with (delimiter ' ')"
	printf '%s\n' "\\copy sync_staged_check from '$WORK/staged-summary' with (delimiter ' ')"
	cat <<'SQL'
select count(*) <> 0 as unfaithful
from sync_snapshot_check s
full join sync_staged_check t using (table_name)
where s.row_count is distinct from t.row_count or s.checksum is distinct from t.checksum \gset
\if :unfaithful
\echo 'The staged copy differs from the source snapshot; nothing was changed.'
rollback;
\quit
\endif
SQL

	cat <<'SQL'
create table legacy_sync_auth.users as select id, email from auth.users;
alter table legacy_sync_auth.users add primary key (id);
create temp table sync_source_rows (
	table_name text not null,
	row_key text not null,
	row_hash text not null,
	primary key (table_name, row_key)
);
create temp table sync_target_rows (like sync_source_rows);
create temp table sync_protection_rows (like sync_source_rows);
create temp table sync_legacy_dataset_rows (
	row_key text primary key,
	row_hash text not null
);
create temp table sync_conflicts (
	table_name text not null,
	row_key text not null,
	kind text not null
);
create temp table sync_preserved_users (row_key text primary key);
create temp table sync_stats (
	table_name text primary key,
	inserted integer not null,
	updated integer not null,
	deleted integer not null,
	unchanged integer not null
);
SQL
	printf '%s\n' "\\i $WORK/dedupe-users.sql"
	echo "create temp table sync_legacy_datasets as select * from legacy_sync.datasets;"
	echo "insert into sync_legacy_dataset_rows select row(id)::text, md5(row(${SYNCED[datasets]})::text) from legacy_sync.datasets;"
	cat <<'SQL'
create temp table sync_repoints (dataset uuid, col text, old text, new text, at text, midway boolean);
SQL
	printf '%s\n' "\\copy sync_repoints from '$WORK/repoints'"
	echo "create index on sync_repoints (dataset, col, new);"
	cat <<'SQL'
create function pg_temp.url_pattern(u text) returns text language sql immutable as
	$f$ select regexp_replace(u, '([.^$*+?()\[\]{}|\\])', '\\\1', 'g') || '(?![[:alnum:]/_%~-]|\.[[:alnum:]])' $f$;
update legacy_sync.datasets d set processed_files = (
	select jsonb_agg(case when r.new is null then x.f else jsonb_set(x.f, '{endpoint}', to_jsonb(r.new)) end order by x.i)
	from jsonb_array_elements(d.processed_files) with ordinality x(f, i)
	left join sync_repoints r on r.dataset = d.id and r.col = 'processed_files' and r.old = x.f->>'endpoint')
where d.id in (select dataset from sync_repoints where col = 'processed_files') and d.processed_files <> '[]';
update legacy_sync.datasets d set source_files = (
	select jsonb_agg(case when r.new is null then x.f else jsonb_set(x.f, '{endpoint}', to_jsonb(r.new)) end order by x.i)
	from jsonb_array_elements(d.source_files) with ordinality x(f, i)
	left join sync_repoints r on r.dataset = d.id and r.col = 'source_files' and r.old = x.f->>'endpoint')
where d.id in (select dataset from sync_repoints where col = 'source_files') and d.source_files <> '[]';
do $do$
declare r record;
begin
	for r in select * from sync_repoints where col not in ('processed_files', 'source_files') loop
		execute format('update legacy_sync.datasets set %I = regexp_replace(%I::text, %L, %L, ''g'')::jsonb where id = %L',
			r.col, r.col, pg_temp.url_pattern(r.old), r.new, r.dataset);
	end loop;
end $do$;

-- Files with the same content share one Storage copy, so a copy can stand for
-- several legacy files: the one legacy names in that place, else one legacy
-- replaced, the last moved first. A midway endpoint was never legacy's own.
create function pg_temp.before_move(dataset_id uuid, column_name text, endpoint text, files jsonb, i bigint)
returns text language sql stable as $f$
	select r.old from sync_repoints r
	where r.dataset = dataset_id and r.col = column_name and r.new = endpoint
	order by coalesce(r.old = files->(i::int - 1)->>'endpoint', false) desc,
		r.midway,
		coalesce(files @> jsonb_build_array(jsonb_build_object('endpoint', r.old)), false),
		r.at desc, r.old
	limit 1
$f$;
create table legacy_sync.target_datasets as select * from public.datasets;
update legacy_sync.target_datasets d set processed_files = (
	select jsonb_agg(case when b.old is null then x.f else jsonb_set(x.f, '{endpoint}', to_jsonb(b.old)) end order by x.i)
	from jsonb_array_elements(d.processed_files) with ordinality x(f, i)
	left join sync_legacy_datasets l on l.id = d.id
	cross join lateral (select pg_temp.before_move(d.id, 'processed_files', x.f->>'endpoint', l.processed_files, x.i) as old) b)
where d.id in (select dataset from sync_repoints where col = 'processed_files') and d.processed_files <> '[]';
update legacy_sync.target_datasets d set source_files = (
	select jsonb_agg(case when b.old is null then x.f else jsonb_set(x.f, '{endpoint}', to_jsonb(b.old)) end order by x.i)
	from jsonb_array_elements(d.source_files) with ordinality x(f, i)
	left join sync_legacy_datasets l on l.id = d.id
	cross join lateral (select pg_temp.before_move(d.id, 'source_files', x.f->>'endpoint', l.source_files, x.i) as old) b)
where d.id in (select dataset from sync_repoints where col = 'source_files') and d.source_files <> '[]';
do $do$
declare r record;
begin
	for r in select p.* from sync_repoints p left join sync_legacy_datasets l on l.id = p.dataset
		where p.col not in ('processed_files', 'source_files')
		order by coalesce(strpos(to_jsonb(l)->>p.col, p.old) > 0, false) desc, p.midway, p.at desc, p.old
	loop
		execute format('update legacy_sync.target_datasets set %I = regexp_replace(%I::text, %L, %L, ''g'')::jsonb where id = %L',
			r.col, r.col, pg_temp.url_pattern(r.new), r.old, r.dataset);
	end loop;
end $do$;
SQL
	printf '%s\n' "\\o $WORK/expected-rows-summary"
	summary scratch
	printf '%s\n' "\\o"

	# A stable fingerprint plus duplicate ordinal gives unkeyed rows set-like
	# identities without inventing a key in the application schema.
	for t in "${TABLES[@]}"; do
		if [ -n "${KEYS[$t]}" ]; then
			echo "insert into sync_source_rows select '$t', row(${KEYS[$t]})::text,
				md5(row(${SYNCED[$t]})::text) from legacy_sync.$t;"
			echo "insert into sync_target_rows select '$t', row(${KEYS[$t]})::text,
				md5(row(${SYNCED[$t]})::text) from $(target_table "$t");"
			if [ "$t" = datasets ]; then
				echo "insert into sync_protection_rows select 'datasets', row(id)::text,
					md5(row(${SYNCED[datasets]})::text) from legacy_sync.target_datasets;"
			else
				echo "insert into sync_protection_rows select '$t', row(${KEYS[$t]})::text,
					md5(row(${SYNCED[$t]})::text) from $(target_table "$t");"
			fi
		else
			for side in source target; do
				table=legacy_sync.$t
				[ "$side" = source ] || table=$(target_table "$t")
				echo "with rows as (select md5(row(${SYNCED[$t]})::text) as row_hash from $table),
					keyed as (select row_hash, row_number() over (partition by row_hash order by row_hash) as n from rows)
					insert into sync_${side}_rows select '$t', row_hash || '#' || n, row_hash from keyed;"
				if [ "$side" = target ]; then
					echo "insert into sync_protection_rows select * from sync_target_rows where table_name = '$t';"
				fi
			done
		fi
	done

	cat <<'SQL'
insert into sync_preserved_users
select tr.row_key
from sync_target_rows tr
join public.users u on row(u.id)::text = tr.row_key
join auth.users a on a.id = u.id
left join private.legacy_sync_rows h
	on h.table_name = 'users' and h.row_key = tr.row_key
left join sync_source_rows sr
	on sr.table_name = 'users' and sr.row_key = tr.row_key
where tr.table_name = 'users' and h.row_key is null and sr.row_key is null
	and not exists (select from legacy_sync.users s where lower(s.email) = lower(u.email));

insert into sync_conflicts
select pr.table_name, pr.row_key, 'edited'
from sync_protection_rows pr
join private.legacy_sync_rows h using (table_name, row_key)
where pr.row_hash <> h.row_hash
	-- Already what legacy holds now: there is no edit to lose.
	and not exists (
		select from sync_source_rows sr join sync_target_rows tr using (table_name, row_key, row_hash)
		where sr.table_name = pr.table_name and sr.row_key = pr.row_key);

insert into sync_conflicts
select h.table_name, h.row_key, 'deleted'
from private.legacy_sync_rows h
left join sync_target_rows tr using (table_name, row_key)
where tr.row_key is null;

insert into sync_conflicts
select tr.table_name, tr.row_key,
	case when sr.row_key is null then 'target-only' else 'untracked' end
from sync_target_rows tr
left join private.legacy_sync_rows h using (table_name, row_key)
left join sync_source_rows sr using (table_name, row_key)
left join sync_preserved_users p on p.row_key = tr.row_key and tr.table_name = 'users'
where h.row_key is null and p.row_key is null
	and (sr.row_key is null or sr.row_hash <> tr.row_hash);

create temp table sync_discarded_auth as
select u.id
from sync_target_rows tr
join public.users u on row(u.id)::text = tr.row_key
join auth.users a on a.id = u.id
left join private.legacy_sync_rows h
	on h.table_name = 'users' and h.row_key = tr.row_key
left join sync_source_rows sr
	on sr.table_name = 'users' and sr.row_key = tr.row_key
where tr.table_name = 'users' and h.row_key is null and sr.row_key is null
	and not exists (select from sync_preserved_users p where p.row_key = tr.row_key);

select count(*) <> 0 as found from sync_conflicts \gset
create temp table sync_conflict_columns (table_name text, row_key text, columns text);
SQL
	# For a row both sides hold, the columns where the target differs from the
	# source: what LOAD_OVERWRITE_TARGET_EDITS=1 would overwrite.
	for t in "${TABLES[@]}"; do
		[ -n "${KEYS[$t]}" ] || continue
		cols=${SYNCED[$t]//\"/}
		echo "insert into sync_conflict_columns
			select '$t', c.row_key, (select string_agg(k, ',' order by k) from jsonb_each(to_jsonb(s)) e(k, v)
				where k = any('{${cols//, /,}}'::text[]) and v is distinct from to_jsonb(t)->k)
			from sync_conflicts c
			join legacy_sync.$t s on row(s.${KEYS[$t]//, /, s.})::text = c.row_key
			join $(target_table "$t") t on row(t.${KEYS[$t]//, /, t.})::text = c.row_key
			where c.table_name = '$t';"
	done
	cat <<SQL
\if :found
\copy (select c.table_name, c.row_key, c.kind, coalesce(cc.columns, '') from sync_conflicts c left join sync_conflict_columns cc using (table_name, row_key) order by 1, 3, 2) to '$WORK/conflicts'
\endif
SQL
	if [ -n "$LOAD_CHECK_ONLY" ]; then
		cat <<'SQL'
\if :found
rollback;
\quit
\endif
SQL
	elif [ -z "$LOAD_OVERWRITE_TARGET_EDITS" ]; then
		cat <<'SQL'
\if :found
\quit
\endif
SQL
	fi

	auth_condition="old.id is null or old.role is distinct from s.role
		or a.id is null or a.raw_app_meta_data->>'role' is distinct from coalesce(s.role::text, 'guest')"
	[ -z "$LOAD_AUTH_FULL" ] || auth_condition=true
	cat <<SQL
create temp table sync_auth_users as
select s.id, s.email, coalesce(s.role::text, 'guest') as role
from legacy_sync.users s
left join public.users old on old.id = s.id
left join auth.users a on a.id = s.id
where $auth_condition;
SQL

	for t in "${TABLES[@]}"; do
		if [ -n "${KEYS[$t]}" ]; then
			cat <<SQL
insert into sync_stats
select '$t',
	(select count(*) from sync_source_rows s
		left join sync_target_rows t using (table_name, row_key)
		where s.table_name = '$t' and t.row_key is null),
	(select count(*) from sync_source_rows s
		join sync_target_rows t using (table_name, row_key)
		where s.table_name = '$t' and s.row_hash <> t.row_hash),
	(select count(*) from sync_target_rows t
		left join sync_source_rows s using (table_name, row_key)
		left join sync_preserved_users p on p.row_key = t.row_key and t.table_name = 'users'
		where t.table_name = '$t' and s.row_key is null and p.row_key is null),
	(select count(*) from sync_source_rows s
		join sync_target_rows t using (table_name, row_key)
		where s.table_name = '$t' and s.row_hash = t.row_hash);
SQL
		else
			cat <<SQL
insert into sync_stats
select '$t',
	(select count(*) from sync_source_rows s
		left join sync_target_rows t using (table_name, row_key)
		where s.table_name = '$t' and t.row_key is null),
	0,
	(select count(*) from sync_target_rows t
		left join sync_source_rows s using (table_name, row_key)
		where t.table_name = '$t' and s.row_key is null),
	(select count(*) from sync_source_rows s
		join sync_target_rows t using (table_name, row_key)
		where s.table_name = '$t');
SQL
		fi
	done
	if [ -z "$LOAD_CHECK_ONLY" ]; then
		apply_sql
	elif [ -n "$LEGACY_PARAMS" ]; then
		params_sql
	fi
	[ -z "$LEGACY_PARAMS" ] || printf '%s\n' "\\o $WORK/params" "select count(*) from sync_params;" "\\o"
	printf '%s\n' "\\o $WORK/target-summary"
	summary target
	printf '%s\n' "\\o"
	if [ -z "$LOAD_CHECK_ONLY" ]; then
		cat <<'SQL'
create temp table sync_expected_check (table_name text, row_count bigint, checksum text);
create temp table sync_target_check (table_name text, row_count bigint, checksum text);
SQL
		printf '%s\n' "\\copy sync_expected_check from '$WORK/expected-rows-summary' with (delimiter ' ')"
		printf '%s\n' "\\copy sync_target_check from '$WORK/target-summary' with (delimiter ' ')"
		cat <<'SQL'
select count(*) <> 0 as mismatched
from sync_expected_check e
full join sync_target_check t using (table_name)
where e.row_count is distinct from t.row_count or e.checksum is distinct from t.checksum \gset
\if :mismatched
\echo 'Synced table checksums differ; rolling back the whole apply.'
select * from sync_expected_check e full join sync_target_check t using (table_name)
where e.row_count is distinct from t.row_count or e.checksum is distinct from t.checksum;
rollback;
\quit
\endif
SQL
		[ -z "$LEGACY_PARAMS" ] || cat <<'SQL'
select count(*) <> 0 as params_missing from legacy_sync.datasets s join public.datasets t using (id)
where jsonb_typeof(s.paver_params) = 'object'
	and (case when jsonb_typeof(t.paver_params) = 'object' then t.paver_params - 'check' end)
		is distinct from s.paver_params - 'check' \gset
\if :params_missing
\echo 'Admin paver_params from the source did not reach the target; rolling back the whole apply.'
rollback;
\quit
\endif
SQL
	fi
	printf '%s\n' "\\o $WORK/stats"
	echo "select table_name, inserted, updated, deleted, unchanged from sync_stats order by table_name;"
	printf '%s\n' "\\o"
	printf '%s\n' "\\copy (select id, email, role from sync_auth_users order by email) to '$WORK/users'"
	if [ -n "$LOAD_CHECK_ONLY" ]; then
		echo "rollback;"
	else
		echo "drop schema legacy_sync cascade; drop schema legacy_sync_auth cascade;"
		echo "commit;"
	fi
} >"$WORK/sync.sql"
# From a file: psql stops reading at \quit, which would end a writer with SIGPIPE.
target -At -F ' ' <"$WORK/sync.sql" 2>&1 | { grep -v 'no Auth account' || true; }
if [ -f "$WORK/staged-summary" ] &&
	! diff <(sort "$WORK/source-summary") <(sort "$WORK/staged-summary") >"$WORK/staged-diff"; then
	cat "$WORK/staged-diff" >&2
	echo "the staged copy differs from $SOURCE_NAME's own checksums (< $SOURCE_NAME, > staged); nothing was changed" >&2
	exit 1
fi

# Per table and kind, how many rows and which columns differ from the source;
# then the rows, all of them in MIGRATE_DIR when there is one.
report_conflicts() {
	local n list="" shown=20
	n=$(wc -l <"$WORK/conflicts" | tr -d ' ')
	if [ -n "$LOAD_CHECK_ONLY" ]; then
		echo "Target rows changed outside the legacy sync: $n."
	elif [ -n "$LOAD_OVERWRITE_TARGET_EDITS" ]; then
		echo "LOAD_OVERWRITE_TARGET_EDITS: $SOURCE_NAME wins over $n target rows changed outside the legacy sync."
	else
		echo "Refusing to sync: $n target rows changed outside the legacy sync; nothing was changed."
	fi
	awk -F'\t' '{ n[$1 "\t" $3]++; m = split($4, cs, ","); for (i = 1; i <= m; i++) c[$1 "\t" $3 "\t" cs[i]]++ }
		END { for (k in n) print k "\t\t" n[k]; for (k in c) print k "\t" c[k] }' "$WORK/conflicts" |
		sort -t$'\t' -k1,1 -k2,2 -k3,3 |
		awk -F'\t' '$3 == "" { if (line) print line; line = sprintf("         %-22s %6d %s", $1, $4, $2); sep = ", differing in "; next }
			{ line = line sep $3 " " $4; sep = ", " } END { if (line) print line }'
	awk -F'\t' -v src="$SOURCE_NAME" '{ k[$3] = 1 } END {
		if (k["edited"]) print "         edited: changed on the target since the last sync"
		if (k["untracked"]) print "         untracked: differs from " src ", with no earlier sync to tell which side changed"
		if (k["deleted"]) print "         deleted: gone from the target since the last sync"
		if (k["target-only"]) print "         target-only: on the target alone" }' "$WORK/conflicts"
	[ -n "$LOAD_OVERWRITE_TARGET_EDITS" ] ||
		echo "         LOAD_OVERWRITE_TARGET_EDITS=1 writes the differing columns from $SOURCE_NAME, restores deleted rows and deletes target-only ones."
	if [ -n "${MIGRATE_DIR:-}" ] && [ -d "$MIGRATE_DIR" ]; then
		list=$MIGRATE_DIR/sync-conflicts-$(date -u +%Y%m%dT%H%M%SZ).tsv
		cp "$WORK/conflicts" "$list"
	else
		shown=$n
	fi
	awk -F'\t' -v shown="$shown" 'NR <= shown { print "         " $1 " " $2 " " $3 ($4 == "" ? "" : ": " $4) }' "$WORK/conflicts"
	[ "$n" -le "$shown" ] || echo "         ... all $n in $list"
}
[ ! -s "$WORK/conflicts" ] || report_conflicts
[ -f "$WORK/stats" ] || exit 3
step "The staged copy matches $SOURCE_NAME's own checksums."

if [ -n "$LOAD_CHECK_ONLY" ]; then
	step "Pending differences (inserted / updated / deleted / unchanged):"
else
	step "Sync differences (inserted / updated / deleted / unchanged):"
fi
for t in "${TABLES[@]}"; do
	awk -v table="$t" '$1 == table {printf "         %-22s %6d / %6d / %6d / %6d\n", $1, $2, $3, $4, $5}' "$WORK/stats"
done

step "Comparing every synced table with $SOURCE_NAME..."
if [ ! -s "$WORK/expected-rows-summary" ]; then
	echo "internal sync error: missing expected row summary" >&2
	exit 1
fi
users_count() { awk '$1 == "users" {print $2}' "$1"; }
merged=$(($(users_count "$WORK/source-summary") - $(users_count "$WORK/expected-rows-summary")))
[ "$merged" = 0 ] || step "$merged $SOURCE_NAME users merged into the account of the same address in another case."
params=$(cat "$WORK/params" 2>/dev/null || echo 0)
if [ "$params" != 0 ]; then
	if [ -n "$LOAD_CHECK_ONLY" ]; then
		echo "$params datasets lack the admin paver_params $SOURCE_NAME records" >&2
	else
		step "$params datasets took the admin paver_params $SOURCE_NAME records."
	fi
fi
[ ! -s "$WORK/repoints" ] || step "$(wc -l <"$WORK/repoints" | tr -d ' ') dataset file references compared as their Storage copies."
tables_match=1
if diff "$WORK/expected-rows-summary" "$WORK/target-summary" >&2; then
	step "Every synced table matches $SOURCE_NAME: $(awk '{printf "%s%s=%s", sep, $1, $2; sep=", "}' "$WORK/target-summary")."
else
	echo "table contents differ (< staged $SOURCE_NAME, > $TARGET_URL)" >&2
	[ -n "$LOAD_CHECK_ONLY" ] || exit 1
	tables_match=0
fi

# Each row names a broken user invariant and how many users break it.
broken_users() {
	step "Checking users against $SOURCE_NAME..."
	{
		echo "create temp table source_emails (email text);"
		printf '%s\n' "\\copy source_emails from '$WORK/source-emails'"
		cat <<'SQL'
select * from (
	select 'source emails missing', count(*) from source_emails s
		where not exists (select from public.users u where u.email = s.email)
	union all select 'emails differing only in case', count(*) from (
		select from public.users group by lower(email) having count(*) > 1) d
	union all select 'users without an Auth account', count(*) from public.users u
		where not exists (select from auth.users a where a.id = u.id and a.email = u.email)
	union all select 'Auth accounts without a user', count(*) from auth.users a
		where not exists (select from public.users u where u.id = a.id)
	union all select 'app_metadata.role differs from users.role', count(*) from public.users u
		join auth.users a using (id)
		where a.raw_app_meta_data->>'role' is distinct from coalesce(u.role::text, 'guest')
) checks where count > 0;
SQL
	} | target -At -F ': ' >"$WORK/broken" || exit 1
	[ -s "$WORK/broken" ] || return 1
	sed 's/^/broken: /' "$WORK/broken" >&2
}

if [ -n "$LOAD_CHECK_ONLY" ]; then
	pending=$(awk '{n += $2 + $3 + $4} END {print n + 0}' "$WORK/stats")
	accounts=$(wc -l <"$WORK/users" | tr -d ' ')
	[ "$accounts" = 0 ] || echo "$accounts Auth accounts to create or repair" >&2
	users_match=1
	! broken_users || users_match=0
	pending=$((pending + params))
	if [ "$pending" = 0 ] && [ "$accounts" = 0 ] && [ "$tables_match" = 1 ] && [ "$users_match" = 1 ]; then
		step "$TARGET_URL holds $SOURCE_NAME exactly; nothing was written."
		exit 0
	fi
	echo "$TARGET_URL does not hold $SOURCE_NAME exactly ($pending rows to change); nothing was written." >&2
	exit 1
fi

# The key and the body, which can hold a password, stay off the command line.
auth() {
	printf '%s' "$3" | curl -s -o "$WORK/auth.out" -w '%{http_code}' -X "$1" "$TARGET_URL/auth/v1/admin/users$2" \
		-H @<(printf 'apikey: %s\nAuthorization: Bearer %s\n' "$TARGET_SECRET_KEY" "$TARGET_SECRET_KEY") \
		-H "Content-Type: application/json" --data-binary @-
}

total=$(wc -l <"$WORK/users" | tr -d ' ')
step "Syncing Auth accounts for $total new or role-changed users..."
created=0 updated=0 failed=0 done_=0
progress() {
	if [ -t 1 ]; then
		printf '\r         %d/%d (%d created, %d updated, %d failed)' "$done_" "$total" "$created" "$updated" "$failed"
		[ "$done_" != "$total" ] || echo
	elif [ $((done_ % 100)) = 0 ] || [ "$done_" = "$total" ]; then
		printf '         %d/%d\n' "$done_" "$total"
	fi
}
while IFS=$'\t' read -r id email role; do
	done_=$((done_ + 1))
	meta=$(jq -nc --arg role "$role" '{role: $role, provider: "email", providers: ["email"]}')
	status=$(auth POST "" "$(LOAD_PASSWORD=$LOAD_PASSWORD jq -nc --arg id "$id" --arg email "$email" --argjson meta "$meta" \
		'{id: $id, email: $email, email_confirm: true, app_metadata: $meta} + if $ENV.LOAD_PASSWORD == "" then {} else {password: $ENV.LOAD_PASSWORD} end')")
	case $status in
		200 | 201) created=$((created + 1)); progress; continue ;;
		409 | 422) status=$(auth PUT "/$id" "$(jq -nc --argjson meta "$meta" '{app_metadata: $meta}')") ;;
	esac
	if [ "$status" = 200 ]; then
		updated=$((updated + 1))
	else
		[ ! -t 1 ] || echo
		echo "no Auth account for $email ($id): HTTP $status $(head -c 200 "$WORK/auth.out")" >&2
		failed=$((failed + 1))
	fi
	progress
done <"$WORK/users"

# Accounts created on the project itself have no row in the source's data.
target -c "insert into public.users (id, email)
	select id, email from auth.users where id not in (select id from public.users)
	on conflict do nothing"

if [ -n "$LOAD_TEST_USERS" ]; then
	: "${LOAD_TEST_PASSWORD:?LOAD_TEST_USERS needs LOAD_TEST_PASSWORD}"
	IFS=, read -ra test_users <<<"$LOAD_TEST_USERS"
	for email in "${test_users[@]}"; do
		id=$(echo "select id from auth.users where lower(email) = lower(:'email')" | target -At -v email="$email")
		[ -n "$id" ] || { echo "no Auth account for test user $email" >&2; failed=$((failed + 1)); continue; }
		status=$(auth PUT "/$id" "$(LOAD_TEST_PASSWORD=$LOAD_TEST_PASSWORD jq -nc '{password: $ENV.LOAD_TEST_PASSWORD}')")
		[ "$status" = 200 ] || { echo "password for $email: HTTP $status" >&2; failed=$((failed + 1)); }
	done
fi

step "Auth accounts: $created created, $updated updated, $failed failed."

! broken_users || exit 1
step "Every user of $SOURCE_NAME has a matching Auth account and role."
[ "$failed" = 0 ]
step "$TARGET_URL holds $SOURCE_NAME exactly."
