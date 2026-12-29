# supabase-repave — move the files a Supabase project's datasets name into
# its Storage; the repave and originals steps of migrate-data.
#
#   supabase-repave repave     processed files: published rasters re-encoded,
#                              or rebuilt with REPAVE_REBUILD (paver/repave.sql), under
#                              <country>/<geography>/<sha256>, every other
#                              processed file, and every raster that could not
#                              be moved, copied as it is (paver/files.sql)
#   supabase-repave originals  the unpaved originals: source files
#                              (paver/files.sql) and the file-store URLs in the
#                              datasets' text (links.sql), copied as they are;
#                              Outlook Safe Links are unwrapped first; and the
#                              files the apps name by path (REPAVE_ASSETS),
#                              copied under their keys
#   supabase-repave rollback   point the datasets back at what they named
#   supabase-repave check      read only: every published raster's header,
#                              for the layout repave writes -- in its bucket,
#                              DEFLATE, one plane per band in 64-row strips,
#                              and three bands where crop-raster made it; every
#                              file the datasets name in Storage, for a key
#                              with an extension and a type the CDN compresses
#                              where it can; and what is still outside the
#                              buckets. Fails on any of the first two, except a
#                              published raster copied as it was because its
#                              rebuild differed, and a key with no extension.
#                              Headers already read are kept in
#                              MIGRATE_DIR/headers-*.tsv: a file named by its
#                              checksum never changes
#
# A copy is made once per country, under the highest geography naming the file
# there, as <sha256>.<ext>; every dataset in the country then shares it. A
# country's files go to its bucket in REPAVE_COUNTRY_BUCKETS, the rest to
# REPAVE_BUCKET, both in the project's Storage. Files in a kept bucket outside
# Supabase (India's, in AWS) stay where they are: it is never written, and its
# files count as in their bucket. Files already in their bucket are not
# listed again and the manifests resume, so a rerun picks up only what is left.
# Each step ends with one transaction that repoints the datasets, after checking
# every result's size, in storage.objects or by its URL; every change is
# appended to MIGRATE_DIR/repoints.jsonl. Originals are never deleted.
#
#   TARGET_DB_URL, TARGET_DB_PASSWORD, TARGET_URL, TARGET_SECRET_KEY
#                           as for supabase-load
#   REPAVE_BUCKET           Storage bucket for files, created public
#   REPAVE_COUNTRY_BUCKETS  <country id>=<bucket>,… for countries with their own
#   REPAVE_KEEP_PREFIXES    URL prefixes, comma-separated, of the buckets
#                           outside Supabase whose files stay where they are
#   REPAVE_SKIP_COUNTRIES   country ids, comma-separated, whose files are left
#                           where they are
#   REPAVE_SKIP_URLS       URLs, comma-separated, left where they are
#   REPAVE_FORCE            re-process every raster even if it is already in
#                           its bucket, and start the manifests from empty
#   REPAVE_REBUILD          rebuild crop-rasters from their recorded parameters
#                           with the current paver instead of re-encoding them
#   REPAVE_ONLY             a country (or geography) id: only its files
#   REPAVE_JOBS             rasters processed at once; copies run twice as many
#   REPAVE_LINK_HOSTS       regular expression for the hosts whose links in the
#                           text are files to copy
#   REPAVE_ASSETS           comma-separated S3 URLs (virtual-hosted style, keys
#                           not URL-encoded) of files the apps build from a base
#                           URL, copied into REPAVE_BUCKET under the same key;
#                           one ending in / names every object under it;
#                           Storage rejects [ and ], which become ( and )
#   MIGRATE_DIR             manifests, repoints and scratch space
#   MIGRATE_PAVER           the paver binary
#   MIGRATE_TARGET          the migrate-data target, for the undo hint
#
# migrate-data sets all but TARGET_DB_PASSWORD, TARGET_SECRET_KEY and
# REPAVE_ONLY from the flake's migrate-targets.

set -euo pipefail

: "${TARGET_DB_URL:?}" "${TARGET_URL:?}" "${TARGET_SECRET_KEY:?}"
TARGET_DB_PASSWORD=${TARGET_DB_PASSWORD:-}
REPO=${REPO:-$PWD}
BUCKET=${REPAVE_BUCKET:?}
JOBS=${REPAVE_JOBS:?}
LINK_HOSTS=${REPAVE_LINK_HOSTS:?}
DIR=${MIGRATE_DIR:?}
PAVER=${MIGRATE_PAVER:-}
ONLY=${REPAVE_ONLY:-}
SKIP=${REPAVE_SKIP_COUNTRIES:-}
SKIP_URLS=${REPAVE_SKIP_URLS:-}
FORCE=${REPAVE_FORCE:-}
PUBLIC="$TARGET_URL/storage/v1/object/public"
MODE=${1:-repave}
RUNNER=${MIGRATE_RUNNER:-local}
TEXT_COLUMNS="metadata name_long_translations description_translations cautions_translations sources_translations license_translations suggested_citation_translations"

case $MODE in repave | originals | rollback | check) ;; *) echo "usage: supabase-repave [repave|originals|rollback|check]" >&2; exit 2 ;; esac
case $RUNNER in local | fly) ;; *) echo "unknown MIGRATE_RUNNER: $RUNNER" >&2; exit 2 ;; esac

COUNTRY_BUCKETS=$(jq -nc --arg s "${REPAVE_COUNTRY_BUCKETS:-}" \
	'$s | split(",") | map(select(. != "") | split("=") | {key: .[0], value: .[1]}) | from_entries')
KEPT=$(jq -nc --arg s "${REPAVE_KEEP_PREFIXES:-}" '$s | split(",") | map(select(. != ""))')

# Per bucket, the URL prefix of the files in it.
HOMES=$(jq -nc --arg default "$BUCKET" --argjson countries "$COUNTRY_BUCKETS" --arg public "$PUBLIC" '
	[$default, ($countries | .[])] | unique | map({key: ., value: ["\($public)/\(.)/"]}) | from_entries')

# Reads URLs, one per line, and prints those in none of the buckets.
outside_buckets() {
	jq -Rr --argjson homes "$HOMES" --argjson kept "$KEPT" \
		'select(. as $u | [$homes[][], $kept[]] | any(. as $p | $u | startswith($p)) | not)'
}

mkdir -p "$DIR/tmp"
if [ "$RUNNER" = fly ] && { [ "$MODE" = repave ] || [ "$MODE" = originals ]; }; then
	migrate-fly pull-manifests "$MODE"
fi
touch "$DIR/repoints.jsonl"
if [ -n "$FORCE" ]; then
	: >"$DIR/manifest.jsonl"
	: >"$DIR/copies.jsonl"
else
	touch "$DIR/manifest.jsonl" "$DIR/copies.jsonl"
fi
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

step() {
	printf '[%4ss] %s\n' "$SECONDS" "$*"
}

target() {
	PGPASSWORD=$TARGET_DB_PASSWORD psql "$TARGET_DB_URL" -X -q -v ON_ERROR_STOP=1 "$@"
}

storage() {
	curl -s -o "$WORK/storage.out" -w '%{http_code}' \
		-H @<(printf 'apikey: %s\nAuthorization: Bearer %s\n' "$TARGET_SECRET_KEY" "$TARGET_SECRET_KEY") \
		-H "Content-Type: application/json" "$@"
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

# The bucket and object name of a URL under the public prefix, so a lookup
# uses storage.objects' (bucket_id, name) index.
storage_path_sql() {
	cat <<'SQL'
create function pg_temp.storage_path(prefix text, url text) returns table (bucket text, name text)
	language sql immutable as
	$f$ select split_part(p, '/', 1), substr(p, length(split_part(p, '/', 1)) + 2)
	from (select substr(url, length(prefix) + 2) as p) x $f$;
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
-- One statement rewrites every text column; the role's default would cancel it.
set local statement_timeout = 0;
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

if [ "$MODE" = check ]; then
	step "Listing published rasters on $TARGET_URL..."
	target -At -v rebuild="${REPAVE_REBUILD:-}" -f "$REPO/paver/repave.sql" |
		jq -c --arg only "$ONLY" --arg skip "$SKIP" --arg skip_urls "$SKIP_URLS" '
			select((.root // "") as $r | $skip | split(",") | index($r) | not)
			| select(.endpoint as $e | $skip_urls | split(",") | index($e) | not)
			| select($only == "" or .root == $only or .geography == $only)' >"$WORK/listed"
	jq -c --argjson kept "$KEPT" 'select(.endpoint as $u | $kept | any(. as $p | $u | startswith($p)) | not)' \
		"$WORK/listed" >"$WORK/rasters"
	[ "$(lines "$WORK/listed")" = "$(lines "$WORK/rasters")" ] ||
		step "$(($(lines "$WORK/listed") - $(lines "$WORK/rasters"))) raster references are in kept buckets, left as they are."
	jq -r '.endpoint' "$WORK/rasters" | sort -u >"$WORK/endpoints"

	# endpoint, then what is wrong with it, comma-separated; nothing when all is well.
	# Storage answers a burst of reads with 429 and the odd 500: GDAL retries them.
	# shellcheck disable=SC2329 # run by xargs' shells
	inspect() {
		local info
		info=$(GDAL_HTTP_MAX_RETRY=6 GDAL_HTTP_RETRY_DELAY=2 GDAL_DISABLE_READDIR_ON_OPEN=EMPTY_DIR \
			gdalinfo -json "/vsicurl/$1" 2>/dev/null) || { printf '%s\tunreadable\n' "$1"; return; }
		jq -r --arg u "$1" '[
			(if .metadata.IMAGE_STRUCTURE.COMPRESSION != "DEFLATE" then "compression \(.metadata.IMAGE_STRUCTURE.COMPRESSION // "none")" else empty end),
			(if .metadata.IMAGE_STRUCTURE.INTERLEAVE != "BAND" then "interleave \(.metadata.IMAGE_STRUCTURE.INTERLEAVE // "?")" else empty end),
			(if .bands[0].block[1] != ([64, .size[1]] | min) then "strips of \(.bands[0].block[1]) rows" else empty end),
			"bands=\(.bands | length)"
		] | "\($u)\t\(join(","))"' <<<"$info"
	}
	export -f inspect
	# Named by what inspect reports, so a change to it reads every header again.
	known=$DIR/headers-$(declare -f inspect | sha256sum | cut -c1-8).tsv
	touch "$known"
	awk -F'\t' 'NR == FNR { seen[$1] = 1; next } !($1 in seen)' "$known" "$WORK/endpoints" >"$WORK/unread"
	[ -s "$known" ] || cp "$WORK/endpoints" "$WORK/unread"
	step "Reading the headers of $(lines "$WORK/unread") rasters, $((JOBS * 4)) at a time ($(($(lines "$WORK/endpoints") - $(lines "$WORK/unread"))) read before)..."
	# shellcheck disable=SC2016 # $1 is the child shell's
	tr '\n' '\0' <"$WORK/unread" | xargs -0 -P $((JOBS * 4)) -I{} bash -c 'inspect "$1"' _ {} >"$WORK/read"
	cat "$known" "$WORK/read" >"$WORK/headers"
	awk -F'\t' '$1 ~ /\/[0-9a-f]{64}\.[[:alnum:]]+$/ && $2 != "unreadable"' "$WORK/read" >>"$known"

	report=$DIR/check-$(date -u +%Y%m%dT%H%M%SZ).tsv
	# Copies of the rasters whose rebuild was refused, as they were published.
	jq -n --slurpfile rebuilt "$DIR/manifest.jsonl" --slurpfile copied "$DIR/copies.jsonl" '
		($rebuilt | map({key: (.old + " " + (.geography // "")), value: .}) | from_entries
			| map(select(.status == "mismatch") | {key: .old, value: true}) | from_entries) as $refused
		| $copied | map(select(.status == "done" and $refused[.old]) | {key: .new, value: true}) | from_entries' \
		>"$WORK/refused.json"
	jq -rn --argjson homes "$HOMES" --rawfile headers "$WORK/headers" --slurpfile refused "$WORK/refused.json" '
		($headers | split("\n") | map(select(. != "") | split("\t") | {key: .[0], value: (.[1] | split(","))}) | from_entries) as $h
		| inputs
		| . as $j
		| ($h[.endpoint] // ["unreadable"]) as $found
		| [
			(if [$homes[][]] | any(. as $p | $j.endpoint | startswith($p)) then empty else "outside the buckets" end),
			($found[] | select(startswith("bands=") | not)),
			(if $j.routine == "crop-raster" and ($found | index("bands=3") | not) then "\($found | map(select(startswith("bands="))) | .[0] // "bands=?"), want 3" else empty end)
		] as $wrong
		| ($refused[0][$j.endpoint] == true and ($wrong | any(. == "unreadable" or . == "outside the buckets") | not)) as $accepted
		| [$j.dataset, $j.geography, $j.root, ($j.routine // "re-encode"), $j.endpoint,
			(if $accepted then "" else ($wrong | join(", ")) end),
			(if $accepted then ($wrong | join(", ")) else "" end)] | @tsv' \
		"$WORK/rasters" >"$report"

	bad=$(awk -F'\t' '$6 != ""' "$report" | wc -l | tr -d ' ')
	step "$(lines "$report") raster references, $bad not repaved (all of them in $report)."
	awk -F'\t' '$6 != "" { print $6 }' "$report" | tr ',' '\n' | sed 's/^ *//; s/bands=[0-9?]*, want 3/wrong band count for crop-raster/' |
		sort | uniq -c | sort -rn | sed 's/^/         /'
	awk -F'\t' '$6 != "" && shown++ < 20 { printf "         %s  %s  (%s)\n", $1, $5, $6 }' "$report"
	accepted=$(awk -F'\t' '$7 != ""' "$report" | wc -l | tr -d ' ')
	[ "$accepted" = 0 ] || step "$accepted kept as published: the rebuild gave other values, so the file was copied as it was."

	# What paver's object_types would not have written: a bare key, no type,
	# or a CSV the CDN does not compress.
	types=$DIR/types-$(date -u +%Y%m%dT%H%M%SZ).tsv
	{ storage_path_sql; cat; } <<'SQL' | target -At -F $'\t' -v public="$PUBLIC" >"$types"
select distinct d.id, f->>'endpoint', o.metadata->>'mimetype',
	case
		when o.name is null then 'missing'
		when o.name !~ '\.[[:alnum:]]{1,8}$' then 'no extension'
		when coalesce(o.metadata->>'mimetype', 'application/octet-stream') = 'application/octet-stream' then 'untyped'
		when o.name ~* '\.csv$' and o.metadata->>'mimetype' !~ '^text/plain' then 'csv not compressed'
	end as problem
from public.datasets d
cross join lateral (values (d.processed_files), (d.source_files)) c(files)
cross join lateral jsonb_array_elements(coalesce(c.files, '[]')) f
cross join lateral pg_temp.storage_path(:'public', f->>'endpoint') p
left join storage.objects o on o.bucket_id = p.bucket and o.name = p.name
where starts_with(f->>'endpoint', :'public' || '/')
SQL
	wrong=$(awk -F'\t' '$4 != "" && $4 != "no extension"' "$types" | wc -l | tr -d ' ')
	step "$(lines "$types") file references in Storage, $wrong missing or with the wrong type (all of them in $types)."
	awk -F'\t' '$4 != "" { print $4 ($4 == "no extension" ? " (accepted: the original had none)" : "") }' "$types" |
		sort | uniq -c | sort -rn | sed 's/^/         /'

	{
		echo "select distinct f->>'endpoint' from public.datasets d,"
		echo "	lateral (values (d.processed_files), (d.source_files)) c(files), jsonb_array_elements(coalesce(c.files, '[]')) f"
		echo "where f->>'endpoint' like 'http%';"
	} | target -At | outside_buckets >"$WORK/outside"
	target -At -v hosts="$LINK_HOSTS" -f "$REPO/nix/supabase/links.sql" | jq -r '.endpoint' | outside_buckets >>"$WORK/outside"
	sort -u "$WORK/outside" >"$DIR/outside.txt"
	step "$(lines "$DIR/outside.txt") files the datasets name are still outside the buckets (in $DIR/outside.txt)."
	sed 's|^\(https*://[^/]*\)/.*|\1|' "$DIR/outside.txt" | sort | uniq -c | sort -rn | sed 's/^/         /'

	if [ "$bad" != 0 ] || [ "$wrong" != 0 ]; then
		step "Check failed: $bad rasters and $wrong files to fix."
		exit 1
	fi
	step "Check passed."
	exit
fi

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

if [ "$RUNNER" = local ]; then
	[ -x "$PAVER" ] || { echo "no paver binary at $PAVER (migrate-data builds one)" >&2; exit 1; }
fi

for b in $(jq -r 'keys[]' <<<"$HOMES"); do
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

# Paver gets only the project's buckets, in its environment, never on disk.
PAVER_BUCKETS_JSON=$(TARGET_SECRET_KEY=$TARGET_SECRET_KEY jq -nc --argjson homes "$HOMES" --arg public "$PUBLIC" \
	--arg storage "$TARGET_URL/storage/v1" \
	'$homes | keys | map({name: ., provider: "supabase", bucket: ., public: $public, storage: $storage, service_key: $ENV.TARGET_SECRET_KEY})')
export PAVER_BUCKETS_JSON

# Jobs from a SQL file ($1, path from the repo root), each given its
# country's bucket, without those already in it, in a kept bucket or in a
# skipped country.
# $2 "force" lists even files already in their bucket.
list() {
	target -At -v hosts="$LINK_HOSTS" -v rebuild="${REPAVE_REBUILD:-}" -f "$REPO/$1" |
		jq -c --argjson homes "$HOMES" --argjson kept "$KEPT" --arg default "$BUCKET" --argjson countries "$COUNTRY_BUCKETS" --arg only "$ONLY" --arg skip "$SKIP" --arg skip_urls "$SKIP_URLS" --arg force "${2:-}" \
			'.bucket = ($countries[.root // ""] // $default)
			| select(.endpoint as $u | $kept | any(. as $p | $u | startswith($p)) | not)
			| select($force == "force" or (.endpoint as $u | $homes[.bucket] | any(. as $p | $u | startswith($p)) | not))
			| select((.root // "") as $r | $skip | split(",") | index($r) | not)
			| select(.endpoint as $e | $skip_urls | split(",") | index($e) | not)
			| select($only == "" or .root == $only or .geography == $only)'
}

# Runs paver over the job list $1 into each job's bucket, recording in the
# manifest $2, $3 at a time.
run_paver_list() { # bucket, list, manifest, jobs
	if [ "$RUNNER" = fly ]; then
		migrate-fly run-repave "$MODE" "$2" "$3" "$1" "$4"
	else
		"$PAVER" repave -bucket "$1" -apply -move -j "$4" \
			-tmpdir "$DIR/tmp" -list "$2" -manifest "$3"
	fi
}

run_paver() {
	local total b
	for b in $(jq -r .bucket "$1" | sort -u); do
		jq -c --arg b "$b" 'select(.bucket == $b)' "$1" >"$WORK/list"
		total=$(lines "$WORK/list")
		step "    $total into $b..."
		run_paver_list "$b" "$WORK/list" "$2" "$3" 2>&1 |
			awk -v total="$total" '
				$3 ~ /^(done|unchanged|mismatch|skipped|failed|unusable)$/ { n++; printf "         [%d/%d] %s\n", n, total, $0; fflush(); next }
				$3 == "remove" { next }
				{ print; fflush() }'
	done
}

# Copy jobs for REPAVE_ASSETS, listing the prefixes on S3.
assets() {
	local u base key token page
	local -a urls
	IFS=, read -ra urls <<<"${REPAVE_ASSETS:-}"
	for u in "${urls[@]}"; do
		base=${u%%.amazonaws.com/*}.amazonaws.com/
		key=${u#"$base"}
		if [ "${key%/}" = "$key" ]; then
			printf '%s\t%s\n' "$base" "$key"
			continue
		fi
		token=
		while :; do
			page=$(curl -sf "$base?list-type=2&prefix=$(jq -rn --arg k "$key" '$k | @uri')${token:+&continuation-token=$(jq -rn --arg t "$token" '$t | @uri')}") ||
				{ echo "cannot list $u" >&2; exit 1; }
			grep -o '<Key>[^<]*</Key>' <<<"$page" | sed 's/<\/*Key>//g; s/&quot;/"/g; s/&apos;/'"'"'/g; s/&lt;/</g; s/&gt;/>/g; s/&amp;/\&/g' |
				awk -v base="$base" '!/\/$/ { print base "\t" $0 }' || true
			token=$(grep -o '<NextContinuationToken>[^<]*' <<<"$page" | sed 's/.*>//') || true
			[ -n "$token" ] || break
		done
	done | jq -Rc --arg bucket "$BUCKET" 'split("\t") as [$base, $key]
		| {endpoint: ($base + ($key | split("/") | map(@uri) | join("/"))), routine: "copy",
			object: ($key | gsub("\\["; "(") | gsub("\\]"; ")")), bucket: $bucket}'
}

# The last entry of every job in the manifest $1.
last_entries() {
	jq -sc 'map({key: (.old + " " + (.geography // "")), value: .}) | from_entries | .[]' "$1"
}

if [ "$MODE" = repave ]; then
	step "Listing rasters on $TARGET_URL..."
	list paver/repave.sql "${FORCE:+force}" >"$DIR/jobs.jsonl"
	# A rebuild that failed is copied as it is, which puts its file in the bucket
	# and out of the list above: it is rebuilt again until one succeeds or is
	# refused.
	if [ -z "$FORCE" ]; then
		list paver/repave.sql force | jq -c --slurpfile m "$DIR/manifest.jsonl" --slurpfile listed "$DIR/jobs.jsonl" '
			($m | map(select(.routine == "crop-raster")) | map({key: (.dataset + " " + (.geography // "")), value: .status}) | from_entries) as $last
			| ($m | map({key: (.old + " " + (.geography // "")), value: .status}) | from_entries) as $file
			| ($listed | map(.endpoint)) as $seen
			| select(.routine == "crop-raster" and $last[.dataset + " " + (.geography // "")] == "failed")
			# A file another dataset shares was rebuilt or refused under its job.
			| select(($file[.endpoint + " " + (.geography // "")] // "failed") == "failed")
			| select(.endpoint as $e | $seen | index($e) | not)' >"$WORK/retries"
		cat "$WORK/retries" >>"$DIR/jobs.jsonl"
	fi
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
	: >"$WORK/assets"
	[ -n "$ONLY" ] || assets >"$WORK/assets"
	step "$(lines "$WORK/assets") files the apps name by path."
	{ list paver/files.sql | jq -c 'select(.column == "source")'; cat "$WORK/links" "$WORK/assets"; } |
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
	jq -r --argjson homes "$HOMES" 'select(.status == "done" and (.new as $u | [$homes[][]] | any(. as $p | $u | startswith($p))))
		| ["raster", .old, .new, .geography, .root, .new_bytes] | map(. // "\\N" | tostring) | join("\t")' "$WORK/rasters"
	jq -r --argjson homes "$HOMES" 'select(.status == "done" and (.new as $u | [$homes[][]] | any(. as $p | $u | startswith($p))))
		| ["copy", .old, .new, .geography, .root, .new_bytes] | map(. // "\\N" | tostring) | join("\t")' "$WORK/copies"
} >"$WORK/moves"

moves_table() {
	echo "create temp table moves (kind text, old text, new text, geography uuid, root uuid, bytes bigint);"
	printf '%s\n' "\\copy moves from '$WORK/moves'"
}

step "Checking $(lines "$WORK/moves") results against their buckets..."
missing=$({
	moves_table
	storage_path_sql
	echo "select count(*) from moves m cross join lateral pg_temp.storage_path(:'public', m.new) p
		where starts_with(m.new, :'public' || '/') and not exists (
		select from storage.objects o
		where o.bucket_id = p.bucket and o.name = p.name
			and (o.metadata->>'size')::bigint = m.bytes);"
} | target -At -v public="$PUBLIC")
while IFS=$'\t' read -r _ _ new _ _ bytes; do
	case $new in "$PUBLIC"/*) continue ;; esac
	size=$(curl -sfI "$new" | tr -d '\r' | awk 'tolower($1) == "content-length:" { print $2 }')
	[ "$size" = "$bytes" ] || missing=$((missing + 1))
done <"$WORK/moves"
[ "$missing" = 0 ] || { echo "$missing results are missing from their buckets or have the wrong size; nothing repointed" >&2; exit 1; }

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
		where m.kind = 'copy' and strpos(c.text, m.old) > 0 and c.text ~ pg_temp.url_pattern(m.old)
) all_moves order by dataset, col, old;
SQL
} | target -At -F $'\t' >"$WORK/repointed"
step "Repointing $(lines "$WORK/repointed") references..."
repoint applied
step "Repointed $(lines "$WORK/repoints") (logged in $DIR/repoints.jsonl; undo with: migrate-data ${MIGRATE_TARGET:-<target>} rollback)."

# What this step leaves outside the buckets, with what its last attempt says.
if [ "$MODE" = repave ]; then
	echo "select distinct f->>'endpoint' from public.datasets d, jsonb_array_elements(coalesce(d.processed_files, '[]')) f
		where f->>'endpoint' like 'http%' order by 1" |
		target -At | outside_buckets >"$WORK/outside"
	what="processed files"
else
	echo "select distinct f->>'endpoint' from public.datasets d, jsonb_array_elements(coalesce(d.source_files, '[]')) f
		where f->>'endpoint' like 'http%';" |
		target -At | outside_buckets >"$WORK/outside"
	target -At -v hosts="$LINK_HOSTS" -f "$REPO/nix/supabase/links.sql" |
		jq -r '.endpoint' | outside_buckets >>"$WORK/outside"
	sort -u -o "$WORK/outside" "$WORK/outside"
	what="originals"
fi
step "$(lines "$WORK/outside") $what in the project are still outside their buckets."
cat "$WORK/rasters" "$WORK/copies" | jq -rn --rawfile outside "$WORK/outside" --arg dir "$DIR" '
	(reduce inputs as $e ({}; .[$e.old] = $e)) as $last
	| [$outside | split("\n")[] | select(. != "") | {endpoint: ., e: $last[.]}]
	| def listed($what; $hint): if length > 0 then
			"         \(length) \($what)\($hint)",
			(.[:30][] | "           \(.e.routine): \(.endpoint) \(.e.error // "")"),
			(if length > 30 then "           … and \(length - 30) more in \($dir)" else empty end)
		else empty end;
	  (map(select(.e.status == "failed")) | listed("failed, recoverable"; ": run the step again to retry them")),
	  (map(select(.e.status == "unusable")) | listed("unusable, irrecoverable"; ": gone, forbidden or not the file they claim; they stay where they are")),
	  (map(select(.e and (.e.status | IN("failed", "unusable") | not))) | listed("left as they are"; "")),
	  (map(select(.e | not)) | if length > 0 then "         \(length) not listed in this run (REPAVE_ONLY, REPAVE_SKIP_COUNTRIES, REPAVE_SKIP_URLS)" else empty end)'

if [ "$RUNNER" = fly ]; then
	migrate-fly push-manifests "$MODE"
fi
