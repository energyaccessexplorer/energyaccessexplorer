# migrate-infra — move EAE's database and files onto a Supabase project.
#
#   migrate-infra <local|staging|production> <db|params|repave|originals|all|rollback>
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
#              the datasets' text -- copied into Storage and repointed
#   all        db, params, repave, originals: a reload puts the legacy endpoints
#              back, and the manifests repoint them and restore the parameters
#              without redoing the work
#   rollback   point the datasets back at what they named before repave and
#              originals
#
# local is the stack run-supabase serves, reached through the dev-server at
# its SUPABASE_URL, and loads the local legacy copy (`eae`) with every
# account's password eae-local-dev. staging and production load production
# through eae-prod, need TARGET_DB_PASSWORD and TARGET_SECRET_KEY, and name
# their project unless TARGET_DB_URL or TARGET_URL say otherwise; production
# asks before it writes unless MIGRATE_YES=1. Files go to one bucket, except
# in production, where India's keep a bucket of their own
# (REPAVE_COUNTRY_BUCKETS). Run from the repo root.

set -euo pipefail

die() {
	echo "migrate-infra: $*" >&2
	exit 1
}

usage() {
	cat >&2 <<'EOF'
usage: migrate-infra <local|staging|production> <db|params|repave|originals|all|rollback>

  db         copy the legacy database, with an Auth account for every user
  params     record the parameters each dataset's paver outputs were made with
  repave     move the processed files into the project's Storage
  originals  move the unpaved originals (source files, links in the text)
  all        db, params, repave, originals
  rollback   point the datasets back at what they named before
EOF
	exit 2
}

[ $# = 2 ] || usage
TARGET=$1 STEP=$2
case $STEP in db | params | repave | originals | all | rollback) ;; *) usage ;; esac

export REPO=$PWD
[ -f "$REPO/database/scripts/dedupe-users.sql" ] || die "run from the EAE repo root"
export MIGRATE_TARGET=$TARGET

project() {
	export TARGET_URL=${TARGET_URL:-https://$1.supabase.co}
	export TARGET_DB_URL=${TARGET_DB_URL:-postgresql://postgres.$1@$2:5432/postgres?sslmode=require}
	: "${TARGET_DB_PASSWORD:?the $TARGET database password}" "${TARGET_SECRET_KEY:?a secret API key of $TARGET}"
	export TARGET_DB_PASSWORD TARGET_SECRET_KEY
}

case $TARGET in
	local)
		keys=$REPO/data/supabase/keys.env
		[ -f "$keys" ] || die "run-supabase first ($keys missing)"
		key() { sed -n "s/^$1=//p" "$keys"; }
		db_local=${DB_LOCAL:-localhost:5432}
		export TARGET_URL=${TARGET_URL:-$(key SUPABASE_URL)}
		export TARGET_SECRET_KEY=${TARGET_SECRET_KEY:-$(key SUPABASE_SERVICE_ROLE_KEY)}
		export TARGET_DB_URL=${TARGET_DB_URL:-postgresql://postgres@$db_local/${DB_NAME:-eae_supabase}}
		export SOURCE_DB_URL=${SOURCE_DB_URL:-postgresql://postgres@$db_local/eae}
		export EVERY_PASSWORD=${EVERY_PASSWORD-eae-local-dev}
		export SOURCE_NAME=${SOURCE_NAME:-the local eae}
		;;
	staging) project texrrclsprnkdcpgyxlm aws-0-eu-west-1.pooler.supabase.com ;;
	production)
		project fjuzeptiewrqfxunivnu aws-0-eu-central-1.pooler.supabase.com
		export REPAVE_COUNTRY_BUCKETS=${REPAVE_COUNTRY_BUCKETS-7d10f6b0-32b1-4803-b202-4c4325cc4d83=india}
		;;
	*) usage ;;
esac

if [ "$TARGET" = production ] && [ -z "${MIGRATE_YES:-}" ]; then
	printf 'migrate-infra %s writes to %s (database %s).\nType "production" to continue: ' \
		"$STEP" "$TARGET_URL" "${TARGET_DB_URL#*@}" >&2
	answer=
	read -r answer || true
	[ "$answer" = production ] || die "stopped; nothing written"
fi

heading() {
	printf '\n== migrate-infra %s %s\n' "$TARGET" "$1"
}

db() {
	heading db
	supabase-load
	if [ "$TARGET" = local ]; then
		PGPASSWORD=$TARGET_DB_PASSWORD psql "$TARGET_DB_URL" -X -q -v ON_ERROR_STOP=1 \
			-v base="$TARGET_URL" -f "$REPO/database/scripts/geotiff-endpoints-local.sql"
	fi
}

files() {
	heading "$1"
	supabase-repave "$1"
}

params() {
	heading params
	supabase-params
}

case $STEP in
	db) db ;;
	params) params ;;
	repave | originals | rollback) files "$STEP" ;;
	all) db && params && files repave && files originals ;;
esac
