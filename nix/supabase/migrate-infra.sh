# migrate-infra — move EAE's legacy database and files onto a Supabase
# project, as often as needed until the project takes over: every step is
# rerun safely, and a rerun reloads what changed in legacy and resumes the files.
#
#   migrate-infra <target> <db|params|repave|originals|check|all|rollback|cutover>
#
#   db         the legacy database's data, checked table by table, with an
#              Auth account for every user (nix/supabase/load.sh)
#   params     the parameters every dataset's paver outputs were made with,
#              inferred by rerunning the routine until its output reproduces
#              the published one (nix/supabase/params.sh)
#   repave     the processed files, rasters rebuilt or re-encoded and the rest
#              copied into the project's Storage, and repointed
#              (nix/supabase/repave.sh)
#   originals  the unpaved originals -- source files and the file links in
#              the datasets' text -- copied into Storage and repointed, and
#              the files the apps name by path (REPAVE_ASSETS) under their keys
#   check      read only: every published raster's header against the layout
#              repave writes, listing the datasets still to repave; the stored
#              type of every file the datasets name; what is still outside the
#              buckets
#   all        db, params, repave, originals, check: a reload puts the legacy
#              endpoints back, and the manifests repoint them and restore the
#              parameters without redoing the work
#   rollback   point the datasets back at what they named before repave and
#              originals
#   cutover    record that the project no longer takes data from legacy, once
#              check passes; from then on every step but check refuses
#
# The project's schema, settings, buckets and reference data are the deploy's
# (nix run .#deploy -- <environment> supabase), which runs first. Files in an
# environment's external buckets stay where they are: repave never writes to
# them, and they need no keys.
#
# Targets and every value they set are the flake's migrate-targets, a JSON file
# named by MIGRATE_TARGETS: "defaults" and one object per target, each mapping
# variables to values. A variable already in the environment wins, so any of
# them can be overridden for one run, empty included. A target names its
# project by one of:
#
#   TARGET_ENVIRONMENT             an environments/<name>.json, whose project
#                                  supabase-project looks up by name with
#                                  SUPABASE_ACCESS_TOKEN; TARGET_DB_PASSWORD
#                                  comes from the environment. Its paver
#                                  buckets route the files, and its external
#                                  buckets are the files left in place
#   TARGET_PROJECT, TARGET_POOLER  a Supabase project ref and its pooler host:port;
#                                  TARGET_DB_PASSWORD and TARGET_SECRET_KEY
#                                  come from the environment
#   TARGET_KEYS_FILE               a keys.env written by run-supabase, with
#                                  TARGET_DB_URL given in the target
#
# and may set MIGRATE_CONFIRM (ask before writing, unless MIGRATE_YES=1) and
# LOAD_FIXUP_SQL (run on the target after db, with :base its URL).
# REPAVE_COUNTRY_BUCKETS, REPAVE_KEEP_PREFIXES and
# REPAVE_KEEP_PREFIXES_ENVIRONMENT (the environment whose external buckets are
# kept, staging's being production's) say what the environment file would. Paths
# are from the repo root, where this runs.

set -euo pipefail

die() {
	echo "migrate-infra: $*" >&2
	exit 1
}

: "${MIGRATE_TARGETS:?set by the flake to migrate-targets.json}"
targets=$(jq -r 'keys - ["defaults"] | join("|")' "$MIGRATE_TARGETS")

usage() {
	cat >&2 <<EOF
usage: migrate-infra <$targets> <db|params|repave|originals|check|all|rollback|cutover>

  db         copy the legacy database, with an Auth account for every user
  params     record the parameters each dataset's paver outputs were made with
  repave     move the processed files into the project's Storage
  originals  move the unpaved originals (source files, links in the text)
             and the files the apps name by path
  check      list what is not repaved, stored with the wrong type, or still
             outside the buckets (read only)
  all        db, params, repave, originals, check
  rollback   point the datasets back at what they named before
  cutover    stop taking data from legacy, once check passes
EOF
	exit 2
}

[ $# = 2 ] || usage
TARGET=$1 STEP=$2
case $STEP in db | params | repave | originals | check | all | rollback | cutover) ;; *) usage ;; esac
jq -e --arg t "$TARGET" 'has($t) and $t != "defaults"' "$MIGRATE_TARGETS" >/dev/null || usage

if [ "$TARGET" = local ] && { [ "$STEP" = db ] || [ "$STEP" = all ]; }; then
	die "local has no legacy source database; use staging or production for $STEP"
fi

export REPO=$PWD
[ -f "$REPO/database/scripts/dedupe-users.sql" ] || die "run from the EAE repo root"
export MIGRATE_TARGET=$TARGET

while IFS=$'\t' read -r name value; do
	[ -n "${!name+set}" ] || printf -v "$name" '%s' "$value"
	export "${name?}"
done < <(jq -r --arg t "$TARGET" '.defaults + .[$t] | to_entries[] | "\(.key)\t\(.value | tostring)"' "$MIGRATE_TARGETS")

# An environment file is a deployment input, not part of the committed tree, so
# what it decides about the buckets is read here rather than by the flake.
if [ -n "${TARGET_ENVIRONMENT:-}" ]; then
	target_file=$REPO/$TARGET_ENVIRONMENT
	[ -f "$target_file" ] ||
		die "$TARGET: no $TARGET_ENVIRONMENT (bash deploy/env-file.sh $TARGET renders it)"
	if [ -z "${REPAVE_COUNTRY_BUCKETS:-}" ]; then
		REPAVE_COUNTRY_BUCKETS=$(jq -r '[.workers.paver_buckets[]
			| select(.geography)
			| "\(.geography)=\(.bucket)"] | join(",")' "$target_file") ||
			die "$TARGET: could not read $TARGET_ENVIRONMENT's paver buckets"
	fi
	if [ -z "${REPAVE_KEEP_PREFIXES:-}" ]; then
		kept=${REPAVE_KEEP_PREFIXES_ENVIRONMENT:-}
		if [ -n "$kept" ]; then
			kept_file=$REPO/environments/$kept.json
			[ -f "$kept_file" ] ||
				die "$TARGET: no environments/$kept.json, whose external buckets are kept"
		else
			kept_file=$target_file
		fi
		REPAVE_KEEP_PREFIXES=$(jq -r '[(.workers.external_buckets // [])[]
			| . as $b
			| ($b.provider | sub("^s3\\."; "")) as $rest
			| ["https://\($b.bucket).\($b.provider)/", "https://\($b.provider)/\($b.bucket)/"]
			  + (if ($b | has("region")) and $rest != $b.provider then
				["https://\($b.bucket).s3.\($b.region).\($rest)/", "https://s3.\($b.region).\($rest)/\($b.bucket)/"]
			    else [] end)]
			| add // [] | join(",")' "$kept_file") ||
			die "$TARGET: could not read $(basename "$kept_file")'s external buckets"
	fi
	export REPAVE_COUNTRY_BUCKETS REPAVE_KEEP_PREFIXES
fi

if [ -n "${TARGET_ENVIRONMENT:-}" ] && [ -z "${TARGET_PROJECT:-}" ]; then
	project=$(supabase-project show "$REPO/$TARGET_ENVIRONMENT") ||
		die "$TARGET: no project for $TARGET_ENVIRONMENT (nix run .#deploy -- $TARGET supabase creates it)"
	export TARGET_PROJECT TARGET_POOLER
	TARGET_PROJECT=$(jq -r .ref <<<"$project")
	TARGET_POOLER=$(jq -er .pooler <<<"$project") || die "$TARGET: $TARGET_PROJECT reports no pooler yet"
	if [ -z "${TARGET_SECRET_KEY:-}" ]; then
		TARGET_SECRET_KEY=$(supabase-project secret-key "$TARGET_PROJECT") || die "$TARGET: no secret API key"
		export TARGET_SECRET_KEY
	fi
fi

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
	export TARGET_DB_URL=${TARGET_DB_URL:-postgresql://postgres.$TARGET_PROJECT@$TARGET_POOLER/postgres?sslmode=require}
	: "${TARGET_DB_PASSWORD:?the $TARGET database password}" "${TARGET_SECRET_KEY:?a secret API key of $TARGET}"
fi
export TARGET_DB_PASSWORD=${TARGET_DB_PASSWORD:-}

host=${TARGET_URL#*://}
export MIGRATE_DIR=${MIGRATE_DIR:-$REPO/$MIGRATE_DIR_ROOT/${host%%/*}}
[ -z "${MIGRATE_PAVER:-}" ] || export MIGRATE_PAVER=$REPO/${MIGRATE_PAVER#"$REPO"/}

target_sql() {
	PGPASSWORD=$TARGET_DB_PASSWORD psql "$TARGET_DB_URL" -X -q -At -v ON_ERROR_STOP=1 "$@"
}

# When the target was cut over, empty if not yet.
cutover_at=$(target_sql -c "select case when to_regclass('private.legacy_cutover') is null then 'missing'
	else coalesce((select at::text from private.legacy_cutover), '') end") ||
	die "$TARGET: cannot read the database"
case $cutover_at in
	missing) die "$TARGET: private.legacy_cutover is missing; apply the database migrations first" ;;
	"") ;;
	*)
		[ "$STEP" = check ] || die "$TARGET took over from legacy at $cutover_at; migrate-infra writes nothing there any more"
		echo "migrate-infra: $TARGET took over from legacy at $cutover_at" >&2
		;;
esac

if { [ -n "${MIGRATE_CONFIRM:-}" ] || [ "$STEP" = cutover ]; } && [ -z "${MIGRATE_YES:-}" ] && [ "$STEP" != check ]; then
	printf 'migrate-infra %s writes to %s (database %s).\nType "%s" to continue: ' \
		"$STEP" "$TARGET_URL" "${TARGET_DB_URL#*@}" "$TARGET" >&2
	answer=
	read -r answer || true
	[ "$answer" = "$TARGET" ] || die "stopped; nothing written"
fi


# The flake's paver, the build the workers image runs, from this checkout's
# paver/; Nix rebuilds it only when its sources change.
ensure_paver() {
	if [ -n "${MIGRATE_PAVER:-}" ]; then
		[ -x "$MIGRATE_PAVER" ] || die "no paver binary at $MIGRATE_PAVER"
		return
	fi
	heading "build paver"
	MIGRATE_PAVER=$(nix --extra-experimental-features 'nix-command flakes' build \
		"git+file://$REPO#paver" --no-link --print-out-paths)/bin/paver ||
		die "paver build failed"
	[ -x "$MIGRATE_PAVER" ] || die "paver build failed: no binary at $MIGRATE_PAVER"
	export MIGRATE_PAVER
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
		target_sql -v base="$TARGET_URL" -f "$REPO/$LOAD_FIXUP_SQL"
	fi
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

cutover() {
	files check || die "$TARGET: check must pass before cutover"
	heading cutover
	target_sql -c "insert into private.legacy_cutover default values"
	echo "migrate-infra: $TARGET no longer takes data from legacy"
}

case $STEP in
	db) db ;;
	params) params ;;
	repave | originals | check | rollback) files "$STEP" ;;
	all) db && params && files repave && files originals && files check ;;
	cutover) cutover ;;
esac
