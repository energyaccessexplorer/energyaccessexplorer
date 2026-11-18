# supabase-params — record the parameters each dataset's paver outputs were
# made with; the params step of migrate-infra.
#
#   supabase-params
#
# Every dataset that publishes paver outputs is listed (paver/params.sql) with
# the routine admin would pave it with, and `paver infer` reruns that routine
# for each candidate set of parameters the dialog could have sent, comparing
# what it produces with the published file until one reproduces it
# (paver/infer.go). The manifest REPAVE_DIR/params.jsonl holds the answer per
# dataset; one transaction then writes them: a dataset whose parameters were
# inferred gets them replaced, and one whose parameters an admin recorded keeps
# them -- only its check is updated. `session_replication_role = replica` keeps
# `updated` as it was: this is not an edit.
#
# The manifest is read to resume: a job whose inputs still have a settled entry
# is not run again, so a rerun after a database reload only writes the column
# back, and only what changed is checked again.
#
#   TARGET_DB_URL, TARGET_DB_PASSWORD, TARGET_URL, TARGET_SECRET_KEY
#                          as for supabase-load
#   REPAVE_DIR             manifests and scratch space (data/repave/<project host>)
#   PARAMS_JOBS            routines run at once (2)
#   PARAMS_ONLY            a country (or geography) id: only its datasets
#   PAVER                  the paver binary (paver/paver)

set -euo pipefail

: "${TARGET_DB_URL:?}" "${TARGET_URL:?}" "${TARGET_SECRET_KEY:?}"
TARGET_DB_PASSWORD=${TARGET_DB_PASSWORD:-}
REPO=${REPO:-$PWD}
JOBS=${PARAMS_JOBS:-2}
ONLY=${PARAMS_ONLY:-}
host=${TARGET_URL#*://}
DIR=${REPAVE_DIR:-$REPO/data/repave/${host%%/*}}
PAVER=${PAVER:-$REPO/paver/paver}

mkdir -p "$DIR/tmp"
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
	{ echo "public.datasets.paver_params is missing: apply the datasets_paver_params migration (db migration up)" >&2; exit 1; }

[ -x "$PAVER" ] || { echo "no paver binary at $PAVER: nix develop --command make -C paver build" >&2; exit 1; }
if [ -n "$(find "$REPO/paver" -maxdepth 1 \( -name '*.go' -o -name '*.sql' \) -newer "$PAVER")" ]; then
	echo "$PAVER is older than its sources: nix develop --command make -C paver build" >&2
	exit 1
fi

step "Listing datasets with paver outputs on $TARGET_URL..."
target -At -f "$REPO/paver/params.sql" |
	jq -c --arg only "$ONLY" 'select($only == "" or .root == $only or .geography == $only)' \
		>"$DIR/params-jobs.jsonl"
total=$(lines "$DIR/params-jobs.jsonl")
step "$total datasets to infer, $JOBS at a time (a resumed run reruns only what changed)."

if [ -s "$DIR/params-jobs.jsonl" ]; then
	repoints=()
	[ ! -s "$DIR/repoints.jsonl" ] || repoints=(-repoints "$DIR/repoints.jsonl")

	"$PAVER" infer -j "$JOBS" -tmpdir "$DIR/tmp" -list "$DIR/params-jobs.jsonl" \
		-manifest "$DIR/params.jsonl" "${repoints[@]}" 2>&1 |
		awk -v total="$total" '
			$1 ~ /^(reproduced|equivalent|differs|failed|unchecked)$/ { n++; printf "         [%d/%d] %s\n", n, total, $0; fflush(); next }
			{ print; fflush() }'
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
-- A record, not an edit: updated and updated_by stay as they were.
set local session_replication_role = replica;
create temp table inferred (dataset uuid, origin text, routine text, params jsonb, check jsonb, at text) on commit drop;
SQL
	printf '%s\n' "\\copy inferred from '$WORK/entries.tsv'"
	cat <<'SQL'
delete from inferred where check->>'status' not in ('reproduced', 'equivalent', 'differs');

update public.datasets d set paver_params = jsonb_build_object(
		'routine', i.routine,
		'params', i.params,
		'origin', i.origin,
		'check', i.check,
		'at', i.at)
from inferred i
where d.id = i.dataset
	and i.origin <> 'admin'
	and coalesce(d.paver_params->>'origin', 'admin') <> 'admin';

update public.datasets d set paver_params = jsonb_set(d.paver_params, '{check}', i.check)
from inferred i
where d.id = i.dataset
	and coalesce(d.paver_params->>'origin', 'admin') = 'admin';

select count(*) from public.datasets d join inferred i on i.dataset = d.id
	where d.paver_params->'check' = i.check;
SQL
} | target -At >"$WORK/written"

step "Recorded $(cat "$WORK/written") of $(lines "$WORK/entries.tsv") datasets ($(lines "$DIR/params.jsonl") manifest entries)."

# Per routine, and every dataset this run could not reproduce.
jq -s -r '
	group_by(.routine) | map({
		routine: .[0].routine,
		counts: (group_by(.check.status) | map({key: .[0].check.status, value: length}) | from_entries)})
	| .[] | "\(.routine): reproduced \(.counts.reproduced // 0), equivalent \(.counts.equivalent // 0), differs \(.counts.differs // 0), failed \(.counts.failed // 0), unchecked \(.counts.unchecked // 0)"' \
	"$WORK/entries"
jq -r 'select(.check.status == "differs" or .check.status == "failed")
	| "         \(.check.status) \(.routine) \(.dataset) \(.check.note // "")"' "$WORK/entries"
