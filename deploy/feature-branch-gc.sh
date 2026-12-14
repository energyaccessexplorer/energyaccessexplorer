#!/usr/bin/env bash
set -euo pipefail

: "${CLOUDFLARE_API_TOKEN:?CLOUDFLARE_API_TOKEN is required}"
: "${FLY_API_TOKEN:?FLY_API_TOKEN is required}"

# Feature branches live beside staging, so its environment file names the
# account, the Fly org and the preview policy. Never production. The path is
# the caller's: under nix run this script lives in the store.
environment_file=${EAE_FEATURE_BRANCH_SOURCE:-environments/staging.json}
[ -f "$environment_file" ] || { echo "no $environment_file" >&2; exit 1; }

CLOUDFLARE_ACCOUNT_ID=${CLOUDFLARE_ACCOUNT_ID:-$(jq -er '.cloudflare.account_id' "$environment_file")}
FLY_ORG=$(jq -er '.workers.fly.org' "$environment_file")
max_age_days=${EAE_GC_MAX_AGE_DAYS:-7}
max_previews=${EAE_GC_MAX_PREVIEWS:-10}
export CLOUDFLARE_ACCOUNT_ID

# A plain file at this path suppresses flyctl's request logs, which can hold secrets.
export FLY_CONFIG_DIR
FLY_CONFIG_DIR=$(mktemp -d "${TMPDIR:-/tmp}/eae-feature-branch-gc.XXXXXX")
trap 'rm -rf "$FLY_CONFIG_DIR"' EXIT
: > "$FLY_CONFIG_DIR/logs"

declare -A fly_apps=()
declare -A delete_reasons=()
targets=()
unexpired=()

die() {
  printf 'eae-feature-branch-gc: %s\n' "$*" >&2
  exit 1
}

queue_delete() {
  local ticket=$1 reason=$2
  [[ $ticket =~ ^eae-[0-9]+$ ]] || return 0
  [[ ${delete_reasons[$ticket]+present} ]] && return 0
  delete_reasons[$ticket]=$reason
  targets+=("$ticket")
}

# A list that cannot be read is never an empty one: every ticket's Worker would
# read as one whose Fly app is gone, and be deleted.
apps=$(flyctl apps list --org "$FLY_ORG" --json) ||
  die "Fly API: could not list the apps of the org ${FLY_ORG}"
jq -e 'type == "array"' <<<"$apps" >/dev/null ||
  die "Fly API: the apps of the org ${FLY_ORG} are not a list"
app_names=$(jq -r '.[] | (.Name // .name // empty)' <<<"$apps")
while IFS= read -r app; do
  [[ $app =~ ^eae-[0-9]+-workers$ ]] || continue
  ticket=${app%-workers}
  fly_apps[$ticket]=$app

  machines=$(flyctl machines list --app "$app" --json) ||
    die "Fly API: could not list the Machines of ${app}"
  jq -e 'type == "array"' <<<"$machines" >/dev/null ||
    die "Fly API: the Machines of ${app} are not a list"
  updated=$(jq -r '
    [.[]?.config.env.EAE_FEATURE_BRANCH_UPDATED // empty
      | tostring | select(test("^[0-9]+$")) | tonumber]
    | if length == 0 then 0 else max end
  ' <<<"$machines")

  cutoff=$(($(date +%s) - max_age_days * 24 * 60 * 60))
  if ((updated == 0 || updated < cutoff)); then
    queue_delete "$ticket" "expired"
  else
    unexpired+=("$updated $ticket")
  fi
done <<<"$app_names"

if ((${#unexpired[@]} > max_previews)); then
  while read -r _ ticket; do
    queue_delete "$ticket" "outside the ${max_previews} newest unexpired feature branches"
  done < <(printf '%s\n' "${unexpired[@]}" | sort -nr | tail -n +$((max_previews + 1)))
fi

scripts='[]'
page=1
pages=1
while ((page <= pages)); do
  status=$(curl --silent --show-error -o "$FLY_CONFIG_DIR/cloudflare.body" -w '%{http_code}' \
    --header @<(printf 'Authorization: Bearer %s\n' "$CLOUDFLARE_API_TOKEN") \
    "https://api.cloudflare.com/client/v4/accounts/$CLOUDFLARE_ACCOUNT_ID/workers/scripts?page=$page&per_page=100") ||
    status=000
  if [[ $status != 2?? ]] ||
    ! jq -e '.success == true' "$FLY_CONFIG_DIR/cloudflare.body" >/dev/null 2>&1; then
    die "Cloudflare API GET /accounts/$CLOUDFLARE_ACCOUNT_ID/workers/scripts: HTTP $status $(jq -r '.errors // [] | map("\(.code) \(.message)") | join("; ")' "$FLY_CONFIG_DIR/cloudflare.body" 2>/dev/null)"
  fi
  result=$(jq -c .result "$FLY_CONFIG_DIR/cloudflare.body")
  scripts=$(jq -c --argjson result "$result" '. + $result' <<<"$scripts")
  pages=$(jq -r '.result_info.total_pages // 1' "$FLY_CONFIG_DIR/cloudflare.body")
  [[ $pages =~ ^[0-9]+$ ]] ||
    die "Cloudflare API GET /accounts/$CLOUDFLARE_ACCOUNT_ID/workers/scripts: no page count"
  page=$((page + 1))
done
script_ids=$(jq -r '.[]?.id // empty' <<<"$scripts")
script_pattern='^(eae-[0-9]+)(-(common|login|website|tool|admin))?$'
while IFS= read -r script_id; do
  [[ $script_id =~ $script_pattern ]] || continue
  ticket=${BASH_REMATCH[1]}
  [[ ${fly_apps[$ticket]+present} ]] && continue
  queue_delete "$ticket" "Cloudflare Worker without a Fly app"
done <<<"$script_ids"

if (($# > 0)); then
  [[ $1 =~ ^eae-[0-9]+$ ]] || { echo 'ticket must be eae-N' >&2; exit 2; }
  if [[ ${delete_reasons[$1]+present} ]]; then
    targets=("$1")
  else
    targets=()
  fi
fi

for ticket in "${targets[@]}"; do
  printf '%s: %s\n' "$ticket" "${delete_reasons[$ticket]}" >&2
done
jq -nc '$ARGS.positional' --args -- "${targets[@]}"
