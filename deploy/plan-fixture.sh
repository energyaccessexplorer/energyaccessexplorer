#!/usr/bin/env bash
# Runs `deploy.sh` against stubbed APIs to prove it decides from what is live:
# a `--plan` with every Worker tagged as the tree computes and every recorded
# marker current must report nothing to do, and a deploy of that state must
# find every app already carrying the tag the plan computed; a router whose live
# bindings differ from what a deploy writes must be planned and repaired; Fly
# secret digests read from GraphQL are compared with the recorded list; a read
# the service refuses must fail the plan instead of planning things as missing;
# and a per-app job must verify its own app, never through the router a later
# job deploys. Needs a checkout (git) and environments/staging.json, no tokens.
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

fail() {
  printf 'plan-fixture: %s\n' "$*" >&2
  exit 1
}

state="$work/state.json"
ref=$(sha256sum <<<'fixture' | cut -c1-20)
export FIXTURE_STATE="$state" FIXTURE_REF="$ref" FIXTURE_ENV="$env_file"
export FIXTURE_LOG="$work/urls.log"

# curl, answering from $FIXTURE_STATE and logging every URL it is asked for.
cat >"$work/bin/curl" <<'STUB'
#!/usr/bin/env bash
set -uo pipefail

out="" format="" url="" method="" data=""
while [ "$#" -gt 0 ]; do
  case $1 in
    -o) out=$2; shift 2 ;;
    -w) format=$2; shift 2 ;;
    -X) method=$2; shift 2 ;;
    --data-binary | --data | --data-raw)
      [ -n "$method" ] || method=POST
      if [ "$2" = @- ]; then data=$(cat); else data=$2; fi
      shift 2
      ;;
    http://* | https://*) url=$1; shift ;;
    *) shift ;;
  esac
done
printf '%s\n' "$url" >>"$FIXTURE_LOG"

env_file=${FIXTURE_ENV}
state=$FIXTURE_STATE
field() { jq -r "$1" "$env_file"; }
marker() { jq -c --arg a "$1" '.markers[$a] // {}' "$state"; }
origin=$(field .origin)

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
      result: {annotations: {"workers/tag": (.deployed[$n] // .workers[$n] // "untagged")}}}' \
      "$state")
    ;;
  */workers/scripts/*/settings)
    name=$(printf '%s' "${url#*/workers/scripts/}" | cut -d/ -f1)
    body=$(jq -c --arg n "$name" '{success: true,
      result: {bindings: (.settings[$n] // [])}}' "$state")
    ;;
  */workers/scripts/*/subdomain)
    body=$(jq -c --argjson enabled "$(field .cloudflare.workers_dev)" \
      '{success: true, result: {enabled: $enabled, previews_enabled: false}}' "$env_file")
    ;;
  */workers/domains)
    body='{"success": true, "result": []}'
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
  https://api.fly.io/graphql)
    app=$(jq -r '.variables.appName' <<<"$data")
    if jq -e '.app_exists == false' "$state" >/dev/null; then
      body='{"data":{"app":null}}'
    else
      body=$(jq -c --arg app "$app" \
        '{data: {app: {name: $app,
          secrets: ((.fly_secrets // []) | map({name: .Name, digest: .Digest}) | sort_by(.name))}}}' \
        "$state")
    fi
    ;;
  "$origin"/* | "$origin"/)
    body='{}'
    ;;
  */object/docs/deploy-state/*)
    if [ "$method" = POST ]; then
      app=$(basename "${url%.json}")
      jq -c --arg app "$app" --argjson recorded "$data" \
        '.markers = ((.markers // {}) + {($app): $recorded})' \
        "$state" >"$state.next" && mv "$state.next" "$state"
    fi
    body='{}'
    ;;
  *list-type=2*)
    body='<?xml version="1.0" encoding="UTF-8"?><ListBucketResult/>'
    ;;
  *)
    printf 'plan-fixture: no answer for %s\n' "$url" >&2
    exit 1
    ;;
esac

# A case that exercises a refused answer names the URL prefix it replaces.
override=$(jq -c --arg url "$url" '[.overrides // {} | to_entries[]
  | select(.key as $k | $url | contains($k)) | .value] | first // empty' "$state")
if [ -n "$override" ]; then
  status=$(jq -r '.status // 200' <<<"$override")
  body=$(jq -c '.body // {}' <<<"$override")
fi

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

cat >"$work/bin/wrangler" <<'STUB'
#!/usr/bin/env bash
set -uo pipefail
config="" tag=""
while [ "$#" -gt 0 ]; do
  case $1 in
    --config) config=$2; shift 2 ;;
    --tag) tag=$2; shift 2 ;;
    *) shift ;;
  esac
done
[ -n "$config" ] || exit 1
name=$(jq -r .name "$config")
# A deploy applies what the config binds, as Cloudflare then reports it.
jq --arg n "$name" --arg t "$tag" --argjson config "$(cat "$config")" '
  .deployed = ((.deployed // {}) + {($n): $t})
  | if $config.services then
      .settings = ((.settings // {}) + {($n): (
        ($config.services | map({name: .binding, type: "service", service}))
        + ($config.vars // {} | to_entries | map({name: .key, type: "plain_text", text: .value}))
        | sort_by(.name))})
    else . end' \
  "$FIXTURE_STATE" >"$FIXTURE_STATE.next" || exit 1
mv "$FIXTURE_STATE.next" "$FIXTURE_STATE"
STUB
chmod +x "$work/bin/wrangler"

cat >"$work/bin/flyctl" <<'STUB'
#!/usr/bin/env bash
set -uo pipefail

case "${1:-} ${2:-}" in
  "secrets list")
    jq -c '.fly_secrets // []' "$FIXTURE_STATE"
    ;;
  "secrets import")
    names=$(sed -n 's/^\([A-Za-z0-9_]*\)=.*/\1/p' |
      jq -Rsc 'split("\n") | map(select(length > 0))')
    jq -c --argjson names "$names" '(.fly_secrets // []) as $have
      | .fly_secrets = ((($have | map(select(.Name as $n | $names | index($n) | not)))
        + ($names | map({Name: ., Digest: "staged"})))
        | sort_by(.Name))' \
      "$FIXTURE_STATE" >"$FIXTURE_STATE.next" && mv "$FIXTURE_STATE.next" "$FIXTURE_STATE"
    ;;
  "secrets deploy") ;;
  *) exit 1 ;;
esac
STUB
chmod +x "$work/bin/flyctl"

run_deploy() {
  CLOUDFLARE_API_TOKEN=fixture SUPABASE_ACCESS_TOKEN=fixture FLY_API_TOKEN=fixture \
    COMMON="$work/common" PATH="$work/bin:$PATH" bash deploy/deploy.sh "$@"
}

mkdir -p "$work/common"
printf '{"fixture": "manifest"}' >"$work/common/manifest.json"

# Every external bucket the environment declares, with credentials a deploy
# imports and the S3 stub accepts unverified.
while read -r bucket; do
  [ -n "$bucket" ] || continue
  bucket_var="PAVER_BUCKET_$(printf '%s' "$bucket" | tr '[:lower:]' '[:upper:]' | tr -c '[:alnum:]' '_')"
  printf -v "${bucket_var}_KEY" '%s' fixture-key
  printf -v "${bucket_var}_SECRET" '%s' fixture-secret
  export "${bucket_var}_KEY" "${bucket_var}_SECRET"
done < <(jq -r '(.workers.external_buckets // [])[].name' "$env_file")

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

# The bindings do_router writes, in the shape the settings API reports them: the
# stub answers the router's settings with these.
router_bindings=$(jq -c --arg name "$name" '
  (["common", "login", "website", "tool", "admin"]
    | map(ascii_upcase as $binding
        | {name: $binding, type: "service", service: ($name + "-" + ($binding | ascii_downcase))}))
  + [{name: "WORKERS_ORIGIN", type: "plain_text",
      text: ("https://" + .workers.fly.app + ".fly.dev")}]
  | sort_by(.name)' "$env_file")

# Run two: the same state a deploy would leave behind.
jq -n --arg name "$name" --argjson entries "$(printf '%s\n' "$tags" | jq -Rsc '
    split("\n") | map(select(length > 0) | split(" ") | {app: .[0], tag: .[1]})')" \
  --arg seeds "$seeds" --arg templates "$templates" --arg secrets "$secrets" \
  --argjson bindings "$router_bindings" '
  ($entries | map(select(.app == "workers")) | first.tag) as $workers
  | ([{Name: "PAVER_EXTERNAL_BUCKETS", Digest: "staged"},
      {Name: "SUPABASE_SECRET_KEY", Digest: "staged"}]) as $fly_secrets
  | {
    app_exists: true,
    workers: ($entries | map(select(.app != "workers")) | map({
      (if .app == "router" then $name else "\($name)-\(.app)" end): .tag}) | add),
    machines: [{region: "x",
      config: {guest: {cpu_kind: "shared", cpus: 1, memory_mb: 1024}, env: {EAE_INPUTS: $workers}}}],
    markers: {supabase: {seeds: $seeds}, auth: {templates: $templates},
      workers: {tag: $workers, secrets: $secrets,
        digests: ($fly_secrets | map({Name, Digest}) | sort_by(.Name))}},
    settings: {($name): $bindings},
    fly_secrets: $fly_secrets}' >"$state"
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

# One tag, computed once: a deploy of the state the plan has just described
# finds every app whose tag decides it already carrying what the plan computed.
# setup, supabase and auth are decided by the hashes the plan records instead.
while read -r app tag; do
  [ -n "$app" ] || continue
  run_deploy staging "$app" >"$work/agree-$app.log" 2>&1 || {
    cat "$work/agree-$app.log" >&2
    fail "agree: deploying ${app} against the state the plan described failed"
  }
  if ! grep -q "already runs ${tag}" "$work/agree-$app.log" ||
    ! grep -q 'not built again' "$work/agree-$app.log"; then
    cat "$work/agree-$app.log" >&2
    fail "agree: ${app} does not deploy the tag the plan computed (${tag})"
  fi
done <<<"$tags"

# A Worker carrying the tag but not the bindings a deploy wrote is drift: the
# plan asks for the router, the deploy puts them back, and the plan after it
# finds nothing.
jq --arg n "$name" --argjson bindings "$router_bindings" \
  '.settings[$n] = ($bindings | map(select(.name != "LOGIN")))' \
  "$state" >"$state.next" && mv "$state.next" "$state"
unbound=$(run_plan 2>"$work/router-unbound.log")
code=$?
[ "$code" -eq 0 ] || {
  cat "$work/router-unbound.log" >&2
  fail 'router-bindings: the plan failed on a Worker whose bindings differ'
}
jq -e '.deploy | index("router")' <<<"$unbound" >/dev/null ||
  fail "router-bindings: a router whose bindings differ was not planned: $(jq -c . <<<"$unbound")"
grep -q 'router: binding LOGIN missing or changed' "$work/router-unbound.log" || {
  cat "$work/router-unbound.log" >&2
  fail 'router-bindings: the plan did not name the binding that differs'
}
run_deploy staging router >"$work/router-rebind.log" 2>&1 || {
  cat "$work/router-rebind.log" >&2
  fail 'router-bindings: the router deploy failed'
}
grep -q 'deploying router' "$work/router-rebind.log" || {
  cat "$work/router-rebind.log" >&2
  fail 'router-bindings: the router deploy skipped a Worker whose bindings differ'
}
repaired=$(run_plan 2>"$work/router-repaired.log")
jq -e '.deploy == []' <<<"$repaired" >/dev/null || {
  cat "$work/router-repaired.log" >&2
  fail "router-bindings: a repaired router is still planned: $(jq -c .deploy <<<"$repaired")"
}

printf 'plan-fixture: first plan %s, second plan %s\n' \
  "$(jq -c '.deploy' <<<"$first")" "$(jq -c '.deploy' <<<"$second")"

# A read the service refuses is not an absence: the plan must fail, say what the
# service said, and plan nothing.
refused() {
  local name=$1 prefix=$2 answer=$3 message=$4 out code
  jq --arg key "$prefix" --argjson answer "$answer" '.overrides = {($key): $answer}' \
    "$state" >"$state.next" && mv "$state.next" "$state"
  out=$(run_plan 2>"$work/$name.log")
  code=$?
  [ "$code" -ne 0 ] || {
    cat "$work/$name.log" >&2
    fail "$name: a refused read still planned"
  }
  [ -z "$out" ] || fail "$name: a refused read still printed a plan: $out"
  grep -q "$message" "$work/$name.log" || {
    cat "$work/$name.log" >&2
    fail "$name: the failure did not say '$message'"
  }
}

cp "$state" "$work/state-good.json"
jq -e '.markers.workers.digests ==
    (.fly_secrets | map({Name, Digest}) | sort_by(.Name))' "$state" >/dev/null ||
  fail 'digests: the recorded digests do not match the live list'

# A secret removed or changed outside a deploy is live drift even when the
# recorded hash of what a deploy would import still matches.
jq 'del(.fly_secrets[] | select(.Name == "PAVER_EXTERNAL_BUCKETS"))' \
  "$state" >"$state.next" && mv "$state.next" "$state"
removed=$(run_plan 2>"$work/digest-removed.log")
code=$?
[ "$code" -eq 0 ] || {
  cat "$work/digest-removed.log" >&2
  fail 'digest-removed: the plan failed on a removed Fly secret'
}
jq -e '.deploy == ["workers"]' <<<"$removed" >/dev/null || {
  cat "$work/digest-removed.log" >&2
  fail "digest-removed: a removed Fly secret was not planned: $(jq -c . <<<"$removed")"
}
jq -e '.reasons.workers | test("Fly secrets differ from the last deploy")' \
  <<<"$removed" >/dev/null ||
  fail "digest-removed: the reason did not name Fly secrets: $(jq -c .reasons <<<"$removed")"

cp "$work/state-good.json" "$state"
jq '(.fly_secrets[] | select(.Name == "SUPABASE_SECRET_KEY") | .Digest)
  = "rotated-out-of-band"' "$state" >"$state.next" && mv "$state.next" "$state"
changed=$(run_plan 2>"$work/digest-changed.log")
code=$?
[ "$code" -eq 0 ] || {
  cat "$work/digest-changed.log" >&2
  fail 'digest-changed: the plan failed on a changed Fly secret'
}
jq -e '.deploy == ["workers"]' <<<"$changed" >/dev/null || {
  cat "$work/digest-changed.log" >&2
  fail "digest-changed: a changed Fly secret was not planned: $(jq -c . <<<"$changed")"
}
jq -e '.reasons.workers | test("Fly secrets differ from the last deploy")' \
  <<<"$changed" >/dev/null ||
  fail "digest-changed: the reason did not name Fly secrets: $(jq -c .reasons <<<"$changed")"

# Fly's GraphQL API refusing the read is fatal, not an absence or an unchanged
# secret list.
cp "$work/state-good.json" "$state"
refused fly-graphql-denied api.fly.io/graphql \
  '{"status": 401, "body": {"errors": [{"message": "unauthorized"}]}}' \
  'Fly GraphQL API POST /graphql: HTTP 401 unauthorized'
cp "$work/state-good.json" "$state"
refused fly-graphql-error api.fly.io/graphql \
  '{"status": 200, "body": {"errors": [{"message": "something went wrong"}]}}' \
  'Fly GraphQL API POST /graphql: HTTP 200 something went wrong'

# A record written before digests were recorded plans once; its deploy records
# the live list, and the next plan skips workers.
cp "$work/state-good.json" "$state"
jq 'del(.markers.workers.digests)' "$state" >"$state.next" && mv "$state.next" "$state"
legacy=$(run_plan 2>"$work/legacy-plan.log")
code=$?
[ "$code" -eq 0 ] || {
  cat "$work/legacy-plan.log" >&2
  fail 'legacy: the plan failed on a record without digests'
}
jq -e '.deploy == ["workers"]' <<<"$legacy" >/dev/null || {
  cat "$work/legacy-plan.log" >&2
  fail "legacy: a record without digests did not plan workers: $(jq -c . <<<"$legacy")"
}
jq -e '.reasons.workers | test("Fly secrets differ from the last deploy")' \
  <<<"$legacy" >/dev/null ||
  fail "legacy: the reason did not name Fly secrets: $(jq -c .reasons <<<"$legacy")"
run_deploy staging workers >"$work/legacy-deploy.log" 2>&1 || {
  cat "$work/legacy-deploy.log" >&2
  fail 'legacy: the workers deploy failed'
}
jq -e '.markers.workers.digests ==
    (.fly_secrets | map({Name, Digest}) | sort_by(.Name))' "$state" >/dev/null || {
  cat "$work/legacy-deploy.log" >&2
  fail 'legacy: the deploy did not record the live Fly secret digests'
}
legacy_next=$(run_plan 2>"$work/legacy-next.log")
code=$?
[ "$code" -eq 0 ] || {
  cat "$work/legacy-next.log" >&2
  fail 'legacy: the next plan failed after the deploy recorded digests'
}
jq -e '.deploy == []' <<<"$legacy_next" >/dev/null || {
  cat "$work/legacy-next.log" >&2
  fail "legacy: a record with the recorded digests still plans: $(jq -c .deploy <<<"$legacy_next")"
}

# An expired Fly token is not a missing app, and must not be read as one.
refused fly-token /v1/apps/ \
  '{"status": 403, "body": {"error": "unauthorized: token expired"}}' \
  'Fly Machines API GET /apps/.*: HTTP 403 unauthorized: token expired'
if grep -q 'is missing' "$work/fly-token.log"; then
  cat "$work/fly-token.log" >&2
  fail 'fly-token: an expired token read as a missing app'
fi

# The Machines API's own 404 is what a missing app answers, and only that.
fly_app=$(jq -r .workers.fly.app "$env_file")
jq --arg key "/v1/apps/${fly_app}" \
  '.overrides = {($key): {"status": 404, "body": {"error": "app not found"}}}' \
  "$state" >"$state.next" && mv "$state.next" "$state"
missing=$(run_plan 2>"$work/fly-gone.log")
code=$?
[ "$code" -eq 0 ] || {
  cat "$work/fly-gone.log" >&2
  fail 'fly-gone: the plan failed on a missing app'
}
jq -e --arg app "$fly_app" '.deploy | index("workers")' <<<"$missing" >/dev/null ||
  fail "fly-gone: a missing app was not planned: $(jq -c . <<<"$missing")"
jq -e --arg app "$fly_app" '.reasons.workers | test("Fly app " + $app + " is missing")' \
  <<<"$missing" >/dev/null ||
  fail "fly-gone: the plan did not say the app is missing: $(jq -c .reasons <<<"$missing")"

refused cloudflare-denied workers/scripts \
  '{"status": 401, "body": {"success": false, "errors": [{"code": 10000, "message": "Authentication error"}]}}' \
  'Cloudflare API GET /accounts/.*/workers/scripts.*: HTTP 401 10000 Authentication error'

refused supabase-denied /v1/organizations/ \
  '{"status": 401, "body": {"message": "Unauthorized"}}' \
  'Supabase Management API GET /organizations/.*: HTTP 401 Unauthorized'

# Storage answers a missing object with a 400 whose body says not_found, so that
# is a record nobody has written yet, and the apps it records are planned.
jq '.overrides = {"docs/deploy-state/": {"status": 400,
  "body": {"statusCode": "404", "error": "not_found", "message": "Object not found"}}}' \
  "$state" >"$state.next" && mv "$state.next" "$state"
no_record=$(run_plan 2>"$work/storage-missing.log")
code=$?
[ "$code" -eq 0 ] || {
  cat "$work/storage-missing.log" >&2
  fail 'storage-missing: a record Storage calls not_found failed the plan'
}
jq -e '[.deploy[] | select(. == "supabase" or . == "auth" or . == "workers")]
  | length == 3' <<<"$no_record" >/dev/null ||
  fail "storage-missing: an unrecorded deploy was not planned: $(jq -c .deploy <<<"$no_record")"

# Any other 400 is an error: a refused record is not an unwritten one.
jq '.overrides = {"docs/deploy-state/": {"status": 400,
  "body": {"statusCode": "403", "error": "Unauthorized", "message": "invalid signature"}}}' \
  "$state" >"$state.next" && mv "$state.next" "$state"
out=$(run_plan 2>"$work/storage-denied.log")
code=$?
[ "$code" -ne 0 ] || {
  cat "$work/storage-denied.log" >&2
  fail 'storage-denied: a refused record still planned'
}
[ -z "$out" ] || fail "storage-denied: a refused read still printed a plan: $out"
grep -q 'Supabase Storage GET .*deploy-state/.*: HTTP 400 invalid signature' \
  "$work/storage-denied.log" || {
  cat "$work/storage-denied.log" >&2
  fail 'storage-denied: the failure did not name the request and the message'
}

# A job deploys one app and verifies that app: on a first deploy the router,
# whose job runs afterwards, does not route /common yet.
cf_name=$(jq -r .cloudflare.name "$env_file")
jq -n --arg router "$cf_name" --arg common "${cf_name}-common" \
  '{overrides: {}, deployed: {}, workers: {($router): "stale", ($common): "stale"}}' >"$state"
origin=$(jq -r .origin "$env_file")

: >"$FIXTURE_LOG"
run_deploy staging common >"$work/common-deploy.log" 2>&1 || {
  cat "$work/common-deploy.log" >&2
  fail 'common: its own deploy failed'
}
if grep -qF "$origin" "$FIXTURE_LOG"; then
  cat "$work/urls.log" >&2
  fail "common: its own job smoked through the router (${origin}):"
fi
grep -qE '^eae-deploy: common: .* runs [0-9a-f]{16}$' "$work/common-deploy.log" || {
  cat "$work/common-deploy.log" >&2
  fail "common: its own job did not verify the tag its Worker runs"
}

: >"$FIXTURE_LOG"
run_deploy staging router >"$work/router-deploy.log" 2>&1 || {
  cat "$work/router-deploy.log" >&2
  fail 'router: its own deploy failed'
}
grep -qF "$origin/common/manifest.json" "$FIXTURE_LOG" || {
  cat "$work/urls.log" >&2
  fail 'router: its smoke checks did not verify /common/manifest.json'
}
for path in "/" "/login/" "/tool/s/" "/admin/"; do
  grep -qF "$origin${path}" "$FIXTURE_LOG" ||
    fail "router: its smoke checks did not verify ${path}"
done

printf 'plan-fixture: refusals failed the plan; common verified itself, the router verified the site\n'
