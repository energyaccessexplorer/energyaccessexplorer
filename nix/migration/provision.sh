# provision — bring an environment up and, until it takes over from legacy,
# migrate the legacy data into it: the deploy, then migrate-data.
#
#   provision [--check | --deploy | --migrate] [--yes] <environment> [migrate step]
#
#   (none)     the deploy (every step), then migrate-data all
#   --check    read only: the deploy's drift, then migrate-data check
#   --deploy   the deploy only: what CI runs
#   --migrate  migrate-data only; [migrate step] picks one (default all)
#   --yes      answer migrate-data's confirmation for a protected target
#
# Every secret comes from the environment when set, as in CI, and otherwise
# from pass on this machine. Nothing is printed or written to disk. Runs in
# the repo root.

set -euo pipefail

die() {
	echo "provision: $*" >&2
	exit 1
}

usage() {
	cat >&2 <<'EOF'
usage: provision [--check | --deploy | --migrate] [--yes] <environment> [migrate step]

  (none)     the deploy, then migrate-data all
  --check    read only: the deploy's drift, then migrate-data check
  --deploy   the deploy only (what CI runs)
  --migrate  migrate-data only; [migrate step] picks one (default all)
  --yes      answer migrate-data's confirmation for a protected target

migrate steps: db, params, repave, originals, check, refresh (db, repave,
originals and check), all, rollback, cutover
EOF
	exit 2
}

MODE=all
YES=""
ARGV=()
for arg in "$@"; do
	case $arg in
		--check) MODE=check ;;
		--deploy) MODE=deploy ;;
		--migrate) MODE=migrate ;;
		--yes) YES=1 ;;
		-h | --help) usage ;;
		-*) usage ;;
		*) ARGV+=("$arg") ;;
	esac
done
[ "${#ARGV[@]}" -ge 1 ] && [ "${#ARGV[@]}" -le 2 ] || usage
ENV_NAME=${ARGV[0]}
STEP=${ARGV[1]:-all}
[ "$STEP" = all ] || [ "$MODE" = migrate ] || die "a migrate step needs --migrate"
ENV_FILE=environments/$ENV_NAME.json
[ -f "$ENV_FILE" ] || die "no $ENV_FILE (run in the repo root)"

# Variable, then its pass entry.
secrets=(
	SUPABASE_ACCESS_TOKEN eae/supabase.com/eae-deploy-setup
	SUPABASE_DB_PASSWORD "eae/supabase.com/eae-$ENV_NAME-db"
	FLY_API_TOKEN eae/fly.io/org-token
)
if [ "$MODE" != migrate ]; then
	secrets+=(
		CLOUDFLARE_API_TOKEN eae/dash.cloudflare.com/api-token
	)
	while read -r name; do
		var="PAVER_BUCKET_$(printf '%s' "$name" | tr '[:lower:]' '[:upper:]' | tr -c '[:alnum:]' '_')"
		secrets+=("${var}_KEY" "eae/s3/$name-key" "${var}_SECRET" "eae/s3/$name-secret")
	done < <(jq -r '.workers.external_buckets // [] | .[].name' "$ENV_FILE")
fi

set -- "${secrets[@]}"
while [ $# -gt 0 ]; do
	var=$1 entry=$2
	shift 2
	[ -z "${!var:-}" ] || { export "${var?}"; continue; }
	command -v pass >/dev/null || die "$var is not set, and there is no pass to read $entry from"
	value=$(pass show "$entry" 2>/dev/null | head -n 1) || true
	[ -n "$value" ] || die "$var is not set, and pass has no $entry"
	printf -v "$var" '%s' "$value"
	export "${var?}"
done
unset value
export TARGET_DB_PASSWORD=$SUPABASE_DB_PASSWORD
[ -z "$YES" ] || export MIGRATE_YES=1

heading() {
	printf '\n=== provision %s: %s\n' "$ENV_NAME" "$1"
}

# migrate-data's db step reads legacy through ssh.
legacy_reachable() {
	local host
	host=$(jq -r --arg t "$ENV_NAME" '(.defaults + .[$t]) | if (.SOURCE_DB_URL // "") == "" then .SOURCE_SSH else "" end' "$MIGRATE_TARGETS")
	[ -z "$host" ] || ssh -o BatchMode=yes -o ConnectTimeout=10 "$host" true ||
		die "cannot reach the legacy host $host over ssh (needed by migrate-data db)"
}

case $MODE in
	check)
		heading "deploy --check"
		status=0
		eae-deploy --check "$ENV_NAME" all || status=$?
		heading "migrate-data check"
		migrate-data "$ENV_NAME" check || status=$?
		exit "$status"
		;;
	deploy)
		heading deploy
		eae-deploy "$ENV_NAME" all
		;;
	migrate)
		case $STEP in all | db | refresh) legacy_reachable ;; esac
		heading "migrate-data $STEP"
		migrate-data "$ENV_NAME" "$STEP"
		;;
	all)
		legacy_reachable
		heading deploy
		eae-deploy "$ENV_NAME" all
		heading "migrate-data all"
		migrate-data "$ENV_NAME" all
		;;
esac
