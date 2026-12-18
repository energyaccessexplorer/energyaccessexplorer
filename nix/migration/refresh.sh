# shellcheck shell=bash
# refresh — bring an environment's Supabase project up to date with the
# legacy database and its files, then verify it: migrate-data refresh (or any
# step named), with the secrets read from pass when they are not in the
# environment. Writes the repave report afterwards.
#
#   refresh [--yes] [environment] [step]
#
# Runs in the repo root. The migration data (manifests, repoints, reports)
# lives in the main checkout's data/repave/<ref>.supabase.co; MIGRATE_DIR
# overrides it.

die() {
	echo "refresh: $*" >&2
	exit 1
}

usage() {
	cat >&2 <<'EOF'
usage: refresh [--yes] [environment] [step]

  environment  production unless named
  step         refresh unless named (db, repave, originals, check, params,
               refresh, all, rollback, cutover)
  --yes        answer migrate-data's confirmation for a protected target

Secrets come from the environment when set, otherwise from pass on this
machine.
EOF
	exit 2
}

YES=""
ARGV=()
for arg in "$@"; do
	case $arg in
		--yes) YES=1 ;;
		-h | --help) usage ;;
		-*) usage ;;
		*) ARGV+=("$arg") ;;
	esac
done
[ "${#ARGV[@]}" -le 2 ] || usage
ENV_NAME=${ARGV[0]:-production}
STEP=${ARGV[1]:-refresh}
ENV_FILE=environments/$ENV_NAME.json
[ -f "$ENV_FILE" ] || die "no $ENV_FILE (run in the repo root)"
[ -f database/scripts/schema-guard.sh ] || die "run in the repo root"

# An entry from pass. Both the host's pass and the sandbox's pass-sandbox
# read the same store.
pass_get() {
	local entry=$1 value=
	if command -v pass >/dev/null 2>&1; then
		value=$(pass show "$entry" 2>/dev/null | head -n 1) || true
	fi
	if [ -z "$value" ] && command -v pass-sandbox >/dev/null 2>&1; then
		value=$(pass-sandbox show "$entry" 2>/dev/null | head -n 1) || true
	fi
	[ -n "$value" ] || return 1
	printf '%s' "$value"
}

ref=$(jq -r '.supabase.ref // empty' "$ENV_FILE")

# A token that can read the project; earlier ones may have expired. The
# variable wins, then the pass entries this machine has held tokens under.
if [ -z "${SUPABASE_ACCESS_TOKEN:-}" ]; then
	for entry in \
		eae/supabase.com/eae-production-token \
		eae/supabase.com/eae-deploy-setup \
		eae/supabase.com/eae-staging-token-full-prod; do
		token=$(pass_get "$entry") || continue
		if [ -n "$ref" ]; then
			code=$(curl -sS -o /dev/null -w '%{http_code}' \
				-H "Authorization: Bearer $token" \
				"https://api.supabase.com/v1/projects/$ref") || code=000
			[ "$code" = 200 ] || continue
		fi
		SUPABASE_ACCESS_TOKEN=$token
		break
	done
	[ -n "${SUPABASE_ACCESS_TOKEN:-}" ] || die "no Supabase access token: set SUPABASE_ACCESS_TOKEN, or put one in pass at eae/supabase.com/eae-production-token"
fi
export SUPABASE_ACCESS_TOKEN

if [ -z "${SUPABASE_DB_PASSWORD:-}" ]; then
	SUPABASE_DB_PASSWORD=$(pass_get "eae/supabase.com/eae-$ENV_NAME-db") ||
		die "no SUPABASE_DB_PASSWORD and pass has no eae/supabase.com/eae-$ENV_NAME-db"
fi
export SUPABASE_DB_PASSWORD
export TARGET_DB_PASSWORD=${TARGET_DB_PASSWORD:-$SUPABASE_DB_PASSWORD}

if [ -z "${FLY_API_TOKEN:-}" ]; then
	FLY_API_TOKEN=$(pass_get eae/fly.io/org-token) || FLY_API_TOKEN=
	export FLY_API_TOKEN
fi
[ -z "$YES" ] || export MIGRATE_YES=1

# Manifests, repoints and reports are shared across worktrees: they belong to
# the main checkout, not to this one.
if [ -z "${MIGRATE_DIR:-}" ] && [ -n "$ref" ]; then
	main=$(dirname "$(git rev-parse --path-format=absolute --git-common-dir)")
	[ ! -d "$main/data/repave/$ref.supabase.co" ] ||
		MIGRATE_DIR="$main/data/repave/$ref.supabase.co"
fi
export MIGRATE_DIR=${MIGRATE_DIR:-}

log=
if [ -n "$MIGRATE_DIR" ] && [ -d "$MIGRATE_DIR" ]; then
	stamp=$(date -u +%Y%m%dT%H%M%SZ)
	log="$MIGRATE_DIR/$STEP-$ENV_NAME-$stamp.log"
	mkdir -p "$MIGRATE_DIR"
fi

status=0
if [ -n "$log" ]; then
	migrate-data "$ENV_NAME" "$STEP" 2>&1 | tee "$log" || status=$?
else
	migrate-data "$ENV_NAME" "$STEP" || status=$?
fi

if [ -n "$MIGRATE_DIR" ] && [ -f "$MIGRATE_DIR/manifest.jsonl" ]; then
	python3 "$EAE_REPAVE_REPORT" "$MIGRATE_DIR" || true
fi
[ -z "$log" ] || printf '\nFull run log: %s\n' "$log"
exit "$status"
