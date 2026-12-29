# shellcheck shell=bash
#
# migrate-data — move EAE's legacy database and files onto a Supabase
# project, as often as needed until the project takes over: every step is
# rerun safely, and a rerun reloads what changed in legacy and resumes the files.
#
#   migrate-data <target> <db|params|repave|originals|check|refresh|all|rollback|cutover>
#
#   db         incrementally apply the legacy database's changes, preserve
#              repointed files and target-only Auth users, refuse unexplained
#              target edits unless LOAD_OVERWRITE_TARGET_EDITS=1, maintain
#              Auth accounts, and fail unless the project then holds the
#              legacy database exactly (nix/supabase/load.sh)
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
#              buckets. Rasters kept as published because their rebuild differed
#              and files stored without an extension are reported and pass
#   refresh    db, repave, originals and check: bring the project's database
#              and files up to date with legacy and verify them. Parameters
#              are not inferred (params does that); the ones already recorded
#              are used as they stand
#   all        db, params, repave, originals, check: db keeps active repoints
#              and paver parameters, and the manifests avoid redoing the work
#   rollback   point the datasets back at what they named before repave and
#              originals
#   cutover    record that the project no longer takes data from legacy, once
#              check passes and a comparison that writes nothing finds the
#              project still holds the legacy database exactly; from then on
#              every step but check refuses
#
# The project's schema, settings, buckets and reference data are the deploy's
# (nix run .#deploy -- <environment> supabase), which runs first. Every step
# but check refuses while the project lacks a migration committed here. Files
# in an environment's external buckets stay where they are: repave never
# writes to them, and they need no keys.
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
# REPAVE_COUNTRY_BUCKETS, REPAVE_KEEP_PREFIXES and REPAVE_KEEP_PREFIXES_FROM
# override what the environment file routes and keeps: the latter names the
# environment whose external buckets are kept, its own by default. Paths are
# from the repo root, where this runs.
#
# MIGRATE_RUNNER selects where paver runs. local (the default) builds and runs
# the flake's paver on this host. fly runs each paver invocation on a temporary
# Machine in a dedicated Fly app, REPAVE_FLY_APP (default
# <cloudflare.name>-repave), in the workers app's org and region (REPAVE_FLY_ORG,
# REPAVE_FLY_REGION), using the image that environment's workers app currently
# runs (REPAVE_FLY_WORKERS_APP). Inputs and the canonical manifests live in the
# project's private Storage bucket REPAVE_FLY_BUCKET (repave by default), under
# <step>/<run-id>/ and manifests/<file>.jsonl. The Storage key and
# PAVER_BUCKETS_JSON are Fly app secrets on the repave app, never on disk, in
# the machine's arguments or in the logs; the database password never leaves
# this host. REPAVE_FLY_VM_SIZE, REPAVE_FLY_MEMORY and REPAVE_JOBS size the
# Machine (REPAVE_JOBS and PARAMS_JOBS default to 8 under fly, and copies
# still run twice as many). Ctrl-C destroys the Machine; its periodic manifest
# uploads resume the run. Preview environments named eae-<number> are refused.

set -euo pipefail

die() {
	echo "migrate-data: $*" >&2
	exit 1
}

: "${MIGRATE_TARGETS:?set by the flake to migrate-targets.json}"
targets=$(jq -r 'keys - ["defaults"] | join("|")' "$MIGRATE_TARGETS")

usage() {
	cat >&2 <<EOF
usage: migrate-data <$targets> <db|params|repave|originals|check|refresh|all|rollback|cutover>

  db         sync legacy changes, preserving repoints and target-only users,
             and confirm the project then holds the legacy database exactly
  params     record the parameters each dataset's paver outputs were made with
  repave     move the processed files into the project's Storage
  originals  move the unpaved originals (source files, links in the text)
             and the files the apps name by path
  check      list what is not repaved, stored with the wrong type, or still
             outside the buckets (read only)
  refresh    db, repave, originals and check, without inferring parameters
  all        db, params, repave, originals, check
  rollback   point the datasets back at what they named before
  cutover    stop taking data from legacy, once check passes and the project
             still holds the legacy database exactly
EOF
	exit 2
}

[ $# = 2 ] || usage
TARGET=$1 STEP=$2
case $STEP in db | params | repave | originals | check | refresh | all | rollback | cutover) ;; *) usage ;; esac
jq -e --arg t "$TARGET" 'has($t) and $t != "defaults"' "$MIGRATE_TARGETS" >/dev/null || usage

if [ "$TARGET" = local ] && { [ "$STEP" = db ] || [ "$STEP" = refresh ] || [ "$STEP" = all ] || [ "$STEP" = cutover ]; }; then
	die "local has no legacy source database; use staging or production for $STEP"
fi

export REPO=$PWD
[ -f "$REPO/database/scripts/dedupe-users.sql" ] || die "run from the EAE repo root"
export MIGRATE_TARGET=$TARGET

MIGRATE_RUNNER=${MIGRATE_RUNNER:-$(jq -r --arg t "$TARGET" '.defaults + .[$t] | .MIGRATE_RUNNER // "local"' "$MIGRATE_TARGETS")}
case $MIGRATE_RUNNER in local | fly) ;; *) die "unknown MIGRATE_RUNNER: $MIGRATE_RUNNER (local or fly)" ;; esac
export MIGRATE_RUNNER

while IFS=$'\t' read -r name value; do
	# A Fly Machine is sized for 8 jobs at once unless the target says otherwise.
	case $name in REPAVE_JOBS | PARAMS_JOBS)
		[ "$MIGRATE_RUNNER" != fly ] ||
			[ "$(jq -r --arg t "$TARGET" --arg n "$name" '.[$t] | has($n)' "$MIGRATE_TARGETS")" = true ] ||
			value=8
		;;
	esac
	[ -n "${!name+set}" ] || printf -v "$name" '%s' "$value"
	export "${name?}"
done < <(jq -r --arg t "$TARGET" '.defaults + .[$t] | to_entries[] | "\(.key)\t\(.value | tostring)"' "$MIGRATE_TARGETS")

# An environment file is a deployment input, not part of the committed tree, so
# what it routes the files to and what it keeps outside the buckets is asked of
# deploy/env-query.sh here rather than of the flake.
if [ -n "${TARGET_ENVIRONMENT:-}" ]; then
	ENVIRONMENT=$(basename "$TARGET_ENVIRONMENT" .json)
	if [ -z "${REPAVE_COUNTRY_BUCKETS:-}" ]; then
		REPAVE_COUNTRY_BUCKETS=$(bash "$REPO/deploy/env-query.sh" "$ENVIRONMENT" paver-buckets)
	fi
	if [ -z "${REPAVE_KEEP_PREFIXES:-}" ]; then
		# Staging repaves into its own bucket, so the files production already
		# keeps outside Supabase are the ones that must stay put.
		REPAVE_KEEP_PREFIXES=$(bash "$REPO/deploy/env-query.sh" \
			"${REPAVE_KEEP_PREFIXES_FROM:-$ENVIRONMENT}" keep-prefixes)
	fi
	export REPAVE_COUNTRY_BUCKETS REPAVE_KEEP_PREFIXES
fi

if [ "$MIGRATE_RUNNER" = fly ]; then
	fly_env_name=
	fly_info=
	if [ -n "${TARGET_ENVIRONMENT:-}" ]; then
		fly_env_name=$(basename "$TARGET_ENVIRONMENT" .json)
		fly_info=$(bash "$REPO/deploy/env-query.sh" "$fly_env_name" repave-fly) ||
			die "$TARGET: cannot read the Fly settings from $TARGET_ENVIRONMENT"
		if [ -z "${REPAVE_FLY_APP:-}" ]; then
			REPAVE_FLY_APP="$(jq -r .name <<<"$fly_info")-repave"
		fi
		[ -n "${REPAVE_FLY_ORG:-}" ] || REPAVE_FLY_ORG=$(jq -r .org <<<"$fly_info")
		[ -n "${REPAVE_FLY_REGION:-}" ] || REPAVE_FLY_REGION=$(jq -r .region <<<"$fly_info")
		[ -n "${REPAVE_FLY_WORKERS_APP:-}" ] || REPAVE_FLY_WORKERS_APP=$(jq -r .workers_app <<<"$fly_info")
	fi
	if [ -n "$fly_env_name" ] && [[ $fly_env_name =~ ^eae-[0-9]+$ ]]; then
		die "refusing MIGRATE_RUNNER=fly for preview environment $fly_env_name"
	fi
	if [ -n "$fly_info" ] && [[ $(jq -r .name <<<"$fly_info") =~ ^eae-[0-9]+$ ]]; then
		die "refusing MIGRATE_RUNNER=fly for preview environment $TARGET_ENVIRONMENT"
	fi
	if [[ ${REPAVE_FLY_APP:-} =~ ^eae-[0-9]+$ ]] || [[ ${REPAVE_FLY_APP:-} =~ ^eae-[0-9]+- ]]; then
		die "refusing MIGRATE_RUNNER=fly for preview app ${REPAVE_FLY_APP}"
	fi
	[ -n "${REPAVE_FLY_APP:-}" ] || die "$TARGET: REPAVE_FLY_APP needs TARGET_ENVIRONMENT or an explicit value"
	[ -n "${REPAVE_FLY_ORG:-}" ] || die "$TARGET: REPAVE_FLY_ORG needs TARGET_ENVIRONMENT or an explicit value"
	[ -n "${REPAVE_FLY_REGION:-}" ] || die "$TARGET: REPAVE_FLY_REGION needs TARGET_ENVIRONMENT or an explicit value"
	[ -n "${REPAVE_FLY_WORKERS_APP:-}" ] || die "$TARGET: REPAVE_FLY_WORKERS_APP needs TARGET_ENVIRONMENT or an explicit value"
	export REPAVE_FLY_APP REPAVE_FLY_ORG REPAVE_FLY_REGION REPAVE_FLY_WORKERS_APP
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
	# Session mode (5432): the transaction pooler shares backends, so session
	# settings such as session_replication_role would not reach the next statement.
	export TARGET_DB_URL=${TARGET_DB_URL:-postgresql://postgres.$TARGET_PROJECT@${TARGET_POOLER%:*}:5432/postgres?sslmode=require}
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
		[ "$STEP" = check ] || die "$TARGET took over from legacy at $cutover_at; migrate-data writes nothing there any more"
		echo "migrate-data: $TARGET took over from legacy at $cutover_at" >&2
		;;
esac


# The flake's paver, the build the workers image runs, from this checkout's
# paver/; Nix rebuilds it only when its sources change.
ensure_paver() {
	if [ "$MIGRATE_RUNNER" = fly ]; then
		return
	fi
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
	printf '\n== migrate-data %s %s\n' "$TARGET" "$1"
}

if [ "$STEP" != check ]; then
	heading "schema guard"
	PGPASSWORD=$TARGET_DB_PASSWORD supabase-schema-guard "$TARGET_DB_URL"
fi

if { [ -n "${MIGRATE_CONFIRM:-}" ] || [ "$STEP" = cutover ]; } && [ -z "${MIGRATE_YES:-}" ] && [ "$STEP" != check ]; then
	printf 'migrate-data %s writes to %s (database %s).\nType "%s" to continue: ' \
		"$STEP" "$TARGET_URL" "${TARGET_DB_URL#*@}" "$TARGET" >&2
	answer=
	read -r answer || true
	[ "$answer" = "$TARGET" ] || die "stopped; nothing written"
fi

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
	heading "legacy comparison"
	LOAD_CHECK_ONLY=1 supabase-load ||
		die "$TARGET: the project must hold the legacy database exactly before cutover (run db)"
	heading cutover
	target_sql -c "insert into private.legacy_cutover default values"
	echo "migrate-data: $TARGET no longer takes data from legacy"
}

case $STEP in
	db) db ;;
	params) params ;;
	repave | originals | check | rollback) files "$STEP" ;;
	refresh) db && files repave && files originals && files check ;;
	all) db && params && files repave && files originals && files check ;;
	cutover) cutover ;;
esac
