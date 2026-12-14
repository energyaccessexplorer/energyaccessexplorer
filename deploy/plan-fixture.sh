#!/usr/bin/env bash
# Runs `deploy.sh --plan staging all` against stubbed APIs to prove the plan
# decides from what is live: with every Worker tagged as the tree computes and
# every recorded marker current, it must report nothing to do. Needs a
# checkout (git) and environments/staging.json, no tokens.
#
#   bash deploy/plan-fixture.sh

set -uo pipefail
cd "$(dirname -- "${BASH_SOURCE[0]}")/.." || exit 2

env_file=environments/staging.json
if [ ! -f "$env_file" ]; then
  printf 'plan-fixture: no %s; render it with deploy/env-file.sh staging\n' "$env_file" >&2
  exit 2
fi
git rev-parse --git-dir >/dev/null 2>&1 || {
  printf 'plan-fixture: run this from a checkout, not a source tree\n' >&2
  exit 2
}

work=$(mktemp -d ./.plan-fixture.XXXXXX) || exit 1
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin"

state="$work/state.json"
ref=$(sha256sum <<<'fixture' | cut -c1-20)
export FIXTURE_STATE="$state" FIXTURE_REF="$ref" FIXTURE_ENV="$env_file"

# curl, answering from $FIXTURE_STATE. Every URL is the last argument, and the
# only flags a deploy's reads use are -o, -w and -X.
cat >"$work/bin/curl" <<'STUB'
#!/usr/bin/env bash
set -uo pipefail

out="" format=""
while [ "$#" -gt 1 ]; do
  case $1 in
    -o | -w) [ "$1" = -o ] && out=$2 || format=$2
      shift 2
      ;;
    *) shift ;;
  esac
done
url=$1

env_file=${FIXTURE_ENV}
state=$FIXTURE_STATE
field() { jq -r "$1" "$env_file"; }
marker() { jq -c --arg a "$1" '.markers[$a] // {}' "$state"; }

# The OpenAPI description PostgREST serves, as api-docs.jq publishes it.
rest_root='{"swagger":"2.0","info":{"title":"fixture","description":"fixture","version":"1"},
  "host":"fixture","schemes":["http"],"basePath":"/",
  "paths":{"/":{},"/rpc/rls_auto_enable":{},"/countries":{"get":{}}}}'

body='{}'
status=200
case $url in
  */workers/scripts\?page=*)
    body=$(jq -c '{success: true, result_info: {total_pages: 1},
      result: [.workers | keys[] | {id: .}]}' "$state")
    ;;
  */workers/scripts/*/deployments)
    body='{"success":true,"result":{"deployments":[{"created_on":"2026-01-01T00:00:00Z","versions":[{"percentage":100,"version_id":"v1"}]}]}}'
    ;;
  */workers/scripts/*/versions/*)
    name=$(printf '%s' "${url#*/workers/scripts/}" | cut -d/ -f1)
    body=$(jq -c --arg n "$name" '{success: true,
      result: {annotations: {"workers/tag": (.workers[$n] // "untagged")}}}' "$state")
    ;;
  */workers/subdomain)
    body=$(jq -cn --arg s "$(jq -r '.subdomain // ""' "$state")" \
      --arg declared "$(field .cloudflare.workers_subdomain)" \
      '{success: true, result: {subdomain: (if $s == "" then $declared else $s end)}}')
    ;;
  */organizations/*/projects\?search=*)
    body=$(jq -cn --arg n "$(field .supabase.name)" --arg ref "$FIXTURE_REF" \
      '{projects: [{name: $n, ref: $ref}]}')
    ;;
  */config/database/pooler)
    body='[{"database_type":"PRIMARY","db_host":"pooler.fixture","db_port":5432}]'
    ;;
  */api-keys*)
    body='[{"name":"anon","api_key":"fixture-anon"},{"type":"secret","api_key":"fixture-secret"}]'
    ;;
  */config/storage)
    body=$(jq -cn --argjson limit "$(field .supabase.storage.file_size_limit)" '{fileSizeLimit: $limit}')
    ;;
  */postgrest)
    body=$(jq -cn --argjson rows "$(field .supabase.api.max_rows)" \
      --arg schemas "$(jq -r '.supabase.api.schemas | join(",")' "$env_file")" \
      '{max_rows: $rows, db_schema: $schemas}')
    ;;
  */config/auth)
    body=$(jq -c '{site_url: .auth.site_url,
      uri_allow_list: ((.auth.redirect_urls + [.origin + "/**"]) | unique | join(","))}' "$env_file")
    ;;
  */database/migrations)
    body=$(git ls-tree -r --name-only HEAD:database |
      sed -n 's|^supabase/migrations/\([0-9][0-9]*\)_.*\.sql$|{"version":"\1"}|p' |
      paste -sd, - | sed 's/^/[/;s/$/]/')
    ;;
  */storage/v1/object/authenticated/docs/deploy-state/*)
    body=$(marker "$(basename "${url%.json}")")
    ;;
  */storage/v1/object/authenticated/docs/rest-api.json)
    body=$(jq --arg host "${FIXTURE_REF}.supabase.co" --arg scheme https \
      -f deploy/api-docs.jq <<<"$rest_root")
    body=$body$'\n'
    ;;
  */rest/v1/)
    body=$rest_root
    ;;
  */storage/v1/bucket)
    body=$(jq -c '[.supabase.buckets[] | {id: .name, public}]' "$env_file")
    ;;
  */v1/projects/*)
    body=$(jq -c --arg ref "$FIXTURE_REF" \
      '{ref: $ref, region: .supabase.region, status: "ACTIVE_HEALTHY"}' "$env_file")
    ;;
  */v1/apps/*/machines)
    body=$(jq -c '.machines // []' "$state")
    ;;
  */v1/apps/*)
    jq -e '.app_exists // false' "$state" >/dev/null || status=404
    body='{}'
    ;;
  *)
    printf 'plan-fixture: no answer for %s\n' "$url" >&2
    exit 1
    ;;
esac

if [ -n "$out" ]; then
  printf '%s' "$body" >"$out"
else
  printf '%s' "$body"
fi
if [ -n "$format" ]; then
  case $format in
    *'\n'*) printf '\n' ;;
  esac
  printf '%s' "${format//\\n/}" | sed 's/%{http_code}/'"$status"'/'
fi
STUB
chmod +x "$work/bin/curl"

run_plan() {
  CLOUDFLARE_API_TOKEN=fixture SUPABASE_ACCESS_TOKEN=fixture FLY_API_TOKEN=fixture \
    PATH="$work/bin:$PATH" bash deploy/deploy.sh --plan staging all
}

# Run one: every Worker carries a tag this tree does not build and nothing is
# recorded, so every requested app needs deploying.
name=$(jq -r .cloudflare.name "$env_file")
jq -cn --arg name "$name" '{
  app_exists: true,
  workers: (["router", "common", "login", "website", "tool", "admin"]
    | map({(if . == "router" then $name else "\($name)-\(.)" end): "stale"}) | add),
  machines: [{region: "x", config: {guest: {cpu_kind: "shared", cpus: 1, memory_mb: 1024},
    env: {EAE_INPUTS: "stale"}}}],
  subdomain: "stale",
  markers: {}}' >"$state"

first=$(run_plan 2>"$work/first.log")
code=$?
if [ "$code" -ne 0 ]; then
  printf 'plan-fixture: the first plan failed (%s)\n' "$code" >&2
  cat "$work/first.log" >&2
  exit 1
fi
printf '%s\n' "$first" | jq -e '.deploy | length == 10' >/dev/null || {
  printf 'plan-fixture: a first deploy planned %s of 10 apps\n' "$(jq -r '.deploy | length' <<<"$first")" >&2
  printf '%s\n' "$first" >&2
  cat "$work/first.log" >&2
  exit 1
}

# What the plan computed, read back from the reasons it gave.
tags=$(
  sed -n 's/^eae-deploy: plan: \([a-z]*\): .*this tree builds \([0-9a-f]\{16\}\)$/\1 \2/p' "$work/first.log"
)
[ "$(wc -l <<<"$tags" | tr -d ' ')" -eq 7 ] || {
  printf 'plan-fixture: could not read the computed tags back:\n%s\n' "$tags" >&2
  cat "$work/first.log" >&2
  exit 1
}
seeds=$(sed -n 's/^eae-deploy: plan: supabase: seeds differ from the last deploy (\([0-9a-f]\{16\}\)).*/\1/p' "$work/first.log")
templates=$(sed -n 's/^eae-deploy: plan: auth: email templates differ from the last deploy (\([0-9a-f]\{16\}\)).*/\1/p' "$work/first.log")
secrets=$(sed -n 's/^eae-deploy: plan: workers: .*secrets differ from the last deploy (\([0-9a-f]\{16\}\)).*/\1/p' "$work/first.log")
[ -n "$seeds$templates$secrets" ] && [ -n "$seeds" ] && [ -n "$templates" ] && [ -n "$secrets" ] || {
  printf 'plan-fixture: could not read the recorded hashes back:\n%s\n' "$(cat "$work/first.log")" >&2
  exit 1
}

# Run two: the same state a deploy would leave behind.
jq -n --arg name "$name" --argjson entries "$(printf '%s\n' "$tags" | jq -Rsc '
    split("\n") | map(select(length > 0) | split(" ") | {app: .[0], tag: .[1]})')" \
  --arg seeds "$seeds" --arg templates "$templates" --arg secrets "$secrets" '
  ($entries | map(select(.app == "workers")) | first.tag) as $workers
  | {
    app_exists: true,
    workers: ($entries | map(select(.app != "workers")) | map({
      (if .app == "router" then $name else "\($name)-\(.app)" end): .tag}) | add),
    machines: [{region: "x",
      config: {guest: {cpu_kind: "shared", cpus: 1, memory_mb: 1024}, env: {EAE_INPUTS: $workers}}}],
    markers: {supabase: {seeds: $seeds}, auth: {templates: $templates},
      workers: {tag: $workers, secrets: $secrets}}}' >"$state"
# The stub's Machine must match the environment's declared region and size.
jq --slurpfile env "$env_file" '
  .machines[0].region = $env[0].workers.fly.region
  | .machines[0].config.guest = (
      ($env[0].workers.fly.vm_size | capture("^(?<kind>shared|performance)(-cpu)?-(?<cpus>[0-9]+)x$")) as $vm
      | {cpu_kind: $vm.kind, cpus: ($vm.cpus | tonumber),
         memory_mb: ($env[0].workers.fly.memory
           | ascii_downcase | capture("^(?<n>[0-9]+)(?<u>gb|mb)$")
           | (.n | tonumber) * (if .u == "gb" then 1024 else 1 end))})' "$state" >"$state.next"
mv "$state.next" "$state"

second=$(run_plan 2>"$work/second.log")
code=$?
if [ "$code" -ne 0 ]; then
  printf 'plan-fixture: the second plan failed (%s)\n' "$code" >&2
  cat "$work/second.log" >&2
  exit 1
fi
if [ "$(jq -c '.deploy' <<<"$second")" != '[]' ]; then
  printf 'plan-fixture: a repeat of the same tree still plans %s\n' "$(jq -c . <<<"$second")" >&2
  cat "$work/second.log" >&2
  exit 1
fi
grep -c 'eae-deploy: plan: .*: up to date' "$work/second.log" | grep -qx 10 || {
  printf 'plan-fixture: the second plan did not leave all ten apps up to date:\n' >&2
  cat "$work/second.log" >&2
  exit 1
}

printf 'plan-fixture: first plan %s, second plan %s\n' \
  "$(jq -c '.deploy' <<<"$first")" "$(jq -c '.deploy' <<<"$second")"
