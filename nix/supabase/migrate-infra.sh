# migrate-infra — move EAE's database and files onto a Supabase project.
#
#   migrate-infra <target> <config|db|params|repave|originals|docs|check|all|rollback>
#
#   config     the project's API settings: row limit and exposed schemas
#              (nix/supabase/config.sh); needs SUPABASE_ACCESS_TOKEN
#   db         the legacy database's data, checked table by table, with an
#              Auth account for every user (nix/supabase/load.sh), and the
#              reference data in database/supabase/seeds/
#   params     the parameters every dataset's paver outputs were made with,
#              inferred by rerunning the routine until its output reproduces
#              the published one (nix/supabase/params.sh)
#   repave     the processed files, rasters rebuilt or re-encoded and the rest
#              copied into the project's Storage, and repointed
#              (nix/supabase/repave.sh)
#   originals  the unpaved originals -- source files and the file links in
#              the datasets' text -- copied into Storage and repointed, and
#              the files the apps name by path (REPAVE_ASSETS) under their keys
#   docs       the REST API's OpenAPI description, published to the public
#              docs bucket for hosted readers (nix/supabase/api-docs.sh)
#   all        config (on a hosted project), db, params, repave, originals,
#              docs: a reload puts the legacy endpoints back, and the
#              manifests repoint them and restore the parameters without
#              redoing the work
#   check      read only: every published raster's header against the layout
#              repave writes, listing the datasets still to repave; the stored
#              type of every file the datasets name; what is still outside the
#              buckets
#   rollback   point the datasets back at what they named before repave and
#              originals
#
# Targets and every value they set are the flake's migrate-targets, a JSON file
# named by MIGRATE_TARGETS: "defaults" and one object per target, each mapping
# variables to values. A variable already in the environment wins, so any of
# them can be overridden for one run, empty included. A target names its
# project by one of:
#
#   TARGET_PROJECT, TARGET_POOLER  a Supabase project ref and its pooler host;
#                                  TARGET_DB_PASSWORD and TARGET_SECRET_KEY
#                                  come from the environment
#   TARGET_KEYS_FILE               a keys.env written by run-supabase, with
#                                  TARGET_DB_URL given in the target
#
# and may set MIGRATE_CONFIRM (ask before writing, unless MIGRATE_YES=1) and
# LOAD_FIXUP_SQL (run on the target after db, with :base its URL). Paths are
# from the repo root, where this runs.

set -euo pipefail

die() {
	echo "migrate-infra: $*" >&2
	exit 1
}

: "${MIGRATE_TARGETS:?set by the flake to migrate-targets.json}"
targets=$(jq -r 'keys - ["defaults"] | join("|")' "$MIGRATE_TARGETS")

usage() {
	cat >&2 <<EOF
usage: migrate-infra <$targets> <config|db|params|repave|originals|docs|check|all|rollback>

  config     set the project's API settings
  db         copy the legacy database, with an Auth account for every user
  params     record the parameters each dataset's paver outputs were made with
  repave     move the processed files into the project's Storage
  originals  move the unpaved originals (source files, links in the text)
             and the files the apps name by path
  docs       publish the REST API's description for Swagger UI and Redoc
  check      list what is not repaved, stored with the wrong type, or still
             outside the buckets (read only)
  all        config (on a hosted project), db, params, repave, originals, docs
  rollback   point the datasets back at what they named before
EOF
	exit 2
}

[ $# = 2 ] || usage
TARGET=$1 STEP=$2
case $STEP in config | db | params | repave | originals | docs | check | all | rollback) ;; *) usage ;; esac
jq -e --arg t "$TARGET" 'has($t) and $t != "defaults"' "$MIGRATE_TARGETS" >/dev/null || usage

export REPO=$PWD
[ -f "$REPO/database/scripts/dedupe-users.sql" ] || die "run from the EAE repo root"
export MIGRATE_TARGET=$TARGET

while IFS=$'\t' read -r name value; do
	[ -n "${!name+set}" ] || printf -v "$name" '%s' "$value"
	export "${name?}"
done < <(jq -r --arg t "$TARGET" '.defaults + .[$t] | to_entries[] | "\(.key)\t\(.value | tostring)"' "$MIGRATE_TARGETS")

if [ -n "${TARGET_KEYS_FILE:-}" ]; then
	keys=$REPO/$TARGET_KEYS_FILE
	[ -f "$keys" ] || die "run-supabase first ($keys missing)"
	key() { sed -n "s/^$1=//p" "$keys"; }
	export TARGET_URL=${TARGET_URL:-$(key SUPABASE_URL)}
	export TARGET_SECRET_KEY=${TARGET_SECRET_KEY:-$(key SUPABASE_SERVICE_ROLE_KEY)}
	: "${TARGET_DB_URL:?$TARGET names TARGET_KEYS_FILE without TARGET_DB_URL}"
else
	: "${TARGET_PROJECT:?$TARGET names neither TARGET_PROJECT nor TARGET_KEYS_FILE}" "${TARGET_POOLER:?}"
	export TARGET_URL=${TARGET_URL:-https://$TARGET_PROJECT.supabase.co}
	export TARGET_DB_URL=${TARGET_DB_URL:-postgresql://postgres.$TARGET_PROJECT@$TARGET_POOLER:5432/postgres?sslmode=require}
	: "${TARGET_DB_PASSWORD:?the $TARGET database password}" "${TARGET_SECRET_KEY:?a secret API key of $TARGET}"
fi
export TARGET_DB_PASSWORD=${TARGET_DB_PASSWORD:-}

host=${TARGET_URL#*://}
export MIGRATE_DIR=${MIGRATE_DIR:-$REPO/$MIGRATE_DIR_ROOT/${host%%/*}}
export MIGRATE_PAVER=$REPO/${MIGRATE_PAVER#"$REPO"/}
export REPAVE_BUCKETS_FILE=$REPO/${REPAVE_BUCKETS_FILE#"$REPO"/}

if [ -n "${MIGRATE_CONFIRM:-}" ] && [ -z "${MIGRATE_YES:-}" ] && [ "$STEP" != check ]; then
	printf 'migrate-infra %s writes to %s (database %s).\nType "%s" to continue: ' \
		"$STEP" "$TARGET_URL" "${TARGET_DB_URL#*@}" "$TARGET" >&2
	answer=
	read -r answer || true
	[ "$answer" = "$TARGET" ] || die "stopped; nothing written"
fi


ensure_paver() {
	[ -x "$MIGRATE_PAVER" ] && [ -z "$(find "$REPO/paver" -maxdepth 1 \( -name '*.go' -o -name '*.sql' \) -newer "$MIGRATE_PAVER" -print -quit)" ] && return

	heading "build paver"
	if command -v make >/dev/null && command -v go >/dev/null; then
		make -C "$REPO/paver" build || true
	else
		nix --extra-experimental-features 'nix-command flakes' develop "$REPO" --command make -C "$REPO/paver" build || true
	fi

	[ -x "$MIGRATE_PAVER" ] || die "paver build failed: no binary at $MIGRATE_PAVER"
	[ -z "$(find "$REPO/paver" -maxdepth 1 \( -name '*.go' -o -name '*.sql' \) -newer "$MIGRATE_PAVER" -print -quit)" ] ||
		die "paver is older than its sources after make -C paver build"
}

heading() {
	printf '\n== migrate-infra %s %s\n' "$TARGET" "$1"
}

# Each step returns its first failure: `all` chains them with &&, where set -e
# does not stop a function.
db() {
	heading db
	supabase-load || return
	if [ -n "${LOAD_FIXUP_SQL:-}" ]; then
		PGPASSWORD=$TARGET_DB_PASSWORD psql "$TARGET_DB_URL" -X -q -v ON_ERROR_STOP=1 \
			-v base="$TARGET_URL" -f "$REPO/$LOAD_FIXUP_SQL"
	fi
	heading seed
	PGPASSWORD=$TARGET_DB_PASSWORD psql "$TARGET_DB_URL" -X -q -v ON_ERROR_STOP=1 \
		-f "$REPO/database/supabase/seeds/countries.sql"
}

files() {
	heading "$1"
	case $1 in repave | originals) ensure_paver ;; esac
	supabase-repave "$1"
}

params() {
	heading params
	ensure_paver
	supabase-params
}

config() {
	heading config
	supabase-config
}

docs() {
	heading docs
	supabase-api-docs
}

case $STEP in
	config) config ;;
	docs) docs ;;
	db) db ;;
	params) params ;;
	repave | originals | check | rollback) files "$STEP" ;;
	all) { [ -z "${TARGET_PROJECT:-}" ] || config; } && db && params && files repave && files originals && docs ;;
esac
