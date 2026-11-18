# supabase-repave — move the files a Supabase project's datasets name into
# its Storage; the repave and originals steps of migrate-infra.
#
#   supabase-repave repave     processed files: published rasters rebuilt or
#                              re-encoded (paver/repave.sql) under
#                              <country>/<geography>/<sha256>, every other
#                              processed file, and every raster that could not
#                              be moved, copied as it is (paver/files.sql)
#   supabase-repave originals  the unpaved originals: source files
#                              (paver/files.sql) and the file-store URLs in the
#                              datasets' text (links.sql), copied as they are;
#                              Outlook Safe Links are unwrapped first
#   supabase-repave rollback   point the datasets back at what they named
#
# A copy is made once per country, under the highest geography naming the file
# there, as <sha256>.<ext>; every dataset in the country then shares it. A
# country's files go to its bucket in REPAVE_COUNTRY_BUCKETS, the rest to
# REPAVE_BUCKET. Files already in their bucket are not listed again and the
# manifests resume, so a rerun picks up only what is left. Each step ends with
# one transaction that repoints the datasets, after checking every result
# against storage.objects; every change is appended to REPAVE_DIR/repoints.jsonl.
# Originals are never deleted.
#
#   TARGET_DB_URL, TARGET_DB_PASSWORD, TARGET_URL, TARGET_SECRET_KEY
#                          as for supabase-load
#   REPAVE_BUCKET          Storage bucket for files, created public (paver-outputs)
#   REPAVE_COUNTRY_BUCKETS <country id>=<bucket>,… for countries with their own
#   REPAVE_ONLY            a country (or geography) id: only its files
#   REPAVE_JOBS            rasters processed at once (4); copies run twice as many
#   REPAVE_LINK_HOSTS      regular expression for the hosts whose links in the
#                          text are files to copy (amazonaws\.com)
#   REPAVE_DIR             manifests, repoints and scratch space (data/repave/<project host>)
#   PAVER                  the paver binary (paver/paver)
#   MIGRATE_TARGET         the migrate-infra target, for the undo hint

set -euo pipefail

: "${TARGET_DB_URL:?}" "${TARGET_URL:?}" "${TARGET_SECRET_KEY:?}"
TARGET_DB_PASSWORD=${TARGET_DB_PASSWORD:-}
REPO=${REPO:-$PWD}
BUCKET=${REPAVE_BUCKET:-paver-outputs}
ONLY=${REPAVE_ONLY:-}
JOBS=${REPAVE_JOBS:-4}
LINK_HOSTS=${REPAVE_LINK_HOSTS:-amazonaws\.com}
host=${TARGET_URL#*://}
DIR=${REPAVE_DIR:-$REPO/data/repave/${host%%/*}}
PAVER=${PAVER:-$REPO/paver/paver}
PUBLIC="$TARGET_URL/storage/v1/object/public"
MODE=${1:-repave}
TEXT_COLUMNS="metadata name_long_translations description_translations cautions_translations sources_translations license_translations suggested_citation_translations"

case $MODE in repave | originals | rollback) ;; *) echo "usage: supabase-repave [repave|originals|rollback]" >&2; exit 2 ;; esac

COUNTRY_BUCKETS=$(jq -nc --arg s "${REPAVE_COUNTRY_BUCKETS:-}" \
	'$s | split(",") | map(select(. != "") | split("=") | {key: .[0], value: .[1]}) | from_entries')

mkdir -p "$DIR/tmp"
touch "$DIR/manifest.jsonl" "$DIR/copies.jsonl" "$DIR/repoints.jsonl"
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

step() {
	printf '[%4ss] %s\n' "$SECONDS" "$*"
}

target() {
	PGPASSWORD=$TARGET_DB_PASSWORD psql "$TARGET_DB_URL" -X -q -v ON_ERROR_STOP=1 "$@"
}

storage() {
	curl -s -o "$WORK/storage.out" -w '%{http_code}' -H "apikey: $TARGET_SECRET_KEY" \
		-H "Authorization: Bearer $TARGET_SECRET_KEY" -H "Content-Type: application/json" "$@"
}

lines() {
	wc -l <"$1" | tr -d ' '
}

# A regular expression for a URL, matching it only where it is not the start
# of a longer one.
url_pattern_sql() {
	cat <<'SQL'
create function pg_temp.url_pattern(u text) returns text language sql immutable as
	$f$ select regexp_replace(u, '([.^$*+?()\[\]{}|\\])', '\\\1', 'g') || '(?![[:alnum:]/_%~-]|\.[[:alnum:]])' $f$;
SQL
}

# Reads $WORK/repointed (dataset, geography, column, old, new as TSV) and
# points each dataset's references to old at new -- entries of the file lists,
# or URLs in a text column -- logging every pair as $1.
repoint() {
	{
		url_pattern_sql
		cat <<'SQL'
begin;
-- A move, not an edit: updated and updated_by stay as they were.
set local session_replication_role = replica;
create temp table repointed (dataset uuid, geography uuid, col text, old text, new text) on commit drop;
SQL
		printf '%s\n' "\\copy repointed from '$WORK/repointed'"
		cat <<'SQL'
delete from repointed r where not exists (
	select from public.datasets d
	where d.id = r.dataset and case r.col
		when 'processed_files' then exists (
			select from jsonb_array_elements(coalesce(d.processed_files, '[]')) f where f->>'endpoint' = r.old)
		when 'source_files' then exists (
			select from jsonb_array_elements(coalesce(d.source_files, '[]')) f where f->>'endpoint' = r.old)
		else coalesce((to_jsonb(d) -> r.col)::text ~ pg_temp.url_pattern(r.old), false)
	end);
update public.datasets d set processed_files = (
	select jsonb_agg(case when r.new is null then x.f else jsonb_set(x.f, '{endpoint}', to_jsonb(r.new)) end order by x.i)
	from jsonb_array_elements(d.processed_files) with ordinality x(f, i)
	left join repointed r on r.dataset = d.id and r.col = 'processed_files' and r.old = x.f->>'endpoint')
where d.id in (select dataset from repointed where col = 'processed_files');
update public.datasets d set source_files = (
	select jsonb_agg(case when r.new is null then x.f else jsonb_set(x.f, '{endpoint}', to_jsonb(r.new)) end order by x.i)
	from jsonb_array_elements(d.source_files) with ordinality x(f, i)
	left join repointed r on r.dataset = d.id and r.col = 'source_files' and r.old = x.f->>'endpoint')
where d.id in (select dataset from repointed where col = 'source_files');
do $do$
declare r record;
begin
	for r in select * from repointed where col not in ('processed_files', 'source_files') loop
		execute format('update public.datasets set %I = regexp_replace(%I::text, %L, %L, ''g'')::jsonb where id = %L',
			r.col, r.col, pg_temp.url_pattern(r.old), r.new, r.dataset);
	end loop;
end $do$;
SQL
		printf '%s\n' "\\o $WORK/repoints"
		cat <<'SQL'
-- A restored pair is logged as the pair it undoes.
select json_build_object('at', to_char(now() at time zone 'utc', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'),
	'dataset', dataset, 'geography', geography, 'column', col,
	'from', case when :'status' = 'restored' then new else old end,
	'to', case when :'status' = 'restored' then old else new end, 'status', :'status')
	from repointed;
\o
commit;
SQL
	} | target -At -v status="$1"
	cat "$WORK/repoints" >>"$DIR/repoints.jsonl"
}

if [ "$MODE" = rollback ]; then
	# A pair's last applied or restored line is its state; applied ones go back.
	# A reference repointed twice (a Safe Link unwrapped, then copied) only
	# matches its older pair once the newer one is undone, hence the passes.
	restored=0
	while :; do
		jq -sr 'group_by([.dataset, (.column // "processed_files"), .from]) | map(last) | .[]
			| select(.status == "applied")
			| [.dataset, .geography, (.column // "processed_files"), .to, .from] | join("\t")' \
			"$DIR/repoints.jsonl" >"$WORK/repointed"
		[ -s "$WORK/repointed" ] || break
		repoint restored
		[ -s "$WORK/repoints" ] || break
		restored=$((restored + $(lines "$WORK/repoints")))
	done
	step "Restored $restored references (logged in $DIR/repoints.jsonl)$([ ! -s "$WORK/repointed" ] || echo "; $(lines "$WORK/repointed") no longer match what the datasets name")."
	exit 0
fi

[ -x "$PAVER" ] || { echo "no paver binary at $PAVER: nix develop --command make -C paver build" >&2; exit 1; }
if [ -n "$(find "$REPO/paver" -maxdepth 1 \( -name '*.go' -o -name '*.sql' \) -newer "$PAVER")" ]; then
	echo "$PAVER is older than its sources: nix develop --command make -C paver build" >&2
	exit 1
fi

for b in "$BUCKET" $(jq -r '.[]' <<<"$COUNTRY_BUCKETS" | sort -u); do
	status=$(storage -X POST -d "{\"id\": \"$b\", \"name\": \"$b\", \"public\": true}" "$TARGET_URL/storage/v1/bucket")
	case $status in
		200) step "Created the public bucket $b." ;;
		400 | 409) grep -q 'already exists' "$WORK/storage.out" || { echo "bucket $b: HTTP $status $(cat "$WORK/storage.out")" >&2; exit 1; } ;;
		*) echo "bucket $b: HTTP $status $(cat "$WORK/storage.out")" >&2; exit 1 ;;
	esac
	storage "$TARGET_URL/storage/v1/bucket/$b" >/dev/null
	[ "$(jq -r .public "$WORK/storage.out")" = true ] ||
		{ echo "bucket $b is not public: paver checks its uploads through public URLs" >&2; exit 1; }
done

jq -n --arg default "$BUCKET" --argjson countries "$COUNTRY_BUCKETS" --arg public "$PUBLIC" \
	--arg storage "$TARGET_URL/storage/v1" --arg key "$TARGET_SECRET_KEY" \
	'[$default, ($countries | .[])] | unique
	| map({name: ., provider: "supabase", bucket: ., public: $public, storage: $storage, service_key: $key})' \
	>"$WORK/buckets.json"
chmod 600 "$WORK/buckets.json"

# Jobs from a SQL file ($1, path from the repo root), each given its
# country's bucket, without those already in it.
list() {
	target -At -v hosts="$LINK_HOSTS" -f "$REPO/$1" |
		jq -c --arg public "$PUBLIC" --arg default "$BUCKET" --argjson countries "$COUNTRY_BUCKETS" --arg only "$ONLY" \
			'.bucket = ($countries[.root // ""] // $default)
			| select(.bucket as $b | .endpoint | startswith($public + "/" + $b + "/") | not)
			| select($only == "" or .root == $only or .geography == $only)'
}

# Runs paver over the job list $1 into each job's bucket, recording in the
# manifest $2, $3 at a time.
run_paver() {
	local total b
	for b in $(jq -r .bucket "$1" | sort -u); do
		jq -c --arg b "$b" 'select(.bucket == $b)' "$1" >"$WORK/list"
		total=$(lines "$WORK/list")
		step "    $total into $b..."
		"$PAVER" repave -buckets "$WORK/buckets.json" -bucket "$b" -apply -move -j "$3" \
			-tmpdir "$DIR/tmp" -list "$WORK/list" -manifest "$2" 2>&1 |
			awk -v total="$total" '
				$3 ~ /^(done|unchanged|mismatch|skipped|failed)$/ { n++; printf "         [%d/%d] %s\n", n, total, $0; fflush(); next }
				$3 == "remove" { next }
				{ print; fflush() }'
	done
}

# The last entry of every job in the manifest $1.
last_entries() {
	jq -sc 'map({key: (.old + " " + (.geography // "")), value: .}) | from_entries | .[]' "$1"
}

if [ "$MODE" = repave ]; then
	step "Listing rasters on $TARGET_URL..."
	list paver/repave.sql >"$DIR/jobs.jsonl"
	step "1/2: $(lines "$DIR/jobs.jsonl") rasters to repave$([ -z "$ONLY" ] || echo " under $ONLY"), $JOBS at a time (a resumed run lists only new results)."
	[ ! -s "$DIR/jobs.jsonl" ] || run_paver "$DIR/jobs.jsonl" "$DIR/manifest.jsonl" "$JOBS"
	last_entries "$DIR/manifest.jsonl" >"$WORK/rasters"

	# A processed file is left to the copy pass unless every raster job for it
	# in its country moved it.
	step "Listing every other processed file..."
	list paver/files.sql | jq -c --slurpfile jobs "$DIR/jobs.jsonl" --slurpfile last "$WORK/rasters" '
		select(.column == "processed")
		| ($last | map({key: (.old + " " + (.geography // "")), value: .status}) | from_entries) as $status
		| ($jobs | group_by(.endpoint + " " + (.root // ""))
			| map({key: (.[0].endpoint + " " + (.[0].root // "")),
				value: all(.[]; $status[.endpoint + " " + .geography] == "done")})
			| from_entries) as $moved
		| select($moved[.endpoint + " " + (.root // "")] | not)' >"$DIR/copies-list.jsonl"
	step "2/2: $(lines "$DIR/copies-list.jsonl") processed files to copy as they are, $((JOBS * 2)) at a time."
else
	# A Safe Link wraps the file's URL in its url parameter.
	{
		echo "select d.id, d.geography_id, c.col, f->>'endpoint'"
		echo "from public.datasets d, lateral (values ('processed_files', d.processed_files), ('source_files', d.source_files)) c(col, files),"
		echo "	jsonb_array_elements(coalesce(c.files, '[]')) f"
		echo "where f->>'endpoint' ~ '^https://[a-z0-9]+\\.safelinks\\.protection\\.outlook\\.com/\\?(.*&)?url='"
	} | target -At -F $'\t' >"$WORK/safelinks"
	: >"$WORK/repointed"
	while IFS=$'\t' read -r dataset geography col old; do
		url=${old#*url=}
		url=${url%%&*}
		printf '%s\t%s\t%s\t%s\t%b\n' "$dataset" "$geography" "$col" "$old" "${url//%/\\x}" >>"$WORK/repointed"
	done <"$WORK/safelinks"
	if [ -s "$WORK/repointed" ]; then
		step "Unwrapping $(lines "$WORK/repointed") Outlook Safe Links..."
		repoint applied
	fi

	step "Listing source files and the file links in the datasets' text on $TARGET_URL..."
	list nix/supabase/links.sql >"$WORK/links"
	last_entries "$DIR/copies.jsonl" >"$WORK/copied"
	# Once per file and country: what an earlier step copied there is reused.
	{ list paver/files.sql | jq -c 'select(.column == "source")'; cat "$WORK/links"; } |
		jq -sc --slurpfile copied "$WORK/copied" '
			($copied | map(select(.status == "done") | {key: (.old + " " + (.root // "")), value: true}) | from_entries) as $done
			| group_by(.endpoint + " " + (.root // "")) | map(.[0])
			| .[] | select($done[.endpoint + " " + (.root // "")] | not)' >"$DIR/copies-list.jsonl"
	step "$(lines "$DIR/copies-list.jsonl") originals to copy as they are, $((JOBS * 2)) at a time."
fi

[ ! -s "$DIR/copies-list.jsonl" ] || run_paver "$DIR/copies-list.jsonl" "$DIR/copies.jsonl" $((JOBS * 2))
last_entries "$DIR/manifest.jsonl" >"$WORK/rasters"
last_entries "$DIR/copies.jsonl" >"$WORK/copies"

# kind, old, new, geography, root, bytes
{
	jq -r --arg public "$PUBLIC/" 'select(.status == "done" and (.new | startswith($public)))
		| ["raster", .old, .new, .geography, .root, .new_bytes] | map(. // "\\N" | tostring) | join("\t")' "$WORK/rasters"
	jq -r --arg public "$PUBLIC/" 'select(.status == "done" and (.new | startswith($public)))
		| ["copy", .old, .new, .geography, .root, .new_bytes] | map(. // "\\N" | tostring) | join("\t")' "$WORK/copies"
} >"$WORK/moves"

moves_table() {
	echo "create temp table moves (kind text, old text, new text, geography uuid, root uuid, bytes bigint);"
	printf '%s\n' "\\copy moves from '$WORK/moves'"
}

step "Checking $(lines "$WORK/moves") results against Storage..."
missing=$({
	moves_table
	echo "select count(*) from moves m where not exists (
		select from storage.objects o
		where :'public' || '/' || o.bucket_id || '/' || o.name = m.new
			and (o.metadata->>'size')::bigint = m.bytes);"
} | target -At -v public="$PUBLIC")
[ "$missing" = 0 ] || { echo "$missing results are missing from Storage or have the wrong size; nothing repointed" >&2; exit 1; }

# A repaved raster replaces its original in its own geography; a copy, in its
# whole country, wherever no repaved raster already did. Text is only searched
# for the URLs links.sql finds there.
[ "$MODE" = originals ] || : >"$WORK/links"
jq -r '.endpoint' "$WORK/links" >"$WORK/link-urls"
{
	moves_table
	url_pattern_sql
	printf '%s\n' "create temp table link_urls (url text);" "\\copy link_urls from '$WORK/link-urls'"
	cat <<SQL
create temp table refs as
	select d.id as dataset, d.geography_id as geography, t.path[1] as root, c.col, f->>'endpoint' as endpoint
	from public.datasets d
	join public.geographies_tree_up t on t.id = d.geography_id
	cross join lateral (values ('processed_files', d.processed_files), ('source_files', d.source_files)) c(col, files)
	cross join lateral jsonb_array_elements(coalesce(c.files, '[]')) f;
create temp table raster_moves as
	select distinct r.dataset, r.geography, r.col, m.old, m.new
	from refs r join moves m on m.kind = 'raster' and m.old = r.endpoint and m.geography = r.geography;
select distinct on (dataset, col, old) * from (
	select * from raster_moves
	union all
	select r.dataset, r.geography, r.col, m.old, m.new
		from refs r join moves m on m.kind = 'copy' and m.old = r.endpoint and m.root = r.root
		where not exists (select from raster_moves x where x.dataset = r.dataset and x.col = r.col and x.old = m.old)
	union all
	select d.id, d.geography_id, c.col, m.old, m.new
		from moves m
		join link_urls l on l.url = m.old
		join public.geographies_tree_up t on t.path[1] = m.root
		join public.datasets d on d.geography_id = t.id
		cross join lateral (values $(for c in $TEXT_COLUMNS; do printf "('%s', d.%s::text), " "$c" "$c"; done | sed 's/, $//')) c(col, text)
		where m.kind = 'copy' and c.text ~ pg_temp.url_pattern(m.old)
) all_moves order by dataset, col, old;
SQL
} | target -At -F $'\t' >"$WORK/repointed"
step "Repointing $(lines "$WORK/repointed") references..."
repoint applied
step "Repointed $(lines "$WORK/repoints") (logged in $DIR/repoints.jsonl; undo with: migrate-infra ${MIGRATE_TARGET:-<target>} rollback)."

# What this step leaves outside the project's Storage, with what its last
# attempt says.
if [ "$MODE" = repave ]; then
	echo "select distinct f->>'endpoint' from public.datasets d, jsonb_array_elements(coalesce(d.processed_files, '[]')) f
		where f->>'endpoint' like 'http%' and not starts_with(f->>'endpoint', :'public' || '/') order by 1" |
		target -At -v public="$PUBLIC" >"$WORK/outside"
	what="processed files"
else
	{
		echo "select distinct f->>'endpoint' from public.datasets d, jsonb_array_elements(coalesce(d.source_files, '[]')) f
			where f->>'endpoint' like 'http%' and not starts_with(f->>'endpoint', :'public' || '/');"
	} | target -At -v public="$PUBLIC" >"$WORK/outside"
	target -At -v hosts="$LINK_HOSTS" -f "$REPO/nix/supabase/links.sql" |
		jq -r --arg public "$PUBLIC/" '.endpoint | select(startswith($public) | not)' >>"$WORK/outside"
	sort -u -o "$WORK/outside" "$WORK/outside"
	what="originals"
fi
step "$(lines "$WORK/outside") $what in the project are still outside its Storage."
cat "$WORK/rasters" "$WORK/copies" | jq -rn --rawfile outside "$WORK/outside" --arg dir "$DIR" '
	(reduce inputs as $e ({}; .[$e.old] = $e)) as $last
	| [$outside | split("\n")[] | select(. != "") | {endpoint: ., e: $last[.]}]
	| (map(select(.e)) | .[:30][] | "         \(.e.routine) \(.e.status): \(.endpoint) \(.e.error // "")"),
	  (map(select(.e)) | if length > 30 then "         … and \(length - 30) more in \($dir)" else empty end),
	  (map(select(.e | not)) | if length > 0 then "         \(length) not listed in this run (REPAVE_ONLY)" else empty end)'
