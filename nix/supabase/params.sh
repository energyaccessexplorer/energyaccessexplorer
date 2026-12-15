# supabase-params — record the parameters each dataset's paver outputs were
# made with; the params step of migrate-data.
#
#   supabase-params
#
# Every dataset that publishes paver outputs is listed (paver/params.sql) with
# the routine admin would pave it with, and `paver infer` reruns that routine
# for each candidate set of parameters the dialog could have sent, comparing
# what it produces with the published file until one reproduces it
# (paver/infer.go). The manifest MIGRATE_DIR/params.jsonl holds the answer per
# dataset; one transaction then writes them. Inferred parameters are written
# only when they rebuilt the published outputs (reproduced or equivalent) or, for
# a crop raster, agree with it on its own grid (matched); a dataset whose
# inferred parameters were checked again and no longer do loses them. One that
# could not be checked (failed, which may pass, or unusable, which will not)
# keeps what it has, unless the grid check's criteria have changed since it was
# matched. One whose
# parameters an admin recorded keeps them -- only its check is updated.
# `session_replication_role = replica` keeps `updated` as it was: this is not
# an edit.
#
# The manifest is read to resume: a job whose inputs still have a validated
# entry is not run again, so a rerun after a database reload only writes the
# column back; everything else is checked again on every run.
#
#   TARGET_DB_URL, TARGET_DB_PASSWORD, TARGET_URL, TARGET_SECRET_KEY
#                          as for supabase-load
#   MIGRATE_DIR            manifests and scratch space
#   MIGRATE_PAVER          the paver binary
#   PARAMS_JOBS            routines run at once
#   PARAMS_ONLY            a country (or geography) id: only its datasets
#   REPAVE_KEEP_PREFIXES   datasets whose outputs are all under these URL
#                          prefixes (kept buckets) are left out
#
# migrate-data sets all but TARGET_DB_PASSWORD, TARGET_SECRET_KEY and
# PARAMS_ONLY from the flake's migrate-targets.

set -euo pipefail

: "${TARGET_DB_URL:?}" "${TARGET_URL:?}" "${TARGET_SECRET_KEY:?}"
TARGET_DB_PASSWORD=${TARGET_DB_PASSWORD:-}
REPO=${REPO:-$PWD}
JOBS=${PARAMS_JOBS:?}
DIR=${MIGRATE_DIR:?}
PAVER=${MIGRATE_PAVER:-}
ONLY=${PARAMS_ONLY:-}
RUNNER=${MIGRATE_RUNNER:-local}
case $RUNNER in local | fly) ;; *) echo "unknown MIGRATE_RUNNER: $RUNNER" >&2; exit 2 ;; esac

mkdir -p "$DIR/tmp"
if [ "$RUNNER" = fly ]; then
	migrate-fly pull-manifests params
fi
touch "$DIR/params.jsonl"
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

step() {
	printf '[%4ss] %s\n' "$SECONDS" "$*"
}

target() {
	PGPASSWORD=$TARGET_DB_PASSWORD psql "$TARGET_DB_URL" -X -q -v ON_ERROR_STOP=1 "$@"
}

lines() {
	wc -l <"$1" | tr -d ' '
}

have=$({ echo "select 1 from information_schema.columns
	where table_schema = 'public' and table_name = 'datasets' and column_name = 'paver_params';"; } |
	target -At)
[ "$have" = 1 ] ||
	{ echo "public.datasets.paver_params is missing: apply the migrations (nix run .#deploy -- <environment> supabase)" >&2; exit 1; }

if [ "$RUNNER" = local ]; then
	[ -x "$PAVER" ] || { echo "no paver binary at $PAVER (migrate-data builds one)" >&2; exit 1; }
fi

# Repave leaves the kept buckets' files as they are: nothing to rebuild there.
KEPT=$(jq -nc --arg s "${REPAVE_KEEP_PREFIXES:-}" '$s | split(",") | map(select(. != ""))')

step "Listing datasets with paver outputs on $TARGET_URL..."
target -At -f "$REPO/paver/params.sql" |
	jq -c --arg only "$ONLY" --argjson kept "$KEPT" '
		select($only == "" or .root == $only or .geography == $only)
		| select([.outputs[]] | all(. as $u | $kept | any(. as $p | $u | startswith($p))) | not)' \
		>"$DIR/params-jobs.jsonl"
total=$(lines "$DIR/params-jobs.jsonl")
step "$total datasets to infer, $JOBS at a time (a resumed run reruns only what changed)."

if [ -s "$DIR/params-jobs.jsonl" ]; then
	if [ "$RUNNER" = fly ]; then
		repoints=()
		[ ! -s "$DIR/repoints.jsonl" ] || repoints=("$DIR/repoints.jsonl")
		run_infer() {
			migrate-fly run-infer "$DIR/params-jobs.jsonl" "$DIR/params.jsonl" "$JOBS" \
				${repoints[@]+"${repoints[@]}"}
		}
	else
		repoints=()
		[ ! -s "$DIR/repoints.jsonl" ] || repoints=(-repoints "$DIR/repoints.jsonl")
		run_infer() {
			"$PAVER" infer -j "$JOBS" -tmpdir "$DIR/tmp" -list "$DIR/params-jobs.jsonl" \
				-manifest "$DIR/params.jsonl" "${repoints[@]}"
		}
	fi

	run_infer 2>&1 |
		awk -v total="$total" '
			{ for (i = 1; i <= 3; i++) if ($i ~ /^(reproduced|equivalent|matched|differs|failed|unusable|unchecked)$/) {
				n++; printf "         [%d/%d] %s\n", n, total, $0; fflush(); next }
			  print; fflush() }'
fi

# The last entry per dataset: what this run settled on, and what earlier runs
# settled for the datasets it did not reach.
jq -sc 'group_by(.dataset) | map(last) | .[]' "$DIR/params.jsonl" >"$WORK/entries"
jq -r '[.dataset, .origin, .routine, (.params // {} | tojson), (.check | tojson), .at] | @tsv' \
	"$WORK/entries" >"$WORK/entries.tsv"

step "Writing $(lines "$WORK/entries.tsv") datasets' parameters..."

{
	cat <<'SQL'
begin;
-- A record, not an edit: updated and updated_by stay as they were. Superusers
-- skip the triggers wholesale; a table owner stands the update triggers down
-- instead -- before_any_update is what re-dates rows.
do $$ begin
	perform set_config('session_replication_role', 'replica', true);
exception when insufficient_privilege then
	execute 'alter table public.datasets disable trigger datasets_before_update';
	execute 'alter table public.datasets disable trigger datasets_flagged';
	execute 'alter table public.datasets disable trigger datasets_flagged_notify';
	execute 'alter table public.datasets disable trigger datasets_publish';
end $$;
create temp table inferred (dataset uuid, origin text, routine text, params jsonb, verdict jsonb, at text) on commit drop;
SQL
	printf '%s\n' "\\copy inferred from '$WORK/entries.tsv'"
	cat <<'SQL'
delete from inferred where verdict->>'status' not in ('reproduced', 'equivalent', 'matched', 'differs', 'failed', 'unusable');

update public.datasets d set paver_params = jsonb_build_object(
		'routine', i.routine,
		'params', i.params,
		'origin', i.origin,
		'check', i.verdict,
		'at', i.at)
from inferred i
where d.id = i.dataset
	and i.origin <> 'admin'
	and i.verdict->>'status' in ('reproduced', 'equivalent', 'matched')
	and (d.paver_params is null or d.paver_params->>'origin' <> 'admin');

update public.datasets d set paver_params = null
from inferred i
where d.id = i.dataset
	and d.paver_params->>'origin' = 'inferred'
	and (i.verdict->>'status' = 'differs'
		or (i.verdict->>'status' in ('failed', 'unusable')
			and (d.paver_params->'check'->>'rules') is distinct from (i.verdict->>'rules')));

update public.datasets d set paver_params = jsonb_set(d.paver_params, '{check}',
		i.verdict || jsonb_strip_nulls(jsonb_build_object('paver', d.paver_params->'check'->'paver')))
from inferred i
where d.id = i.dataset
	and d.paver_params->>'origin' = 'admin';

select count(*) from public.datasets d join inferred i on i.dataset = d.id
	where d.paver_params->'check' = i.verdict and i.verdict->>'status' in ('reproduced', 'equivalent', 'matched');

do $$ begin
	perform set_config('session_replication_role', 'origin', true);
exception when insufficient_privilege then
	execute 'alter table public.datasets enable trigger datasets_before_update';
	execute 'alter table public.datasets enable trigger datasets_flagged';
	execute 'alter table public.datasets enable trigger datasets_flagged_notify';
	execute 'alter table public.datasets enable trigger datasets_publish';
end $$;

commit;
SQL
} | target -At >"$WORK/written"

step "Recorded validated parameters for $(cat "$WORK/written") of $(lines "$WORK/entries.tsv") datasets ($(lines "$DIR/params.jsonl") manifest entries)."

# Per routine, and every dataset this run could not reproduce.
jq -s -r '
	group_by(.routine) | map({
		routine: .[0].routine,
		counts: (group_by(.check.status) | map({key: .[0].check.status, value: length}) | from_entries)})
	| .[] | "\(.routine): reproduced \(.counts.reproduced // 0), equivalent \(.counts.equivalent // 0), matched \(.counts.matched // 0), differs \(.counts.differs // 0), failed \(.counts.failed // 0) (recoverable: run the step again), unusable \(.counts.unusable // 0), unchecked \(.counts.unchecked // 0)"' \
	"$WORK/entries"
jq -r 'select(.check.status == "differs" or .check.status == "failed" or .check.status == "unusable")
	| "         \(.check.status) \(.routine) \(.dataset) \(.check.note // "")"' "$WORK/entries"

if [ "$RUNNER" = fly ]; then
	migrate-fly push-manifests params
fi
