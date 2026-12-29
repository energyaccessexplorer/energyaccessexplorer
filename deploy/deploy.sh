# Deploys Auth emails, paver, and the common assets, login pages,
# website, tool and admin behind the Cloudflare router. Every input comes from environments/<environment>.json;
# tokens come from the environment. See deploy/README.md.
#
# Nix sets COMMON and MAIL_TEMPLATES, the built common assets and rendered Auth
# emails, in the packages that use them; --plan needs neither.

COMPAT_DATE="2026-12-01"
API="https://api.cloudflare.com/client/v4"
SUPABASE_API="https://api.supabase.com/v1"
MACHINES_API="https://api.machines.dev/v1"
FLY_GRAPHQL_API="https://api.fly.io/graphql"
COMMON=${COMMON:-}
MAIL_TEMPLATES=${MAIL_TEMPLATES:-}
API_DOCS_JQ=${API_DOCS_JQ:-"$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/api-docs.jq"}
OFFROAD_SH=${OFFROAD_SH:-"$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/offroad.sh"}
EAE_DEPS_CACHE=${EAE_DEPS_CACHE:-}

usage() {
  cat >&2 <<'EOF'
usage: eae-deploy [--dry-run | --check | --plan] [--force] <environment> <app>...
       eae-deploy [--dry-run] down <environment> --yes=<environment>

  apps: setup supabase auth workers common login website tool admin router
        — always run in that order, or `all`.
  down: delete staging's Cloudflare Workers and their routes, Fly app and
        Supabase project. For eae-<number>, delete only that feature branch's
        Workers and Fly app; staging's Supabase project is shared and stays.
        External buckets and the account's workers.dev subdomain are left alone.

  --dry-run  build and stage everything, print the generated wrangler configs
             and run `wrangler deploy --dry-run`; no token, no upload, no
             setup, no smoke checks.
  --check    read only: report what differs from the environment file and
             this tree; exit 3 when anything does. Starts nothing.
  --plan     read only: print as JSON which of the requested apps need
             deploying and why. Needs only bash, git, jq and curl.
  --force    build and deploy the Workers and the workers image even when what
             runs already carries this tree's tag.

  Deploying an app whose live state already carries this tree's tag is
  skipped; --force deploys it anyway.

  The workers image is built and pushed by Fly's remote builders from
  workers/Dockerfile and the committed tree, so nothing is built here.

  SUPABASE_ACCESS_TOKEN reads the Supabase project supabase.ref points at, or
  looks supabase.name up in supabase.organization when no ref is pinned; a dry
  run without it builds against a placeholder project.
EOF
  exit 2
}

die() {
  printf 'eae-deploy: %s\n' "$*" >&2
  exit 1
}

note() {
  printf 'eae-deploy: %s\n' "$*"
}

# Header lines for curl -H @file. A command line is readable by every process
# on the machine, so no token is ever an argument.
bearer() { printf 'Authorization: Bearer %s\n' "$1"; }
key_headers() { printf 'apikey: %s\nAuthorization: Bearer %s\n' "$1" "$1"; }

# A curl config line for curl --config, for the same reason.
curl_user() {
  local value="$1:$2"
  value=${value//\\/\\\\}
  value=${value//\"/\\\"}
  printf 'user = "%s"\n' "$value"
}

# A read of live state answers, says the thing does not exist, or refuses. Only
# the service's own not-found answer is absence: an expired token, a rate limit
# or a 5xx stops the run, because the path that reads absence creates what it
# cannot see.
HTTP_STATUS=""

# What a service says when it refuses: Fly's {"error": ...}, the GraphQL
# API's {"errors": [...]}, the Management and Storage APIs' {"message": ...},
# Cloudflare's {"errors": [...]}.
response_message() {
  jq -r 'if type == "object" then
      (.message // .error // .error_description
        // ((.errors // []) | map(
          if type == "object" then
            [.code, .message] | map(select(. != null) | tostring) | join(" ")
          else tostring end) | join("; ")) // empty)
      | if type == "string" then . else tojson end
    elif type == "string" then . else empty end' "$WORK/http.body" 2>/dev/null |
    tr '\n' ' ' | cut -c1-300
}

# The one way a read fails, naming the app, the request and what the service
# said. Never the body, the headers or the token.
http_fail() {
  printf 'eae-deploy: %s: %s %s %s: HTTP %s %s\n' \
    "$1" "$2" "$3" "$4" "$HTTP_STATUS" "$(response_message)" >&2
}

# One request: the body in $WORK/http.body, the status in $HTTP_STATUS, 000
# when it never answered. $1-$4 name it in a failure, $5 lists the statuses it
# may read as absence, and the rest are curl's own. A body, if any, arrives on
# stdin, so no secret is ever an argument.
request() {
  local app=$1 service=$2 method=$3 path=$4 absent=$5
  shift 5
  HTTP_STATUS=$(curl -sS -o "$WORK/http.body" -w '%{http_code}' "$@") || HTTP_STATUS=000
  case $HTTP_STATUS in
    2??) return 0 ;;
  esac
  case " $absent " in
    *" $HTTP_STATUS "*) return 0 ;;
  esac
  http_fail "$app" "$service" "$method" "$path"
  return 1
}

DRY_RUN=0
CHECK=0
PLAN=0
FORCE=0
DOWN=0
DRIFT=0
DRIFT_LABEL="drift: "
DRIFT_NOTES=()
YES=""
case "${1:-}:${2:-}" in
  down:*) DOWN=1; shift ;;
  --dry-run:down) DRY_RUN=1; DOWN=1; shift 2 ;;
esac
ARGV=()
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    --check) CHECK=1 ;;
    --plan) PLAN=1 ;;
    --force) FORCE=1 ;;
    --yes=*) YES=${arg#--yes=} ;;
    -h | --help) usage ;;
    -*) usage ;;
    *) ARGV+=("$arg") ;;
  esac
done

[ "$((DRY_RUN + CHECK + PLAN))" -le 1 ] || usage
[ "$PLAN" -eq 0 ] || DRIFT_LABEL="plan: "
ENV_NAME="${ARGV[0]:-}"
FEATURE_BRANCH=0
FEATURE_BRANCH_UPDATED=""
if [[ "$ENV_NAME" =~ ^eae-[0-9]+$ ]]; then
  FEATURE_BRANCH=1
  FEATURE_BRANCH_UPDATED=$(date +%s)
fi

APPS=()
if [ "$DOWN" -eq 1 ]; then
  [ "${#ARGV[@]}" -eq 1 ] && [ "$CHECK" -eq 0 ] || usage
  [ -n "$ENV_NAME" ] || usage
  [ "$ENV_NAME" = staging ] || [ "$FEATURE_BRANCH" -eq 1 ] ||
    die "down is only available for staging or eae-<number>"
  [ "$DRY_RUN" -eq 1 ] || [ "$YES" = "$ENV_NAME" ] ||
    die "down ${ENV_NAME} needs --yes=${ENV_NAME}"
else
  [ -z "$YES" ] || usage
  [ "${#ARGV[@]}" -ge 2 ] || usage
  REQUESTED=("${ARGV[@]:1}")
  for want in "${REQUESTED[@]}"; do
    case "$want" in
      all | setup | supabase | auth | workers | common | login | website | tool | admin | router) ;;
      *) die "unknown app '$want' (setup, supabase, auth, workers, common, login, website, tool, admin, router or all)" ;;
    esac
    if [ "$FEATURE_BRANCH" -eq 1 ]; then
      case "$want" in
        setup | supabase | auth) die "feature branches share staging's Supabase project; '$want' is not a feature-branch app" ;;
      esac
    fi
  done
  for app in setup supabase auth workers common login website tool admin router; do
    [ "$FEATURE_BRANCH" -eq 0 ] || case "$app" in setup | supabase | auth) continue ;; esac
    for want in "${REQUESTED[@]}"; do
      case "$want" in
        all | "$app")
          APPS+=("$app")
          break
          ;;
      esac
    done
  done
fi

if [ "$FEATURE_BRANCH" -eq 1 ]; then
  ENV_SOURCE="$PWD/environments/staging.json"
else
  ENV_SOURCE="$PWD/environments/${ENV_NAME}.json"
fi
[ -f "$ENV_SOURCE" ] || die "no ${ENV_SOURCE} — run eae-deploy from the repository root"

# wrangler, npm and go all want a writable HOME under the sandbox. The real
# path, because a path: flake input may not go through a symlink and macOS's
# /tmp is one.
WORK=$(mktemp -d "${TMPDIR:-/tmp}/eae-deploy.XXXXXX")
WORK=$(cd "$WORK" && pwd -P)

# A feature branch changes resource names and compute endpoints, never the project.
if [ "$FEATURE_BRANCH" -eq 1 ]; then
  ENV_FILE="$WORK/environment.json"
  jq --arg name "$ENV_NAME" \
    --arg origin "https://${ENV_NAME}.$(jq -r .cloudflare.workers_subdomain "$ENV_SOURCE").workers.dev" \
    --arg app "${ENV_NAME}-workers" \
    --arg host "${ENV_NAME}.$(jq -r .cloudflare.workers_subdomain "$ENV_SOURCE").workers.dev" \
    --arg idle "$(jq -r '.feature_branch.idle // "5m"' "$ENV_SOURCE")" \
    '.cloudflare.name = $name | .cloudflare.workers_dev = true | .cloudflare.routes = []
     | .origin = $origin
     | .auth.site_url = $origin | .auth.redirect_urls = [$origin + "/**"]
     | .workers.fly.app = $app | .workers.idle = $idle
     | .workers.origins = [$host]' \
    "$ENV_SOURCE" >"$ENV_FILE"
else
  ENV_FILE=$ENV_SOURCE
fi
# The environment file with {supabase_url} expanded, once project has run.

# jq -e fails on a missing key; null and "" are refused too.
require() {
  local value
  value=$(jq -er "$1" "$ENV_FILE") || die "${ENV_SOURCE}: missing $1"
  if [ -z "$value" ]; then
    die "${ENV_SOURCE}: empty $1"
  fi
  case $value in
    *"{supabase_url}"*) die "$1 read before the Supabase project was looked up" ;;
  esac
  printf '%s' "$value"
}

if [ "$DRY_RUN" -eq 0 ] && [ "$CHECK" -eq 0 ]; then
  for app in "${APPS[@]}"; do
    if [ "$app" = setup ] || [ "$app" = common ] || [ "$app" = login ] ||
      [ "$app" = website ] || [ "$app" = tool ] || [ "$app" = admin ] ||
      [ "$app" = router ]; then
      [ -n "${CLOUDFLARE_API_TOKEN:-}" ] ||
        die "CLOUDFLARE_API_TOKEN is not set (see deploy/README.md)"
      break
    fi
  done
fi

CF_ACCOUNT=$(require .cloudflare.account_id)
CF_NAME=$(require .cloudflare.name)
ORIGIN=$(require .origin)
SUPABASE_REF=""
SUPABASE_URL=""
SUPABASE_ANON_KEY=""
SUPABASE_POOLER=""
SUPABASE_SECRET_KEY=""
PROJECT_MISSING=0
WORKERS_CTX=""
DEPLOYED=()

export CLOUDFLARE_ACCOUNT_ID="$CF_ACCOUNT"
export WRANGLER_SEND_METRICS=false

cleanup() {
  SUPABASE_SECRET_KEY=""
  rm -rf "$WORK"
}
trap cleanup EXIT

STAGE="$WORK/stage"
mkdir -p "$STAGE" "$WORK/home" "$WORK/xdg" "$WORK/src"

export HOME="$WORK/home"
# flyctl writes every API request, secret values included, to
# $FLY_CONFIG_DIR/logs/flyctl-*.log, and writes none when logs is a file.
export FLY_CONFIG_DIR="$HOME/.fly"
mkdir -p "$FLY_CONFIG_DIR"
: >"$FLY_CONFIG_DIR/logs"
export XDG_CONFIG_HOME="$WORK/xdg"
export WRANGLER_LOG_PATH="$WORK/wrangler.log"
if [ -n "${EAE_GO_CACHE:-}" ]; then
  mkdir -p "$EAE_GO_CACHE/build" "$EAE_GO_CACHE/mod" "$EAE_GO_CACHE/gopath"
  export GOPATH="$EAE_GO_CACHE/gopath"
  export GOCACHE="$EAE_GO_CACHE/build"
  export GOMODCACHE="$EAE_GO_CACHE/mod"
else
  export GOPATH="$WORK/go"
  export GOCACHE="$WORK/go/cache"
  export GOMODCACHE="$WORK/go/mod"
fi
export GOFLAGS=-modcacherw

# Build from the committed tree, never the working copy.
extract() {
  local app=$1 sha
  mkdir -p "$WORK/src/$app"
  # website is a submodule, with commits of its own.
  if [ "$(git ls-tree HEAD "$app" | cut -d' ' -f2)" = commit ]; then
    [ "$(cd "$app" && pwd -P)" = "$(git -C "$app" rev-parse --show-toplevel 2>/dev/null)" ] ||
      die "$app: submodule is not initialized (use actions/checkout with submodules: recursive)"
    sha=$(git -C "$app" rev-parse --short HEAD)
    git -C "$app" archive HEAD | tar -x -C "$WORK/src/$app"
  else
    sha=$(git log -1 --format=%h HEAD -- "$app")
    git archive "HEAD:$app" | tar -x -C "$WORK/src/$app"
  fi
  if [ -n "$(git status --porcelain -- "$app")" ]; then
    printf 'eae-deploy: warning: %s has uncommitted changes; deploying commit %s\n' \
      "$app" "$sha" >&2
  fi
  printf '%s %s\n' "$app" "$sha"
}

assets_config() {
  local app=$1 directory=$2
  jq -n \
    --arg name "${CF_NAME}-${app}" \
    --arg account "$CF_ACCOUNT" \
    --arg compat "$COMPAT_DATE" \
    --arg directory "$directory" \
    '{name: $name, account_id: $account, compatibility_date: $compat,
      assets: {directory: $directory}, workers_dev: false, preview_urls: false}' \
    >"$WORK/${app}.wrangler.json"
}

# The common Worker serves its static tree and answers CORS only for the
# origins the environment declares, so the website can load these assets from
# another origin.
common_config() {
  local directory=$1 origins
  origins=$(jq -c '.common.cors_origins // ["https://www.energyaccessexplorer.org"]' "$ENV_FILE")
  jq -n \
    --arg name "${CF_NAME}-common" \
    --arg account "$CF_ACCOUNT" \
    --arg compat "$COMPAT_DATE" \
    --arg directory "$directory" \
    --arg main "$PWD/common/worker.js" \
    --argjson origins "$origins" \
    '{name: $name, account_id: $account, main: $main, compatibility_date: $compat,
      assets: {directory: $directory, binding: "ASSETS", run_worker_first: true},
      vars: {CORS_ORIGINS: $origins},
      workers_dev: false, preview_urls: false}' \
    >"$WORK/common.wrangler.json"
}

# A hash of what a deploy is built from: its source and the part of the
# environment it reads. Every deploy carries it, so a deploy, a check and a
# plan can tell a stale deploy without building or waking anything.
#
# The common assets are a Nix derivation over these trees; hashing the
# derivation's inputs keeps the tag computable without Nix.
inputs_tag() {
  local app=$1 source settings project
  case $app in
    router) source="$(git hash-object deploy/router/index.js)
$(declare -f do_router router_config router_bindings router_differences router_route_differences router_conflicts reconcile_router_routes deploy)" ;;
    workers) source="$(workers_source)
$(declare -f do_workers push_workers_image workers_source)" ;;
    common) source="$(git ls-tree -r HEAD -- common/assets common/UPSTREAMS.tsv common/licenses common/nix/default.nix)
$(git hash-object common/worker.js flake.lock)
$(declare -f do_common common_config prefixed_root deploy)" ;;
    admin) source="$(git rev-parse HEAD:admin)
$(git rev-parse HEAD:locales)
$(git rev-parse HEAD:offroad)
$(git ls-tree -r HEAD -- common/assets)
$(git rev-parse HEAD:website)
$(git rev-parse HEAD:tool)
$(git hash-object flake.lock deploy/package-lock.json deploy/offroad.sh)
$(declare -f do_admin build_offroad_kit extract assets_config prefixed_root deploy deps_restore deps_keep version_json)" ;;
    tool) source="$(git rev-parse HEAD:tool)
$(git rev-parse HEAD:locales)
$(git hash-object flake.lock deploy/package-lock.json)
$(declare -f do_tool extract assets_config prefixed_root deploy version_json)" ;;
    *)
      source="$(git rev-parse "HEAD:$app")
$(git hash-object flake.lock deploy/package-lock.json)
$(declare -f "do_${app}" extract assets_config prefixed_root deploy)"
      ;;
  esac
  case $app in
    common) settings='{common: {cors_origins: (.common.cors_origins // ["https://www.energyaccessexplorer.org"])}}' ;;
    login) settings='{login}' ;;
    website) settings='{website, origin}' ;;
    tool) settings='{tool}' ;;
    admin) settings='{admin, origin, login: {world: .login.world}, workers: {storage_url: .workers.storage_url}}' ;;
    router) settings='{cloudflare, origin, workers: {fly: {app: .workers.fly.app}}}' ;;
    workers) settings='{workers}' ;;
  esac
  # Neither static tree is built against the project.
  case $app in
    common | router) project="" ;;
    *) project="${SUPABASE_URL}
${SUPABASE_ANON_KEY}" ;;
  esac
  {
    printf '%s\n' "$app" "$source" "$project" "$COMPAT_DATE"
    jq -S -c "$settings" "$ENV_FILE"
  } | sha256sum | cut -c1-16
}

deploy() {
  local app=$1 tag
  local config="$WORK/${app}.wrangler.json"
  if [ "$DRY_RUN" -eq 1 ]; then
    printf '\n%s.wrangler.json\n' "$app"
    jq . "$config"
    wrangler deploy --config "$config" --dry-run || die "${app}: dry run failed"
  else
    tag=$(inputs_tag "$app")
    note "deploying ${app} (${WORK}/${app}.wrangler.json)"
    wrangler deploy --config "$config" --tag "$tag" || die "${app}: deploy failed"
    DEPLOYED+=("$app")
    live_tag "$app" "$tag"
  fi
}

# Cloudflare's own not-found is 10007, "Worker or workers.dev subdomain not
# found"; a 404 carrying anything else is not absence.
cloudflare_read() {
  local app=$1 path=$2
  request "$app" "Cloudflare API" GET "$path" 404 \
    -H @<(bearer "$CLOUDFLARE_API_TOKEN") "${API}${path}" || return 1
  [ "$HTTP_STATUS" = 404 ] || return 0
  jq -e '([.errors[]?.code] | any(. == 10007))' "$WORK/http.body" >/dev/null 2>&1 && return 3
  http_fail "$app" "Cloudflare API" GET "$path"
  return 1
}

# The `result` of a read; a read that fails has already said why.
cloudflare() {
  cloudflare_read "$1" "$2" || return $?
  jq -c .result "$WORK/http.body"
}

# Every Worker in the account, a page at a time: a list that cannot be read is
# never an empty one.
cloudflare_scripts() {
  local app=$1 page=1 pages=1 scripts='[]' result
  if [ -s "$WORK/scripts.json" ]; then
    cat "$WORK/scripts.json"
    return 0
  fi
  while [ "$page" -le "$pages" ]; do
    cloudflare_read "$app" "/accounts/${CF_ACCOUNT}/workers/scripts?page=${page}&per_page=100" ||
      return $?
    result=$(jq -c .result "$WORK/http.body")
    scripts=$(jq -c --argjson result "$result" '. + $result' <<<"$scripts")
    pages=$(jq -r '.result_info.total_pages // 1' "$WORK/http.body")
    case $pages in
      '' | *[!0-9]*)
        printf 'eae-deploy: %s: Cloudflare API GET /accounts/%s/workers/scripts: no page count\n' \
          "$app" "$CF_ACCOUNT" >&2
        return 1
        ;;
    esac
    page=$((page + 1))
  done
  printf '%s' "$scripts" >"$WORK/scripts.json"
  printf '%s' "$scripts"
}

cloudflare_mutation() {
  local app=$1 method=$2 path=$3
  shift 3
  request "$app" "Cloudflare API" "$method" "$path" "" \
    -X "$method" "$@" -H @<(bearer "$CLOUDFLARE_API_TOKEN") "${API}${path}" || return 1
  # Script deletion answers 204 with no body.
  [ -s "$WORK/http.body" ] || return 0
  jq -c .result "$WORK/http.body" 2>/dev/null || true
}

worker_name() {
  if [ "$1" = router ]; then
    printf '%s' "$CF_NAME"
  else
    printf '%s' "${CF_NAME}-$1"
  fi
}

# The inputs tag of the Worker's live version; empty when the Worker is
# missing.
worker_tag() {
  local app=$1 name=$2 scripts version
  scripts=$(cloudflare_scripts "$app") || exit 1
  jq -e --arg n "$name" 'any(.[]; .id == $n)' <<<"$scripts" >/dev/null || return 0
  cloudflare_read "$app" "/accounts/${CF_ACCOUNT}/workers/scripts/${name}/deployments" ||
    exit 1
  version=$(jq -r '.result.deployments | max_by(.created_on)
    | .versions | max_by(.percentage) | .version_id' "$WORK/http.body")
  case $version in
    '' | null) printf 'untagged'; return 0 ;;
  esac
  cloudflare_read "$app" "/accounts/${CF_ACCOUNT}/workers/scripts/${name}/versions/${version}" ||
    exit 1
  jq -r '(.result.annotations // .result.metadata.annotations // {})["workers/tag"]
    // "untagged"' "$WORK/http.body"
}

check_worker() {
  local app=$1 name want have
  name=$(worker_name "$app")
  want=$(inputs_tag "$app")
  have=$(worker_tag "$app" "$name") || exit 1
  case $have in
    "$want") note "${app}: ${name} is up to date (${want})" ;;
    "") drift "${app}: Worker ${name} is missing" || true ;;
    *) drift "${app}: ${name} runs ${have}, this tree builds ${want}" || true ;;
  esac
}

# Verifies an upload that has just landed: wrangler's exit says the bytes were
# sent, the Worker's own tag says they are what now runs. A new version can take
# a moment to appear.
live_tag() {
  local app=$1 want=$2 name have="" tries=0
  name=$(worker_name "$app")
  while :; do
    rm -f "$WORK/scripts.json"
    have=$(worker_tag "$app" "$name") || exit 1
    [ "$have" = "$want" ] && break
    tries=$((tries + 1))
    [ "$tries" -lt 12 ] || break
    sleep 5
  done
  [ "$have" = "$want" ] ||
    die "${app}: ${name} reports ${have:-nothing}, not this tree's ${want}"
  note "${app}: ${name} runs ${want}"
}

# The router's config, as wrangler takes it: the app Workers it binds by name,
# the origin it proxies to, and what it answers on.
router_config() {
  jq -n \
    --arg name "$CF_NAME" \
    --arg account "$CF_ACCOUNT" \
    --arg main "$PWD/deploy/router/index.js" \
    --arg compat "$COMPAT_DATE" \
    --arg workers_origin "https://$(require .workers.fly.app).fly.dev" \
    --argjson workers_dev "$(jq -c '.cloudflare.workers_dev' "$ENV_FILE")" \
    --argjson routes "$(jq -c '.cloudflare.routes // []' "$ENV_FILE")" \
    '{name: $name, account_id: $account, main: $main, compatibility_date: $compat,
      workers_dev: $workers_dev, preview_urls: false,
      vars: {WORKERS_ORIGIN: $workers_origin}}
     + (if ($routes | length) > 0 then {routes: $routes} else {} end)
     + {services: [
          {binding: "COMMON", service: ($name + "-common")},
          {binding: "LOGIN", service: ($name + "-login")},
          {binding: "WEBSITE", service: ($name + "-website")},
          {binding: "TOOL", service: ($name + "-tool")},
          {binding: "ADMIN", service: ($name + "-admin")}
        ]}' >"$WORK/router.wrangler.json"
}

# What a deploy binds, in the shape the settings API reports it: wrangler's
# `services` and `vars` are `service` and `plain_text` bindings there.
router_bindings() {
  jq -c '[(.services // [])[] | {name: .binding, type: "service", service}]
    + [(.vars // {}) | to_entries[] | {name: .key, type: "plain_text", text: (.value | tostring)}]
    | map({name, type, service, text, json}) | sort_by(.name)' "$WORK/router.wrangler.json"
}

# What differs between the router's live bindings and what this tree would
# write, one line each. The tag covers the router's own code and environment, so
# a binding removed or repointed outside a deploy is drift only these reads see.
# A missing Worker is check_worker's to report.
router_differences() {
  local want have status=0
  router_config
  want=$(router_bindings)
  cloudflare_read router "/accounts/${CF_ACCOUNT}/workers/scripts/${CF_NAME}/settings" ||
    status=$?
  case $status in
    0) ;;
    3) return 0 ;;
    *) exit 1 ;;
  esac
  have=$(jq -c '[.result.bindings // [] | .[]
    | select(.type == "service" or .type == "plain_text" or .type == "json")
    | {name, type, service, text, json}] | sort_by(.name)' "$WORK/http.body") ||
    die 'router: could not read its bindings'
  jq -nr --argjson want "$want" --argjson have "$have" '
    ((($want - $have) | map("binding \(.name) missing or changed"))
     + (($have - $want) | map("binding \(.name) not declared")))[]'
}

# What differs between the router's live routing state and what the environment
# declares: the workers.dev switch, custom domains attached to the router, and
# zonal routes assigned to it. The tag hashes declaration, not live state, so
# these reads are also what makes an out-of-band detach or route edit replanned
# and repaired.
router_route_differences() {
  local want enabled status=0 domains wanted other missing extra custom_hosts
  local wanted_regular live_regular need_routes scripts zones zone routes
  local missing_routes extra_routes

  want=$(jq -r '.cloudflare.workers_dev' "$ENV_FILE")
  cloudflare_read router "/accounts/${CF_ACCOUNT}/workers/scripts/${CF_NAME}/subdomain" ||
    status=$?
  case $status in
    0)
      enabled=$(jq -r '.result.enabled' "$WORK/http.body")
      [ "$enabled" = "$want" ] || printf 'workers.dev is %s, not %s\n' "$enabled" "$want"
      ;;
    3) ;; # a missing Worker is check_worker's to report
    *) exit 1 ;;
  esac

  domains=$(cloudflare router "/accounts/${CF_ACCOUNT}/workers/domains") || exit 1
  wanted=$(jq -c '[(.cloudflare.routes // [])[]
    | select(type == "object" and (.custom_domain == true)) | .pattern] | sort' "$ENV_FILE")
  missing=$(jq -r --arg n "$CF_NAME" --argjson want "$wanted" '
    ([.[] | select(.service == $n) | .hostname]
     + [.[] | select(.service != $n) | .hostname]) as $all
    | ($want - $all) | join(", ")' <<<"$domains")
  other=$(jq -r --arg n "$CF_NAME" --argjson want "$wanted" '
    [.[] | select(.service != $n)
     | select(.hostname as $h | $want | index($h))
     | "\(.hostname) (\(.service))"] | join(", ")' <<<"$domains")
  extra=$(jq -r --arg n "$CF_NAME" --argjson want "$wanted" '
    [.[] | select(.service == $n) | .hostname] - $want | join(", ")' <<<"$domains")
  [ -z "$missing" ] || printf 'custom domains not attached: %s\n' "$missing"
  [ -z "$other" ] || printf 'custom domains attached to another Worker: %s\n' "$other"
  [ -z "$extra" ] || printf 'custom domains not declared: %s\n' "$extra"

  wanted_regular=$(jq -c '[(.cloudflare.routes // [])[]
    | if type == "string" then .
      elif (.custom_domain == true) then empty
      else .pattern end] | sort' "$ENV_FILE")
  live_regular='[]'
  need_routes=0
  if [ "$wanted_regular" != '[]' ]; then
    need_routes=1
  else
    custom_hosts=$(jq -c --arg n "$CF_NAME" '[.[] | select(.service == $n) | .hostname]' <<<"$domains")
    scripts=$(cloudflare_scripts router) || exit 1
    if jq -e --arg n "$CF_NAME" --argjson custom "$custom_hosts" '
      any(.[]; .id == $n and ([(.routes // [])[]
        | (if type == "string" then . else (.pattern // empty) end)
        | select(. as $p | $custom | index($p) | not)] | length > 0))' <<<"$scripts" >/dev/null; then
      need_routes=1
    fi
  fi
  if [ "$need_routes" -eq 1 ]; then
    zones=$(cloudflare router "/zones?per_page=50") || exit 1
    while read -r zone; do
      [ -n "$zone" ] || continue
      routes=$(cloudflare router "/zones/${zone}/workers/routes") || exit 1
      live_regular=$(jq -c --argjson acc "$live_regular" --arg n "$CF_NAME" \
        '$acc + [.[] | select(.script == $n) | .pattern]' <<<"$routes") || exit 1
    done < <(jq -r '.[].id' <<<"$zones")
    live_regular=$(jq -c 'unique | sort' <<<"$live_regular") || exit 1
  fi
  missing_routes=$(jq -nr --argjson want "$wanted_regular" --argjson have "$live_regular" \
    '$want - $have | join(", ")') || exit 1
  extra_routes=$(jq -nr --argjson want "$wanted_regular" --argjson have "$live_regular" \
    '$have - $want | join(", ")') || exit 1
  [ -z "$missing_routes" ] || printf 'routes missing: %s\n' "$missing_routes"
  [ -z "$extra_routes" ] || printf 'routes not declared: %s\n' "$extra_routes"
}

# A declared custom domain attached to another Worker is a conflict, not
# something to take over silently.
router_conflicts() {
  local wanted domains
  wanted=$(jq -c '[(.cloudflare.routes // [])[]
    | select(type == "object" and (.custom_domain == true)) | .pattern] | sort' "$ENV_FILE")
  [ "$wanted" != '[]' ] || return 0
  domains=$(cloudflare router "/accounts/${CF_ACCOUNT}/workers/domains") || exit 1
  jq -r --arg n "$CF_NAME" --argjson want "$wanted" '
    [.[] | select(.service != $n)
     | select(.hostname as $h | $want | index($h))
     | "\(.hostname) is attached to \(.service)"] | join("; ")' <<<"$domains"
}

# wrangler adds what the config declares, but skips both route APIs when the
# config declares none, so stale custom domains and zonal routes have to be
# removed here for a removal or rollback to converge. Declared routes are left
# to wrangler.
reconcile_router_routes() {
  local wanted_custom wanted_regular domains custom_hosts scripts zones zone routes
  wanted_custom=$(jq -c '[(.cloudflare.routes // [])[]
    | select(type == "object" and (.custom_domain == true)) | .pattern] | sort' "$ENV_FILE")
  wanted_regular=$(jq -c '[(.cloudflare.routes // [])[]
    | if type == "string" then .
      elif (.custom_domain == true) then empty
      else .pattern end] | sort' "$ENV_FILE")

  domains=$(cloudflare router "/accounts/${CF_ACCOUNT}/workers/domains") || exit 1
  custom_hosts=$(jq -c --arg n "$CF_NAME" '[.[] | select(.service == $n) | .hostname]' <<<"$domains")
  while IFS=$'\t' read -r id hostname; do
    [ -n "$id" ] || continue
    cloudflare_mutation router DELETE "/accounts/${CF_ACCOUNT}/workers/domains/${id}" >/dev/null ||
      die "router: could not detach custom domain ${hostname}"
    note "router: detached custom domain ${hostname}"
  done < <(jq -r --arg n "$CF_NAME" --argjson want "$wanted_custom" '
    .[] | select(.service == $n)
    | select(.hostname as $h | $want | index($h) | not)
    | [.id, .hostname] | @tsv' <<<"$domains")

  scripts=$(cloudflare_scripts router) || exit 1
  jq -e --arg n "$CF_NAME" --argjson custom "$custom_hosts" '
    any(.[]; .id == $n and ([(.routes // [])[]
      | (if type == "string" then . else (.pattern // empty) end)
      | select(. as $p | $custom | index($p) | not)] | length > 0))' \
    <<<"$scripts" >/dev/null || return 0
  zones=$(cloudflare router "/zones?per_page=50") || exit 1
  while read -r zone; do
    [ -n "$zone" ] || continue
    routes=$(cloudflare router "/zones/${zone}/workers/routes") || exit 1
    while IFS=$'\t' read -r id pattern; do
      [ -n "$id" ] || continue
      cloudflare_mutation router DELETE "/zones/${zone}/workers/routes/${id}" >/dev/null ||
        die "router: could not delete route ${pattern}"
      note "router: deleted route ${pattern}"
    done < <(jq -r --arg n "$CF_NAME" --argjson want "$wanted_regular" '
      .[] | select(.script == $n)
      | select(.pattern as $p | $want | index($p) | not)
      | [.id, .pattern] | @tsv' <<<"$routes")
  done < <(jq -r '.[].id' <<<"$zones")
}

check_cloudflare() {
  local app=$1
  [ -n "${CLOUDFLARE_API_TOKEN:-}" ] || die "${app}: CLOUDFLARE_API_TOKEN is not set"
  project || return 0
  check_worker "$app"
  [ "$app" = router ] || return 0

  local differences difference
  differences=$(router_route_differences) || exit 1
  while read -r difference; do
    [ -z "$difference" ] || drift "router: ${difference}" || true
  done <<<"$differences"
  [ -n "$differences" ] || note "router: workers.dev, custom domains and routes match"

  differences=$(router_differences) || exit 1
  while read -r difference; do
    [ -z "$difference" ] || drift "router: ${difference}" || true
  done <<<"$differences"
}

requested() {
  local want
  for want in "${APPS[@]}"; do
    if [ "$want" = "$1" ]; then
      return 0
    fi
  done
  return 1
}

deployed() {
  local app
  for app in "${DEPLOYED[@]}"; do
    if [ "$app" = "$1" ]; then
      return 0
    fi
  done
  return 1
}

# A built app whose Worker already runs this tree's tag is not built again. The
# router also has to carry the bindings a deploy writes, which its tag cannot.
unchanged() {
  local app=$1 name want have differences
  [ "$FORCE" -eq 0 ] && [ "$DRY_RUN" -eq 0 ] && [ "$CHECK" -eq 0 ] && [ "$PLAN" -eq 0 ] || return 1
  case $app in common | login | website | tool | admin | router) ;; *) return 1 ;; esac
  project
  name=$(worker_name "$app")
  want=$(inputs_tag "$app")
  have=$(worker_tag "$app" "$name") || exit 1
  [ "$have" = "$want" ] || return 1
  # The router routes by bindings and live routing state its tag cannot carry:
  # a deploy has to put them back, not only agree that it runs this tree.
  if [ "$app" = router ]; then
    differences=$(router_differences) || exit 1
    [ -z "$differences" ] || return 1
    differences=$(router_route_differences) || exit 1
    [ -z "$differences" ] || return 1
  fi
  note "${app}: ${name} already runs ${want}; not built again"
}

# The apps under their own path prefix, as the router forwards them unrepaired:
# /tool/s/ has to resolve to tool/s/index.html.
prefixed_root() {
  local app=$1 root="$WORK/assets/$1"
  mkdir -p "$root"
  cp -al "$STAGE/$app" "$root/$app"
  printf '%s' "$root"
}

version_json() {
  local app=$1 tag=$2
  if jq -e --arg app "$app" '.[$app].force_reload == "true"' "$ENV_FILE" >/dev/null; then
    printf '{"tag":"%s","force":true}\n' "$tag"
  else
    printf '{"tag":"%s"}\n' "$tag"
  fi
}

staged() {
  printf 'eae-deploy: %s: %s files staged\n' "$1" \
    "$(find "$STAGE/$1" -type f | wc -l | tr -d ' ')"
}

# tool/bin/deps fetches dependencies.tsv into the build tree, which a deploy
# throws away; EAE_DEPS_CACHE keeps what was fetched for the next build.
deps_restore() {
  [ -n "$EAE_DEPS_CACHE" ] || return 0
  mkdir -p "$EAE_DEPS_CACHE/$1" "$2"
  cp -R "$EAE_DEPS_CACHE/$1/." "$2/" 2>/dev/null || true
}

deps_keep() {
  [ -n "$EAE_DEPS_CACHE" ] || return 0
  mkdir -p "$EAE_DEPS_CACHE/$1" "$2"
  cp -R "$2/." "$EAE_DEPS_CACHE/$1/" 2>/dev/null || true
}

do_setup() {
  local want current status=0
  want=$(require .cloudflare.workers_subdomain)
  if [ "$DRY_RUN" -eq 1 ]; then
    note "setup: would ensure the workers.dev subdomain is '${want}'"
    return
  fi
  [ -n "${CLOUDFLARE_API_TOKEN:-}" ] || die "setup: CLOUDFLARE_API_TOKEN is not set"

  # 10007: the account has no workers.dev subdomain yet, which cloudflare_read
  # is the only reader to call absence.
  cloudflare_read setup "/accounts/${CF_ACCOUNT}/workers/subdomain" || status=$?
  case $status in
    0) current=$(jq -r '.result.subdomain // empty' "$WORK/http.body") ;;
    3) current="" ;;
    *) exit 1 ;;
  esac

  if [ "$CHECK" -eq 1 ] || [ "$PLAN" -eq 1 ]; then
    if [ "$current" = "$want" ]; then
      note "setup: workers.dev subdomain is '${want}'"
    else
      drift "setup: workers.dev subdomain is '${current:-unclaimed}', not '${want}'" || true
    fi
    return
  fi

  if [ "$current" = "$want" ]; then
    note "setup: workers.dev subdomain already '${want}'"
    return
  fi
  if [ -n "$current" ]; then
    die "setup: the account's workers.dev subdomain is '${current}', not '${want}' — set cloudflare.workers_subdomain in ${ENV_SOURCE} to match"
  fi

  cloudflare_mutation setup PUT "/accounts/${CF_ACCOUNT}/workers/subdomain" \
    -H 'Content-Type: application/json' \
    --data "$(jq -cn --arg s "$want" '{subdomain: $s}')" >/dev/null ||
    die "setup: could not claim the workers.dev subdomain '${want}'"
  note "setup: workers.dev subdomain set to '${want}'"
}

do_common() {
  mkdir -p "$STAGE/common"
  cp -R "$COMMON/." "$STAGE/common/"
  chmod -R u+w "$STAGE/common"
  staged common
  common_config "$(prefixed_root common)"
  deploy common
}
do_login() {
  local world analytics
  project
  world=$(require .login.world)
  analytics=$(jq -c '.login.analytics // false' "$ENV_FILE")
  extract login
  mkdir -p "$STAGE/login"
  cp -R "$WORK/src/login/." "$STAGE/login/"
  rm -rf "$STAGE/login/nix" "$STAGE/login/README.md"
  jq -rn --arg url "$SUPABASE_URL" --arg key "$SUPABASE_ANON_KEY" --arg world "$world" --argjson analytics "$analytics" \
    '"window.SUPABASE = \({$url, $key, $world, analytics: $analytics} | tojson);\nwindow.BASE = \"/login\";"' \
    >"$STAGE/login/config.js"
  staged login
  assets_config login "$(prefixed_root login)"
  deploy login
}
do_website() {
  local src="$WORK/src/website"
  project
  extract website
  printf '# SUPABASE_URL and SUPABASE_ANON_KEY come from the environment.\n' \
    >"$src/.env"
  deps_restore website "$src/assets/lib"
  # The makefile requires WEBSITE_DEST at parse time, for its rsync target.
  (
    cd "$src" || exit
    SUPABASE_URL="$SUPABASE_URL" \
      SUPABASE_ANON_KEY="$SUPABASE_ANON_KEY" \
      bmake WEBSITE_DEST= build
  ) || die "website: build failed"
  deps_keep website "$src/assets/lib"
  mkdir -p "$STAGE/website"
  cp -R "$src/dist/." "$STAGE/website/"
  staged website
  assets_config website "$STAGE/website"
  deploy website
}

do_tool() {
  local src="$WORK/src/tool" env_name tag root
  project
  env_name=$(require .tool.env)
  extract tool
  extract locales
  printf '{{define "base"}}{{end}}' >"$src/views/base.tmpl"
  {
    printf 'DOMAIN = "%s"\n' "$(require .tool.domain)"
    printf 'WORLD = "%s"\n' "$(require .tool.world)"
    printf 'TITLE = "%s"\n' "$(require .tool.title)"
    printf 'SUPABASE_URL = "%s"\n' "$SUPABASE_URL"
    printf 'SUPABASE_ANON_KEY = "%s"\n' "$SUPABASE_ANON_KEY"
    printf 'MAPBOX_TOKEN = "%s"\n' "$(require .tool.mapbox_token)"
    printf 'MAPBOX_THEME = "%s"\n' "$(require .tool.mapbox_theme)"
    printf 'DEPLOYMENT = "%s"\n' "$(require .tool.deployment)"
  } >"$src/.env"
  deps_restore tool "$src/dist/lib"
  (cd "$src" && bmake deps reconfig build "env=${env_name}") || die "tool: build failed"
  deps_keep tool "$src/dist/lib"
  mkdir -p "$STAGE/tool"
  cp -R "$src/dist/." "$STAGE/tool/"
  chmod -R u+w "$STAGE/tool"
  tag=$(inputs_tag tool)
  version_json tool "$tag" >"$STAGE/tool/version.json"
  staged tool
  root=$(prefixed_root tool)
  printf '/tool/version.json\n  Cache-Control: no-store\n' >"$root/_headers"
  assets_config tool "$root"
  deploy tool
}

# The kit admin serves to its export page: built from this tree's offroad,
# website and tool, under the admin tag so a browser caches by deployment.
build_offroad_kit() {
  local out=$1
  "$OFFROAD_SH" "$WORK/src/offroad" "$WORK/src/common" "$WORK/src/website" "$WORK/src/tool" \
    "$WORK/src/locales" "$out" "$WORK/offline"
}

do_admin() {
  local src="$WORK/src/admin" tag root
  project
  extract admin
  extract offroad
  extract common
  extract website
  extract tool
  extract locales
  tag=$(inputs_tag admin)
  {
    printf 'DT_BASE = "/admin"\n'
    printf 'DT_LOGO = "/common/assets/images/EAE Logo_Emblem.svg"\n'
    printf 'DT_API = "%s/rest/v1"\n' "$SUPABASE_URL"
    printf 'SUPABASE_URL = "%s"\n' "$SUPABASE_URL"
    printf 'SUPABASE_ANON_KEY = "%s"\n' "$SUPABASE_ANON_KEY"
    printf 'OFFLINE_KIT = "/admin/kit/%s"\n' "$tag"
    printf 'OFFROAD_STORAGE = "%s"\n' "$(require .workers.storage_url)"
    printf 'DT_WORLD = "%s"\n' "$(require .login.world)"
    printf 'UPLOAD_BUCKET = "%s"\n' "$(require .admin.upload_bucket)"
    printf 'UPLOAD_BUCKETS = %s\n' "$(jq -c '[.workers.paver_buckets[] | {(.name): .bucket}] | add // {}' "$ENV_FILE")"
    printf 'UPLOAD_BUCKET_DEFAULT = "%s"\n' "$(jq -r '[.workers.paver_buckets[] | select(has("geography") | not) | .name] | first // "world"' "$ENV_FILE")"
    printf 'UPLOAD_BUCKET_GEOGRAPHIES = %s\n' "$(jq -c '[.workers.paver_buckets[], (.workers.external_buckets // [])[] | select(.geography) | {(.geography): .name}] | add // {}' "$ENV_FILE")"
    printf 'UPLOAD_PREFIX = "%s"\n' "$(require .admin.upload_prefix)"
    printf 'DT_UPLOAD = "%s"\n' "$(require .admin.upload)"
    printf 'DT_PRODUCTION = "%s/tool"\n' "$ORIGIN"
    printf 'EMAIL_RESET = "%s/login/password-reset/"\n' "$ORIGIN"
  } >"$src/deploy.mk"
  deps_restore admin "$src/dist/lib"
  # Explicit makefile paths: upfind walks parent directories, which a sandbox
  # build directory cannot do.
  (
    cd "$src" || exit
    SUPABASE_URL="$SUPABASE_URL" \
      SUPABASE_ANON_KEY="$SUPABASE_ANON_KEY" \
      bmake env=deploy DEFAULTMK=./default.mk ENVMK=./deploy.mk build
  ) || die "admin: build failed"
  deps_keep admin "$src/dist/lib"
  mkdir -p "$STAGE/admin"
  cp -R "$src/dist/." "$STAGE/admin/"
  build_offroad_kit "$STAGE/admin/kit/$tag"
  version_json admin "$tag" >"$STAGE/admin/version.json"
  staged admin
  root=$(prefixed_root admin)
  printf '/admin/version.json\n  Cache-Control: no-store\n' >"$root/_headers"
  assets_config admin "$root"
  deploy admin
}

# Management API calls. Bodies travel on stdin, and responses, which can hold
# secret keys, stay in the working directory and out of the terminal: a failure
# prints only the status and the API's own message.
management() {
  local app=$1 method=$2 path=$3 body=${4:-}
  printf '%s' "$body" |
    request "$app" "Supabase Management API" "$method" "$path" "" \
      -X "$method" -H @<(bearer "$SUPABASE_ACCESS_TOKEN") \
      -H 'Content-Type: application/json' ${body:+--data-binary @-} \
      "${SUPABASE_API}${path}" || return 1
  cat "$WORK/http.body"
}

# A Management API read; a 404 is absence only when $3 says so.
management_read() {
  local app=$1 path=$2 absent=${3:-}
  request "$app" "Supabase Management API" GET "$path" "$absent" \
    -H @<(bearer "$SUPABASE_ACCESS_TOKEN") "${SUPABASE_API}${path}" || return 1
  if [ -n "$absent" ] && [ "$HTTP_STATUS" = 404 ]; then
    return 3
  fi
  cat "$WORK/http.body"
}

# The project's secret API key, held in memory only: Storage writes and Fly
# secrets read it from here.
secret_key() {
  local keys
  if [ -z "$SUPABASE_SECRET_KEY" ]; then
    keys=$(management_read supabase "/projects/${SUPABASE_REF}/api-keys?reveal=true") || exit 1
    SUPABASE_SECRET_KEY=$(jq -er 'map(select(.type == "secret"))
      + map(select(.name == "service_role")) | first | .api_key' <<<"$keys" 2>/dev/null) ||
      die "could not read the project's secret API key"
  fi
}

# Storage writes: 2xx or the run stops.
storage() {
  local app=$1 method=$2 path=$3 body=${4:-}
  printf '%s' "$body" |
    request "$app" "Supabase Storage" "$method" "$path" "" \
      -X "$method" -H @<(key_headers "$SUPABASE_SECRET_KEY") \
      -H 'Content-Type: application/json' ${body:+--data-binary @-} \
      "${SUPABASE_URL}/storage/v1${path}" || return 1
  cat "$WORK/http.body"
}

# A Storage read; absence is what Storage says it is, and only when $3 says the
# read may be absent. Storage answers a missing object with a 404, or with a 400
# whose body says not_found ({"statusCode":"404","error":"not_found"}); any
# other 400 is an error like any other.
storage_get() {
  local app=$1 path=$2 absent=${3:-}
  request "$app" "Supabase Storage" GET "$path" "${absent:+$absent 400}" \
    -H @<(key_headers "$SUPABASE_SECRET_KEY") "${SUPABASE_URL}/storage/v1${path}" || return 1
  if [ -n "$absent" ]; then
    case $HTTP_STATUS in
      404) return 3 ;;
      400)
        jq -e '(.error == "not_found") or (.statusCode == "404")' "$WORK/http.body" >/dev/null 2>&1 &&
          return 3
        http_fail "$app" "Supabase Storage" GET "$path"
        return 1
        ;;
    esac
  fi
  cat "$WORK/http.body"
}

# The project as the Management API reports it, which is what
# `supabase-project show` prints: the plan runs without that CLI. Exit 3 when
# the project is absent: a pinned supabase.ref the API does not know, or no
# project of that name in supabase.organization when no ref is pinned. A read
# that fails is an error, never an absence.
project_show() {
  local org name ref body project pooler anon status=0
  name=$(require .supabase.name)
  ref=$(jq -r '.supabase.ref // empty' "$ENV_FILE")
  if [ -n "$ref" ]; then
    project=$(management_read supabase "/projects/${ref}" 404) || status=$?
    case $status in
      0) ;;
      3) return 3 ;;
      *) exit 1 ;;
    esac
    [ "$(jq -r .name <<<"$project")" = "$name" ] ||
      die "supabase: ${ref} is not named ${name}"
  else
    org=$(require .supabase.organization)
    body=$(management_read supabase "/organizations/${org}/projects?search=${name}") || exit 1
    ref=$(jq -er --arg n "$name" '[.projects[] | select(.name == $n)]
        | if length > 1 then error("several projects are named \($n)") else (first.ref // "") end' \
      <<<"$body") || die "supabase: could not choose the project named ${name}"
    [ -n "$ref" ] || return 3
    project=$(management_read supabase "/projects/${ref}") || exit 1
  fi
  # A 404 is a project without that config yet, which the client reports as
  # absent; anything else is an error.
  status=0
  management_read supabase "/projects/${ref}/config/database/pooler" 404 >/dev/null ||
    status=$?
  case $status in
    0)
      pooler=$(jq -r '[.[] | select(.database_type == "PRIMARY")] | first |
        if . == null then empty else "\(.db_host):\(.db_port)" end' \
        "$WORK/http.body" 2>/dev/null || true)
      ;;
    3) pooler="" ;;
    *) exit 1 ;;
  esac
  status=0
  management_read supabase "/projects/${ref}/api-keys" 404 >/dev/null || status=$?
  case $status in
    0)
      anon=$(jq -r '(map(select(.name == "anon")) + map(select(.type == "publishable")))
        | map(.api_key // empty) | first // empty' "$WORK/http.body" 2>/dev/null || true)
      ;;
    3) anon="" ;;
    *) exit 1 ;;
  esac
  jq -c --arg pooler "$pooler" --arg anon "$anon" \
    '{ref: .ref, url: "https://\(.ref).supabase.co", region, status,
      pooler: ($pooler | select(. != "")), anon_key: ($anon | select(. != ""))}' <<<"$project"
}

# What a deploy applied, read back from the project: the seed hashes the
# Supabase CLI keeps in its own schema, the rendered Auth emails and the
# workers tag, secrets hash and Fly secret digests. Each step records its
# marker in deploy-state and --plan compares against that.
STATE_PATH="deploy-state"

# The recorded state of app $1, as JSON, in $STATE; empty when nothing is
# recorded, which means a deploy. A record that cannot be read stops the run.
STATE=""
state_get() {
  local status=0
  secret_key
  storage_get supabase "/object/authenticated/docs/${STATE_PATH}/$1.json" 404 >/dev/null ||
    status=$?
  case $status in
    0) STATE=$(jq -c . "$WORK/http.body") || exit 1 ;;
    3) STATE="" ;;
    *) exit 1 ;;
  esac
}

# Records app $1's state. A deploy that cannot record it still deployed, and
# the next plan deploys it again rather than guessing.
state_put() {
  local app=$1 body=$2
  secret_key
  printf '%s' "$body" |
    request "$app" "Supabase Storage" POST "/object/docs/${STATE_PATH}/${app}.json" "" \
      -H @<(key_headers "$SUPABASE_SECRET_KEY") -H 'Content-Type: application/json' \
      -H 'x-upsert: true' --data-binary @- \
      "${SUPABASE_URL}/storage/v1/object/docs/${STATE_PATH}/${app}.json"
}

# Reports a difference; under --check and --plan it is only reported and
# counted, so nothing after it runs.
drift() {
  if [ "$CHECK" -eq 1 ] || [ "$PLAN" -eq 1 ]; then
    printf 'eae-deploy: %s%s\n' "$DRIFT_LABEL" "$*"
    DRIFT=1
    DRIFT_NOTES+=("$*")
    return 1
  fi
  note "$*"
}

# Reads the project, once: the pinned supabase.ref, or supabase.name looked up
# in supabase.organization; `project ensure` creates it when unpinned and
# missing. Every step that builds against the project calls this first. A dry
# run without a token, or of a project not created yet, builds against a
# placeholder; under --check a missing project is drift and returns 1.
project() {
  local mode=${1:-show} name info ref status=0
  [ -z "$SUPABASE_REF" ] || return 0
  [ "$PROJECT_MISSING" -eq 0 ] || return 1
  name=$(require .supabase.name)
  if [ -n "${SUPABASE_ACCESS_TOKEN:-}" ]; then
    if [ "$mode" = ensure ]; then
      info=$(supabase-project ensure "$ENV_SOURCE") || status=$?
    else
      info=$(project_show) || status=$?
    fi
  elif [ "$DRY_RUN" -eq 1 ]; then
    status=3
  else
    die "SUPABASE_ACCESS_TOKEN is not set"
  fi

  case "$status:$DRY_RUN:$CHECK" in
    0:*) ;;
    3:1:*)
      note "supabase: ${name} not looked up; building against https://dry-run.supabase.co"
      info='{"ref": "dry-run", "url": "https://dry-run.supabase.co", "anon_key": "dry-run"}'
      ;;
    3:0:1)
      PROJECT_MISSING=1
      drift "supabase: project ${name} is missing" || true
      return 1
      ;;
    3:*)
      if [ "$PLAN" -eq 1 ]; then
        ref=$(jq -r '.supabase.ref // empty' "$ENV_FILE")
        [ -z "$ref" ] ||
          die "supabase: ${name}'s pinned project ${ref} does not exist"
        die "supabase: there is no project ${name} yet; the supabase step creates it"
      fi
      PROJECT_MISSING=1
      drift "supabase: project ${name} is missing" || true
      return 1
      ;;
    *) die "supabase: could not look up the project ${name}" ;;
  esac

  SUPABASE_REF=$(jq -r .ref <<<"$info")
  SUPABASE_URL=$(jq -r .url <<<"$info")
  SUPABASE_ANON_KEY=$(jq -r '.anon_key // empty' <<<"$info")
  SUPABASE_POOLER=$(jq -r '.pooler // empty' <<<"$info")
  [ -n "$SUPABASE_ANON_KEY" ] || die "supabase: ${name} has no anon or publishable key yet"
  if [ "$SUPABASE_REF" != dry-run ]; then
    note "supabase: ${name} is ${SUPABASE_REF} ($(jq -r '"\(.status), \(.region)"' <<<"$info"))"
    if [ "$(jq -r .region <<<"$info")" != "$(require .supabase.region)" ]; then
      if [ "$CHECK" -eq 1 ]; then
        drift "supabase: ${name} is in $(jq -r .region <<<"$info"), not $(require .supabase.region); a project cannot move" ||
          true
      else
        die "supabase: ${name} is in $(jq -r .region <<<"$info"), not $(require .supabase.region); a project cannot move"
      fi
    fi
  fi

  jq --arg url "$SUPABASE_URL" \
    'walk(if type == "string" then gsub("\\{supabase_url\\}"; $url) else . end)' \
    "$ENV_FILE" >"$WORK/environment.expanded.json"
  ENV_FILE="$WORK/environment.expanded.json"
}

# Sends the fields of $3 that differ from what $2 reports back to $2.
# Settings the environment file leaves out are not managed; redirect URLs
# compare as a set.
converge() {
  local label=$1 path=$2 want=$3 have changed
  have=$(management_read supabase "$path") || exit 1
  changed=$(jq -c --argjson want "$want" '
    def norm($k): if $k == "uri_allow_list" then (. // "" | split(",") | map(select(. != "")) | sort) else . end;
    . as $have | $want
    | with_entries(.key as $k | select((.value | norm($k)) != ($have[$k] | norm($k))))' <<<"$have")
  if [ "$changed" = '{}' ]; then
    note "supabase: ${label} up to date"
    return
  fi
  drift "supabase: ${label}: $(jq -r --argjson have "$have" '
    def urls: . // "" | split(",") | map(select(. != ""));
    def delta($want; $had):
      ($want - $had | map("+" + .)) + ($had - $want | map("-" + .)) | join(" ");
    to_entries
    | map(if .key == "uri_allow_list"
        then "uri_allow_list (" + delta(.value | urls; $have.uri_allow_list | urls) + ")"
        else .key end)
    | join(", ")' <<<"$changed") differ" || return 0
  if jq -e 'keys | any(startswith("smtp_"))' <<<"$changed" >/dev/null; then
    [ -n "${SUPABASE_SMTP_PASS:-}" ] || die "supabase: SMTP differs and SUPABASE_SMTP_PASS is not set"
    changed=$(jq -c --arg p "$SUPABASE_SMTP_PASS" '. + {smtp_pass: $p}' <<<"$changed")
  fi
  management supabase PATCH "$path" "$changed" >/dev/null ||
    die "supabase: could not set ${label}"
  changed=""
  note "supabase: ${label} set"
}

supabase_settings() {
  converge "Data API config" "/projects/${SUPABASE_REF}/postgrest" \
    "$(jq -c '.supabase.api | {max_rows, db_schema: (.schemas | join(","))}' "$ENV_FILE")"
  converge "Storage config" "/projects/${SUPABASE_REF}/config/storage" \
    "$(jq -c '{fileSizeLimit: .supabase.storage.file_size_limit}' "$ENV_FILE")"
  # The origin is always a valid redirect.
  converge "Auth config" "/projects/${SUPABASE_REF}/config/auth" "$(jq -c '
    {site_url: .auth.site_url,
     uri_allow_list: (.auth.redirect_urls + [.origin + "/**"] | unique | join(","))}
    + (.auth.smtp // {} | with_entries(.key = "smtp_" + .key))
    + (if .auth.rate_limit_email_sent then {rate_limit_email_sent: .auth.rate_limit_email_sent} else {} end)' "$ENV_FILE")"
}

# Migrations and seeds of the committed database tree, through the pooler in
# session mode (5432), which migrations need. The CLI records each seed's hash
# and runs a seed again only when its content changes.
db_push() {
  # Supavisor's transaction pooler shares backends between clients, colliding
  # pgx's prepared statements; its session pooler keeps one backend per client.
  PGPASSWORD="$SUPABASE_DB_PASSWORD" supabase db push --yes --include-seed \
    --workdir "$WORK/src/database" \
    --db-url "postgresql://postgres.${SUPABASE_REF}@${SUPABASE_POOLER%:*}:5432/postgres" "$@" 2>&1
}

pending_seeds() {
  local out
  out=$(db_push --dry-run) || { printf '%s\n' "$out" >&2; return 1; }
  printf '%s\n' "$out" |
    awk '/^Would seed/ { on = 1; next } on && sub(/^ *• /, "") { print; next } { on = 0 }'
}

# Pending migrations are those of the committed database tree the project's
# history lacks. Pending seeds are those a `db push --dry-run` names, or, under
# --plan, whose recorded hash differs: the CLI keeps that record in its own
# schema, out of reach of the Management API.
seeds_tag() {
  git ls-tree -r HEAD -- database/supabase/seeds | sha256sum | cut -c1-16
}

supabase_migrations() {
  local src="$WORK/src/database" here applied unknown pending seeds history
  [ -n "$SUPABASE_POOLER" ] || [ "$PLAN" -eq 1 ] ||
    die "supabase: ${SUPABASE_REF} reports no pooler"
  extract database
  here=$(find "$src/supabase/migrations" -maxdepth 1 -name '*.sql' -exec basename {} \; |
    sed -n 's/^\([0-9][0-9]*\)_.*\.sql$/\1/p' | sort)
  # An unreadable history is not an empty one: it would read as every migration
  # pending and as migrations database/ lacks.
  history=$(management_read supabase "/projects/${SUPABASE_REF}/database/migrations") || exit 1
  applied=$(jq -r '.[].version' <<<"$history" | sort) || exit 1
  unknown=$(comm -13 <(printf '%s\n' "$here") <(printf '%s\n' "$applied") | grep . || true)
  [ -z "$unknown" ] ||
    die "supabase: the project has migrations database/ lacks: $(printf '%s' "$unknown" | tr '\n' ' ')"
  pending=$(comm -23 <(printf '%s\n' "$here") <(printf '%s\n' "$applied") | grep . || true)
  [ -z "$pending" ] || drift "supabase: migrations pending: $(printf '%s' "$pending" | tr '\n' ' ')" || true
  if [ "$PLAN" -eq 1 ]; then
    state_get supabase
    [ "$(jq -r '.seeds // empty' <<<"$STATE")" = "$(seeds_tag)" ] ||
      drift "supabase: seeds differ from the last deploy ($(seeds_tag))" || true
    return 0
  fi
  [ -n "${SUPABASE_DB_PASSWORD:-}" ] || die "supabase: SUPABASE_DB_PASSWORD is not set"
  seeds=$(pending_seeds) || die "supabase: could not compare the seeds"
  [ -z "$seeds" ] || drift "supabase: seeds pending: $(printf '%s' "$seeds" | tr '\n' ' ')" || true
  if [ -z "$pending$seeds" ]; then
    note "supabase: migrations and seeds up to date ($(printf '%s\n' "$applied" | grep -c .) migrations applied)"
    [ "$CHECK" -eq 1 ] || state_put supabase "$(jq -cn --arg seeds "$(seeds_tag)" '{seeds: $seeds}')" || true
    return 0
  fi
  [ "$CHECK" -eq 0 ] || return 0

  db_push >&2 || die "supabase: db push failed"
  history=$(management_read supabase "/projects/${SUPABASE_REF}/database/migrations") || exit 1
  applied=$(jq -r '.[].version' <<<"$history" | sort) || exit 1
  [ -z "$(comm -23 <(printf '%s\n' "$here") <(printf '%s\n' "$applied") | grep . || true)" ] ||
    die "supabase: migrations still pending after db push"
  [ -z "$(pending_seeds)" ] || die "supabase: seeds still pending after db push"
  state_put supabase "$(jq -cn --arg seeds "$(seeds_tag)" '{seeds: $seeds}')" || true
  note "supabase: migrations and seeds applied"
}

# The REST API's OpenAPI description, public for hosted readers; Supabase
# serves it to secret keys only.
supabase_api_docs() {
  local object="docs/rest-api.json" status=0
  secret_key
  request supabase "Supabase REST API" GET / "" \
    -H @<(key_headers "$SUPABASE_SECRET_KEY") "${SUPABASE_URL}/rest/v1/" || exit 1
  jq --arg host "${SUPABASE_URL#*://}" --arg scheme "${SUPABASE_URL%%://*}" \
    -f "$API_DOCS_JQ" "$WORK/http.body" >"$WORK/rest-api.json" ||
    die "supabase: could not read the REST API's description"

  storage_get supabase "/object/authenticated/${object}" 404 >/dev/null || status=$?
  case $status in
    0)
      cmp -s "$WORK/http.body" "$WORK/rest-api.json" && {
        note "supabase: API docs up to date"
        return
      }
      ;;
    3) ;; # nothing published yet
    *) exit 1 ;;
  esac
  drift "supabase: API docs at ${object} differ" || return 0

  request supabase "Supabase Storage" POST "/object/${object}" "" \
    -H @<(key_headers "$SUPABASE_SECRET_KEY") \
    -H 'Content-Type: application/json' -H 'x-upsert: true' -H 'Cache-Control: max-age=60' \
    --data-binary "@$WORK/rest-api.json" "${SUPABASE_URL}/storage/v1/object/${object}" ||
    die "supabase: could not publish ${object}"
  note "supabase: API docs published at ${SUPABASE_URL}/storage/v1/object/public/${object}"
}

# Declared buckets are created or brought in line; undeclared ones are
# reported and left alone.
supabase_buckets() {
  local have bucket id current changed
  secret_key
  have=$(storage_get supabase /bucket) || exit 1
  while read -r bucket; do
    id=$(jq -r .name <<<"$bucket")
    current=$(jq -c --arg id "$id" 'map(select(.id == $id)) | first // empty' <<<"$have")
    if [ -z "$current" ]; then
      drift "supabase: bucket ${id} is missing" || continue
      storage supabase POST /bucket "$(jq -c '{id: .name} + .' <<<"$bucket")" >/dev/null ||
        die "supabase: could not create bucket ${id}"
      note "supabase: bucket ${id} created"
      continue
    fi
    changed=$(jq -c --argjson have "$current" 'del(.name) | with_entries(select(.value != $have[.key]))' <<<"$bucket")
    if [ "$changed" = '{}' ]; then
      note "supabase: bucket ${id} up to date"
      continue
    fi
    drift "supabase: bucket ${id}: $(jq -r 'keys | join(", ")' <<<"$changed") differ" || continue
    storage supabase PUT "/bucket/${id}" "$(jq -c --argjson have "$current" \
      '{public: $have.public} + del(.name)' <<<"$bucket")" >/dev/null ||
      die "supabase: could not update bucket ${id}"
    note "supabase: bucket ${id} set"
  done < <(jq -c '.supabase.buckets[]' "$ENV_FILE")

  jq -r --argjson declared "$(jq -c '[.supabase.buckets[].name]' "$ENV_FILE")" \
    '.[].id | select(. as $id | $declared | index($id) | not)' <<<"$have" |
    while read -r id; do
      note "supabase: bucket ${id} is not declared; left alone"
    done
}

do_supabase() {
  if [ "$DRY_RUN" -eq 1 ]; then
    project
    note "supabase: would converge $(require .supabase.name) (${SUPABASE_REF}) in $(require .supabase.region):"
    jq '{api: .supabase.api, storage: .supabase.storage, buckets: .supabase.buckets,
         auth: {site_url: .auth.site_url, redirect_urls: (.auth.redirect_urls + [.origin + "/**"] | unique),
                smtp: (.auth.smtp // null), rate_limit_email_sent: (.auth.rate_limit_email_sent // null)}}' "$ENV_FILE"
    note "supabase: would apply pending migrations and seeds, and publish docs/rest-api.json"
    return
  fi

  if [ "$CHECK" -eq 1 ] || [ "$PLAN" -eq 1 ]; then
    project || return 0
  else
    project ensure
  fi
  supabase_settings
  supabase_migrations
  supabase_buckets
  supabase_api_docs
}

# The rendered Auth emails are a Go build over these sources, so --plan hashes
# the sources rather than the rendered templates.
auth_tag() {
  git ls-tree -r HEAD -- nix/supabase/mail-templates nix/supabase/mail-templates.go \
    nix/supabase/mail-templates.nix | sha256sum | cut -c1-16
}

do_auth() {
  project || return 0
  if [ "$DRY_RUN" -eq 1 ]; then
    note "auth: would push $(jq 'length' "$MAIL_TEMPLATES/auth.json") rendered Auth email fields to ${SUPABASE_REF}"
    return
  fi

  if [ "$CHECK" -eq 1 ]; then
    if mail-templates diff "$SUPABASE_REF" >/dev/null; then
      note "auth: email templates up to date"
    else
      drift "auth: email templates differ" || true
    fi
    return
  fi
  if [ "$PLAN" -eq 1 ]; then
    state_get auth
    [ "$(jq -r '.templates // empty' <<<"$STATE")" = "$(auth_tag)" ] ||
      drift "auth: email templates differ from the last deploy ($(auth_tag))" || true
    return
  fi
  mail-templates push "$SUPABASE_REF"
  state_put auth "$(jq -cn --arg templates "$(auth_tag)" '{templates: $templates}')" || true
}

# Sets WORKERS_CTX, once: the committed tree the workers image is built from,
# never the working copy. .revisions/<name> is the last commit to touch each
# service, which is what its /commit endpoint reports. Its stdout is hashed by
# inputs_tag, through workers_source, so it reports on stderr.
workers_context() {
  [ -z "$WORKERS_CTX" ] || return 0
  local ctx="$WORK/workers-context" name sha
  if [ -n "$(git status --porcelain --untracked-files=no -- paver workers)" ]; then
    printf 'eae-deploy: warning: uncommitted changes under paver or workers are not deployed\n' >&2
  fi
  mkdir -p "$ctx/.revisions"
  git archive HEAD | tar -x -C "$ctx"
  sha=$(git log -1 --format=%h HEAD -- paver)
  printf '%s' "$sha" >"$ctx/.revisions/paver"
  printf 'eae-deploy: workers: paver is %s\n' "$sha" >&2
  WORKERS_CTX=$ctx
}

# The trees the image is built from and the revision each service reports;
# the workers tag changes whenever any of them does.
workers_source() {
  local name tree revision
  workers_context
  for name in paver workers; do
    tree=$(git rev-parse "HEAD:${name}")
    revision=$(cat "${WORKERS_CTX}/.revisions/${name}" 2>/dev/null || true)
    printf '%s %s %s\n' "$name" "$tree" "$revision"
  done
}

# Builds the image on Fly's remote builder and pushes it as
# registry.fly.io/<app>:<tag>. The builder keeps its layers between builds, so
# only what changed is built and uploaded again.
push_workers_image() {
  local app=$1 tag=$2
  note "workers: building registry.fly.io/${app}:${tag} on Fly's remote builder"
  (cd "$WORKERS_CTX" &&
    flyctl deploy --build-only --push --remote-only \
      --app "$app" --config fly.json \
      --dockerfile workers/Dockerfile --ignorefile workers/.dockerignore \
      --image-label "$tag" \
      --build-arg "PAVER_COMMIT_SHA=$(cat .revisions/paver)") ||
    die "workers: could not build and push registry.fly.io/${app}:${tag}"
}

# The Machines of app $1 as the Machines API reports them; none of them is
# started or listed through flyctl. A failure is an error: none of the callers
# has yet read the 404 that would mean the app is gone.
fly_machines() {
  request workers "Fly Machines API" GET "/apps/$1/machines" "" \
    -H @<(bearer "$FLY_API_TOKEN") "${MACHINES_API}/apps/$1/machines" || return 1
  jq -c 'if type == "array" then .
    elif (.machines | type) == "array" then .machines
    else error("not a list of Machines") end' "$WORK/http.body"
}

# What differs between app $1's Machines and tag $2, one line each: nothing
# when its one Machine runs the tag with the declared region and size.
workers_differences() {
  local app=$1 want=$2 region size memory machines
  region=$(require .workers.fly.region)
  size=$(require .workers.fly.vm_size)
  memory=$(require .workers.fly.memory)
  machines=$(fly_machines "$app") || exit 1
  jq -r --arg region "$region" --arg size "$size" --arg memory "$memory" --arg want "$want" \
    --arg updated "$FEATURE_BRANCH_UPDATED" --argjson feature_branch "$FEATURE_BRANCH" --argjson check "$CHECK" '
    def mb: ascii_downcase | capture("^(?<n>[0-9]+)(?<u>gb|mb)$")
      | (.n | tonumber) * (if .u == "gb" then 1024 else 1 end);
    ($size | capture("^(?<kind>shared|performance)(-cpu)?-(?<cpus>[0-9]+)x$")) as $vm
    | if length == 0 then "no Machine"
      elif length > 1 then "\(length) Machines, not one"
      else .[0] | [
        (select(.region != $region) | "region \(.region), not \($region)"),
        (select(.config.guest.cpu_kind != $vm.kind or .config.guest.cpus != ($vm.cpus | tonumber))
          | "size \(.config.guest.cpu_kind) \(.config.guest.cpus)x, not \($size)"),
        (select(.config.guest.memory_mb != ($memory | mb)) | "memory \(.config.guest.memory_mb)MB, not \($memory)"),
        (select(.config.env.EAE_INPUTS != $want) | "runs \(.config.env.EAE_INPUTS // "untagged"), this tree builds \($want)"),
        (select($feature_branch == 1 and $check == 0 and .config.env.EAE_FEATURE_BRANCH_UPDATED != $updated)
          | "recording this feature-branch deployment")
      ] | .[] end' <<<"$machines" || die "workers: could not read the Machines of ${app}"
}

# Whether app $1 exists. The Machines API's own 404 is the only answer that
# says it does not: an expired token says nothing about the app, and the path
# that reads absence creates.
fly_app_exists() {
  request workers "Fly Machines API" GET "/apps/$1" 404 \
    -H @<(bearer "$FLY_API_TOKEN") "${MACHINES_API}/apps/$1" || exit 1
  [ "$HTTP_STATUS" != 404 ]
}

# Names and digests of app $1's secrets, sorted by name, from Fly's GraphQL
# API; a digest changes with its value. Exit 3 when Fly says the app does not
# exist.
fly_digests() {
  local app=$1 payload
  payload=$(jq -cn --arg app "$app" \
    '{query: "query ($appName: String!) { app(name: $appName) { name secrets { name digest } } }",
      variables: {appName: $app}}')
  request workers "Fly GraphQL API" POST /graphql "" \
    -H @<(printf 'Authorization: %s\n' "$FLY_API_TOKEN") \
    -H 'Content-Type: application/json' \
    --data-binary @- "$FLY_GRAPHQL_API" <<<"$payload" || return 1
  if jq -e '(.errors // []) | length > 0' "$WORK/http.body" >/dev/null 2>&1; then
    if jq -e '(.data | type == "object") and (.data.app == null)
      and ([.errors[].message // ""] | all(test("Could not find App")))' \
      "$WORK/http.body" >/dev/null 2>&1; then
      return 3
    fi
    http_fail workers "Fly GraphQL API" POST /graphql
    return 1
  fi
  if ! jq -e 'type == "object" and has("data")' "$WORK/http.body" >/dev/null 2>&1; then
    http_fail workers "Fly GraphQL API" POST /graphql
    return 1
  fi
  if jq -e '.data.app == null' "$WORK/http.body" >/dev/null 2>&1; then
    return 3
  fi
  if ! jq -e '(.data.app | type) == "object" and (.data.app.secrets | type) == "array"' \
    "$WORK/http.body" >/dev/null 2>&1; then
    http_fail workers "Fly GraphQL API" POST /graphql
    return 1
  fi
  jq -c '.data.app.secrets | map({Name: .name, Digest: .digest}) | sort_by(.Name)' \
    "$WORK/http.body" || return 1
}

# The credentials of external bucket $1 come from PAVER_BUCKET_<NAME>_KEY
# and PAVER_BUCKET_<NAME>_SECRET.
bucket_credentials() {
  local var
  var="PAVER_BUCKET_$(printf '%s' "$1" | tr '[:lower:]' '[:upper:]' | tr -c '[:alnum:]' '_')"
  printf '%s %s_KEY %s_SECRET' "$var" "$var" "$var"
}

# Signs a one-key listing of the bucket's directory. Keys that sign but may
# not list are accepted with a warning: paver only ever presigns PUTs.
verify_external_bucket() {
  local bucket=$1 key=$2 secret=$3 name host region directory status code
  name=$(jq -r .name <<<"$bucket")
  region=$(jq -r .region <<<"$bucket")
  directory=$(jq -r '.directory // ""' <<<"$bucket")
  host="$(jq -r .bucket <<<"$bucket").s3.${region}.$(jq -r .provider <<<"$bucket" | sed 's/^s3\.//')"
  status=$(curl -sS -o "$WORK/bucket-check.out" -w '%{http_code}' \
    --aws-sigv4 "aws:amz:${region}:s3" --config <(curl_user "$key" "$secret") \
    -H 'x-amz-content-sha256: e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855' \
    "https://${host}/?list-type=2&max-keys=1&prefix=${directory%/}/") ||
    die "workers: bucket ${name}: request failed"
  code=$(sed -n 's:.*<Code>\(.*\)</Code>.*:\1:p' "$WORK/bucket-check.out" | head -1)
  case "$status:$code" in
    200:*) note "workers: bucket ${name} (${host}) reachable" ;;
    403:AccessDenied)
      printf 'eae-deploy: warning: bucket %s: the keys sign but may not list %s; writes are unverified\n' \
        "$name" "$host" >&2
      ;;
    *) die "workers: bucket ${name} (${host}): HTTP ${status} ${code}" ;;
  esac
}

# One line of `flyctl secrets import`, which reads stdin, keeping the value off
# the command line. Its parser keeps a value verbatim unless it spans lines,
# is empty, starts with a space or a quote, or has a # after an even number of
# quotes; those are refused rather than altered.
fly_secret() {
  local before=${2%%#*} quotes
  quotes=${before//[^\"]/}
  case $2 in '' | ' '* | '"'* | *$'\n'* | *$'\r'*) return 1 ;; esac
  if [ "$before" != "$2" ] && [ $((${#quotes} % 2)) -eq 0 ]; then
    return 1
  fi
  printf '%s=%s\n' "$1" "$2"
}

# workers.external_buckets with their credentials, as paver's buckets file
# takes them. Under a dry run the credentials are left out, and under --plan
# the bucket is not tried: the plan only needs the values to hash them.
external_buckets() {
  local bucket name var key_var secret_var all="[]"
  while read -r bucket; do
    name=$(jq -r .name <<<"$bucket")
    read -r var key_var secret_var <<<"$(bucket_credentials "$name")"
    if [ "$DRY_RUN" -eq 1 ]; then
      all=$(jq -c --argjson b "$bucket" '. + [$b | del(.geography)]' <<<"$all")
      continue
    fi
    [ -n "${!key_var:-}" ] && [ -n "${!secret_var:-}" ] ||
      die "workers: bucket ${name} needs ${key_var} and ${secret_var}"
    # stdout is the JSON this returns.
    [ "$PLAN" -eq 1 ] || verify_external_bucket "$bucket" "${!key_var}" "${!secret_var}" >&2
    # jq reads them from its environment, and its errors could echo them.
    all=$(BUCKET_KEY=${!key_var} BUCKET_SECRET=${!secret_var} jq -c --argjson b "$bucket" \
      '. + [$b | del(.geography) + {key: $ENV.BUCKET_KEY, secret: $ENV.BUCKET_SECRET}]' \
      <<<"$all" 2>/dev/null) || die "workers: could not add bucket ${name}"
  done < <(jq -c '.workers.external_buckets // [] | .[]' "$ENV_FILE")
  printf '%s' "$all"
}

# The secrets a workers deploy imports, as the lines flyctl reads on stdin.
workers_secret_lines() {
  local external
  external=$(external_buckets)
  fly_secret SUPABASE_SECRET_KEY "$SUPABASE_SECRET_KEY" &&
    fly_secret PAVER_EXTERNAL_BUCKETS "$external"
}

# Fly keeps secret values out of the Machines API's reach, so a deploy records
# a hash of what it imported and --plan and --check compare that.
workers_secrets_tag() {
  printf '%s' "$1" | sha256sum | cut -c1-16
}

# Machine state from the Fly API; the Machine is not started.
check_workers() {
  local app want tag differences difference bucket name var key_var secret_var recorded
  local digests recorded_digests fly_status=0
  [ -n "${FLY_API_TOKEN:-}" ] || die "workers: FLY_API_TOKEN is not set"
  project || return 0
  app=$(require .workers.fly.app)
  want=$(inputs_tag workers)

  if ! fly_app_exists "$app"; then
    drift "workers: Fly app ${app} is missing" || true
    return 0
  fi
  differences=$(workers_differences "$app" "$want")
  if [ -z "$differences" ]; then
    note "workers: ${app} is up to date (${want})"
  fi
  while read -r difference; do
    [ -z "$difference" ] || drift "workers: ${app}: ${difference}" || true
  done <<<"$differences"

  secret_key
  tag=$(workers_secrets_tag "$(workers_secret_lines)")
  state_get workers
  recorded=$(jq -r '.secrets // empty' <<<"$STATE")
  [ "$recorded" = "$tag" ] ||
    drift "workers: ${app}: secrets differ from the last deploy (${tag}) recorded ${recorded:-nothing}" || true

  digests=$(fly_digests "$app") || fly_status=$?
  case $fly_status in
    0) ;;
    3)
      drift "workers: Fly app ${app} is missing" || true
      return 0
      ;;
    *) exit 1 ;;
  esac
  recorded_digests=$(jq -c '.digests // empty' <<<"$STATE")
  [ "$recorded_digests" = "$digests" ] ||
    drift "workers: ${app}: Fly secrets differ from the last deploy" || true

  [ "$PLAN" -eq 0 ] || return 0
  while read -r bucket; do    name=$(jq -r .name <<<"$bucket")
    read -r var key_var secret_var <<<"$(bucket_credentials "$name")"
    if [ -n "${!key_var:-}" ] && [ -n "${!secret_var:-}" ]; then
      verify_external_bucket "$bucket" "${!key_var}" "${!secret_var}"
    else
      note "workers: bucket ${name} not verified (${key_var} is not set)"
    fi
  done < <(jq -c '.workers.external_buckets // [] | .[]' "$ENV_FILE")
}

do_workers() {
  local app org region want config differences external secrets secret_tag before after
  project
  app=$(require .workers.fly.app)
  org=$(require .workers.fly.org)
  region=$(require .workers.fly.region)
  WORKERS_ORIGIN="https://${app}.fly.dev"

  workers_context
  want=$(inputs_tag workers)
  config="$WORKERS_CTX/fly.json"
  jq -n \
    --arg app "$app" --arg region "$region" \
    --arg size "$(require .workers.fly.vm_size)" --arg memory "$(require .workers.fly.memory)" \
    --arg url "$SUPABASE_URL" --arg anon "$SUPABASE_ANON_KEY" \
    --arg idle "$(require .workers.idle)" \
    --arg inputs "$want" \
    --arg ticket "$ENV_NAME" --arg updated "$FEATURE_BRANCH_UPDATED" --argjson feature_branch "$FEATURE_BRANCH" \
    --argjson env "$(jq -c .workers "$ENV_FILE")" \
    '{app: $app, primary_region: $region,
      env: {
        EAE_INPUTS: $inputs,
        SUPABASE_URL: $url, SUPABASE_ANON_KEY: $anon, WORKERS_IDLE: $idle,
        PAVER_BUCKETS: ($env.paver_buckets | tojson),
        PAVER_ORIGINS: ($env.origins | join(","))
      } + (if $feature_branch == 1 then {EAE_FEATURE_BRANCH: $ticket, EAE_FEATURE_BRANCH_UPDATED: $updated} else {} end),
      http_service: {
        internal_port: 8080, force_https: true,
        auto_stop_machines: "off", auto_start_machines: true, min_machines_running: 0,
        checks: [{grace_period: "60s", interval: "30s", timeout: "5s", method: "GET", path: "/healthz"}]
      },
      restart: [{policy: "on-failure", retries: 3}],
      kill_timeout: "30s",
      vm: [{size: $size, memory: $memory}]}' >"$config"

  if [ "$DRY_RUN" -eq 1 ]; then
    printf '\nworkers fly.json\n'
    jq . "$config"
    printf '\nworkers PAVER_EXTERNAL_BUCKETS (credentials from the environment)\n'
    external_buckets | jq .
    return
  fi

  [ -n "${FLY_API_TOKEN:-}" ] || die "workers: FLY_API_TOKEN is not set"
  [ -n "${SUPABASE_ACCESS_TOKEN:-}" ] || die "workers: SUPABASE_ACCESS_TOKEN is not set"

  if ! fly_app_exists "$app"; then
    flyctl apps create "$app" --org "$org" >/dev/null || die "workers: could not create Fly app ${app}"
    note "workers: created the Fly app ${app}"
  fi
  if [ "$FORCE" -eq 1 ]; then
    differences="--force"
  else
    differences=$(workers_differences "$app" "$want")
  fi

  external=$(external_buckets)
  jq -e 'type == "array"' <<<"$external" >/dev/null 2>&1 ||
    die "workers: the external bucket list is not a JSON array"
  secret_key
  # PAVER_EXTERNAL_BUCKETS is the whole list, so a bucket dropped from the
  # file loses its credentials too.
  note "workers: setting Fly secrets on ${app}"
  secrets=$(workers_secret_lines) ||
    die "workers: a secret has a form Fly's import would alter"
  secret_tag=$(workers_secrets_tag "$secrets")
  external=""
  before=$(fly_digests "$app") || die "workers: could not list Fly's secrets"
  # Staged secrets are not applied reliably when a new app's first deploy
  # rolls a Machine at the same time, so a deploy gets them set outright.
  # Fly's errors can echo the values they reject, so none of its output shows.
  if [ -n "$differences" ]; then
    printf '%s\n' "$secrets" | flyctl secrets import --app "$app" --detach >/dev/null 2>&1
  else
    printf '%s\n' "$secrets" | flyctl secrets import --app "$app" --stage >/dev/null 2>&1
  fi || die "workers: Fly refused its secrets"
  secrets=""
  after=$(fly_digests "$app") || die "workers: could not list Fly's secrets"
  # Never roll a Machine until both secrets have landed.
  jq -e 'map(.Name) as $names | ["SUPABASE_SECRET_KEY", "PAVER_EXTERNAL_BUCKETS"]
    | all(. as $name | $names | index($name) != null)' <<<"$after" >/dev/null ||
    die "workers: Fly did not store SUPABASE_SECRET_KEY and PAVER_EXTERNAL_BUCKETS"

  if [ -n "$differences" ]; then
    note "workers: ${app}: ${differences//$'\n'/; }"
    push_workers_image "$app" "$want"
    note "workers: deploying registry.fly.io/${app}:${want}"
    flyctl deploy --config "$config" --app "$app" --image "registry.fly.io/${app}:${want}" \
      --ha=false --yes --wait-timeout 10m || die "workers: Fly deploy failed for ${app}"
    DEPLOYED+=(workers)
  elif [ "$before" != "$after" ]; then
    note "workers: ${app} already runs ${want}; restarting it with its changed secrets"
    flyctl secrets deploy --app "$app" --detach || die "workers: could not restart ${app}"
    DEPLOYED+=(workers)
  else
    note "workers: ${app} already runs ${want} with these secrets; not built again"
  fi
  state_put workers "$(jq -cn --arg tag "$want" --arg secrets "$secret_tag" \
    --argjson digests "$after" \
    '{tag: $tag, secrets: $secrets, digests: $digests}')" || true
}

down_external_buckets() {
  local buckets
  buckets=$(jq -r '(.workers.external_buckets // [])
    | if length == 0 then "none" else map("\(.name) (\(.bucket))") | join(", ") end' "$ENV_SOURCE")
  note "down: external buckets left untouched: ${buckets}"
}

down_cloudflare() {
  local names scripts domains zones routes name id hostname zone pattern
  names=$(jq -nc --arg n "$CF_NAME" '[$n] + ["common", "login", "website", "tool", "admin" | $n + "-" + .]')
  scripts=$(cloudflare_scripts down) || exit 1
  domains=$(cloudflare down "/accounts/${CF_ACCOUNT}/workers/domains") || exit 1

  # Detach only hostnames owned by this environment's Workers.
  while IFS=$'\t' read -r id hostname; do
    [ -n "$id" ] || continue
    cloudflare_mutation down DELETE "/accounts/${CF_ACCOUNT}/workers/domains/${id}" >/dev/null ||
      die "down: could not detach custom domain ${hostname}"
    note "down: detached custom domain ${hostname}"
  done < <(jq -r --argjson names "$names" \
    '.[] | select(.service as $s | $names | index($s)) | [.id, .hostname] | @tsv' <<<"$domains")

  # Script listings name their regular routes, but route deletion is zonal.
  if jq -e 'any(.[]; (.routes // []) | length > 0)' <<<"$scripts" >/dev/null; then
    zones=$(cloudflare down "/zones?per_page=50") || exit 1
    while read -r zone; do
      [ -n "$zone" ] || continue
      routes=$(cloudflare down "/zones/${zone}/workers/routes") || exit 1
      while IFS=$'\t' read -r id pattern; do
        [ -n "$id" ] || continue
        cloudflare_mutation down DELETE "/zones/${zone}/workers/routes/${id}" >/dev/null ||
          die "down: could not delete route ${pattern}"
        note "down: deleted route ${pattern}"
      done < <(jq -r --argjson names "$names" \
        '.[] | select(.script as $s | $names | index($s)) | [.id, .pattern] | @tsv' <<<"$routes")
    done < <(jq -r '.[].id' <<<"$zones")
  fi

  # Router first, so its service bindings are gone before the app Workers.
  for name in $(jq -r '.[]' <<<"$names"); do
    if jq -e --arg n "$name" 'any(.[]; .id == $n)' <<<"$scripts" >/dev/null; then
      cloudflare_mutation down DELETE "/accounts/${CF_ACCOUNT}/workers/scripts/${name}" >/dev/null ||
        die "down: could not delete Worker ${name}"
      note "down: deleted Worker ${name}"
    else
      note "down: Worker ${name} is already absent"
    fi
  done
}

down_fly() {
  local app
  app=$(require .workers.fly.app)
  if fly_app_exists "$app"; then
    flyctl apps destroy "$app" --yes >/dev/null || die "down: could not delete Fly app ${app}"
    note "down: deleted Fly app ${app}"
  else
    note "down: Fly app ${app} is already absent"
  fi
}

down_supabase() {
  local name info status=0 ref
  name=$(require .supabase.name)
  info=$(supabase-project show "$ENV_SOURCE") || status=$?
  case $status in
    0)
      ref=$(jq -r .ref <<<"$info")
      management down DELETE "/projects/${ref}" >/dev/null ||
        die "down: could not delete Supabase project ${name}"
      note "down: deleted Supabase project ${name} (${ref})"
      ;;
    3) note "down: Supabase project ${name} is already absent" ;;
    *) die "down: could not look up Supabase project ${name}" ;;
  esac
}

do_down() {
  if [ "$DRY_RUN" -eq 1 ]; then
    note "down: would detach routes and delete Cloudflare Workers ${CF_NAME} and ${CF_NAME}-{common,login,website,tool,admin}"
    note "down: would delete Fly app $(require .workers.fly.app)"
    if [ "$FEATURE_BRANCH" -eq 1 ]; then
      note "down: staging's shared Supabase project and Storage are left unchanged"
    else
      note "down: would delete Supabase project $(require .supabase.name)"
    fi
    note "down: the account's workers.dev subdomain is left unchanged"
    down_external_buckets
    return
  fi

  local var
  for var in CLOUDFLARE_API_TOKEN FLY_API_TOKEN; do
    [ -n "${!var:-}" ] || die "down: ${var} is not set"
  done
  if [ "$FEATURE_BRANCH" -eq 0 ]; then
    [ -n "${SUPABASE_ACCESS_TOKEN:-}" ] || die "down: SUPABASE_ACCESS_TOKEN is not set"
  fi
  down_cloudflare
  down_fly
  if [ "$FEATURE_BRANCH" -eq 1 ]; then
    note "down: staging's shared Supabase project and Storage were left unchanged"
  else
    down_supabase
  fi
  note "down: the account's workers.dev subdomain was left unchanged"
  down_external_buckets
}

do_router() {
  if [ "$DRY_RUN" -eq 0 ]; then
    local conflicts
    conflicts=$(router_conflicts) || exit 1
    [ -z "$conflicts" ] || die "router: custom domains are attached to another Worker: ${conflicts}"
    reconcile_router_routes
  fi
  router_config
  deploy router
}

# A green deploy means the served bytes match this build, not that wrangler
# exited 0. Everything here is checked through whatever serves it: the Fly app
# by itself, and the site through the router, which is the only thing that
# routes /common to its Worker and only new once the router is deployed.
smoke() {
  local path code failed=0 tries=0 name want got manifest

  if deployed workers; then
    name=paver
    want=$(cat "$WORK/workers-context/.revisions/$name")
    tries=0
    note "smoke: waiting for ${WORKERS_ORIGIN}/${name} to run ${want} (up to 10 minutes)"
    until got=$(curl -fsS -m 30 "${WORKERS_ORIGIN}/${name}/commit" 2>/dev/null) &&
      [ "$got" = "$want" ]; do
      tries=$((tries + 1))
      [ "$tries" -lt 18 ] || break
      sleep 5
    done
    if [ "$got" = "$want" ]; then
      note "smoke: ${WORKERS_ORIGIN}/${name} runs ${want}"
    else
      printf 'eae-deploy: smoke: %s/%s/commit is "%s", not %s\n' \
        "$WORKERS_ORIGIN" "$name" "$got" "$want" >&2
      failed=1
    fi
  fi

  if deployed router; then
    # A new preview's workers.dev route can answer 404 briefly after the
    # router's first deploy. Give every route time to activate.
    manifest="${ORIGIN}/common/manifest.json?verify=$(date +%s)"
    tries=0
    until curl -fsS -m 10 "$manifest" -o "$WORK/served-manifest.json" 2>/dev/null; do
      tries=$((tries + 1))
      [ "$tries" -lt 18 ] || break
      sleep 10
    done
    if [ ! -s "$WORK/served-manifest.json" ]; then
      printf 'eae-deploy: smoke: %s does not answer\n' "$manifest" >&2
      failed=1
    elif deployed common && ! cmp -s "$STAGE/common/manifest.json" "$WORK/served-manifest.json"; then
      printf 'eae-deploy: smoke: %s does not match the build\n' "$manifest" >&2
      failed=1
    else
      note "smoke: ${manifest} served"
    fi

    for path in "/" "/login/" "/tool/s/" "/admin/"; do
      tries=0
      until code=$(curl -sSL -o /dev/null -w '%{http_code}' -m 10 \
        "${ORIGIN}${path}?verify=$(date +%s)" 2>/dev/null) && [ "$code" = 200 ]; do
        tries=$((tries + 1))
        [ "$tries" -lt 18 ] || break
        sleep 10
      done
      if [ "$code" = 200 ]; then
        note "smoke: ${ORIGIN}${path} 200"
      else
        printf 'eae-deploy: smoke: %s%s returned %s\n' "$ORIGIN" "$path" "$code" >&2
        failed=1
      fi
    done
  fi

  [ "$failed" -eq 0 ] || die "smoke checks failed"
}

if [ "$DOWN" -eq 1 ]; then
  do_down
  note "down: finished (${ENV_NAME})"
  exit 0
fi

# Which of the requested apps a deploy would change, decided app by app from
# what is live: every step that owns state reads it and reports what differs.
plan() {
  local app reason deploy='[]' reasons='{}' missing=""
  project || missing="the Supabase project $(require .supabase.name) is missing"
  for app in "${APPS[@]}"; do
    DRIFT=0
    DRIFT_NOTES=()
    if [ -n "$missing" ]; then
      drift "$missing" || true
    else
      case "$app" in
        setup | supabase | auth) "do_${app}" || true ;;
        workers) check_workers || true ;;
        *) check_cloudflare "$app" || true ;;
      esac
    fi
    if [ "$DRIFT" -eq 0 ]; then
      note "plan: ${app}: up to date"
      continue
    fi
    reason=$(printf '%s; ' "${DRIFT_NOTES[@]}")
    deploy=$(jq -c --arg a "$app" '. + [$a]' <<<"$deploy")
    reasons=$(jq -c --arg a "$app" --arg r "${reason%; }" '. + {($a): $r}' <<<"$reasons")
  done
  note "plan: $(jq -r 'length' <<<"$deploy") of ${#APPS[@]} apps need deploying"
  jq -n --argjson deploy "$deploy" --argjson reasons "$reasons" \
    '{deploy: $deploy, reasons: $reasons}' >&3
}

if [ "$PLAN" -eq 1 ]; then
  # Everything the plan prints is a note to the reader except its answer, which
  # plan writes to the stdout saved here as fd 3.
  exec 3>&1 1>&2
  plan
  exit 0
fi

# A step that fails stops the run. --check reports every difference instead.
for app in "${APPS[@]}"; do
  if [ "$CHECK" -eq 1 ]; then
    case "$app" in
      workers) check_workers ;;
      common | login | website | tool | admin | router) check_cloudflare "$app" ;;
      *) unchanged "$app" || "do_${app}" ;;
    esac || true
  elif ! unchanged "$app"; then
    "do_${app}"
  fi
done

if [ "$CHECK" -eq 1 ]; then
  if [ "$DRIFT" -eq 1 ]; then
    printf 'eae-deploy: drift: %s differs from %s\n' "$ENV_NAME" "$ENV_SOURCE" >&2
    exit 3
  fi
  note "check: ${ENV_NAME} matches ${ENV_SOURCE}"
  exit 0
fi

if [ "$DRY_RUN" -eq 0 ]; then
  smoke
fi

note "done: ${APPS[*]} (${ENV_NAME}); deployed: ${DEPLOYED[*]:-nothing}"
