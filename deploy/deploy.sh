# Deploys the website, the tool, admin and the router that fronts them to
# Cloudflare Workers Static Assets. Every input comes from
# environments/<environment>.json; CLOUDFLARE_API_TOKEN is the only
# secret and comes from the environment. See deploy/README.md.
#
# Nix prepends WEB_ASSETS: the store path of the built shared web assets.

COMPAT_DATE="2026-12-01"
API="https://api.cloudflare.com/client/v4"

usage() {
  cat >&2 <<'EOF'
usage: eae-deploy [--dry-run] <environment> <app>...

  apps: setup website tool admin router — always run in that order, or `all`.

  --dry-run  build and stage everything, print the generated wrangler configs
             and run `wrangler deploy --dry-run`; no token, no upload, no
             setup, no smoke checks.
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

DRY_RUN=0
ARGV=()
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    -h | --help) usage ;;
    -*) usage ;;
    *) ARGV+=("$arg") ;;
  esac
done

[ "${#ARGV[@]}" -ge 2 ] || usage

ENV_NAME="${ARGV[0]}"
REQUESTED=("${ARGV[@]:1}")

for want in "${REQUESTED[@]}"; do
  case "$want" in
    all | setup | website | tool | admin | router) ;;
    *) die "unknown app '$want' (setup, website, tool, admin, router or all)" ;;
  esac
done

APPS=()
for app in setup website tool admin router; do
  for want in "${REQUESTED[@]}"; do
    case "$want" in
      all | "$app")
        APPS+=("$app")
        break
        ;;
    esac
  done
done

ENV_FILE="$PWD/environments/${ENV_NAME}.json"
[ -f "$ENV_FILE" ] || die "no ${ENV_FILE} — run eae-deploy from the repository root"

# jq -e fails on a missing key; null and "" are refused too.
require() {
  local value
  value=$(jq -er "$1" "$ENV_FILE") || die "${ENV_FILE}: missing $1"
  if [ -z "$value" ]; then
    die "${ENV_FILE}: empty $1"
  fi
  printf '%s' "$value"
}

if [ "$DRY_RUN" -eq 0 ]; then
  [ -n "${CLOUDFLARE_API_TOKEN:-}" ] ||
    die "CLOUDFLARE_API_TOKEN is not set (see deploy/README.md)"
fi

CF_ACCOUNT=$(require .cloudflare.account_id)
CF_NAME=$(require .cloudflare.name)
ORIGIN=$(require .origin)
SUPABASE_URL="https://$(require .supabase.project_ref).supabase.co"
SUPABASE_ANON_KEY=$(require .supabase.anon_key)

export CLOUDFLARE_ACCOUNT_ID="$CF_ACCOUNT"
export WRANGLER_SEND_METRICS=false

# wrangler, npm and go all want a writable HOME under the sandbox.
WORK=$(mktemp -d "${TMPDIR:-/tmp}/eae-deploy.XXXXXX")
cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT

STAGE="$WORK/stage"
mkdir -p "$STAGE" "$WORK/home" "$WORK/xdg" "$WORK/src"

export HOME="$WORK/home"
export XDG_CONFIG_HOME="$WORK/xdg"
export WRANGLER_LOG_PATH="$WORK/wrangler.log"
export GOPATH="$WORK/go"
export GOCACHE="$WORK/go/cache"
export GOMODCACHE="$WORK/go/mod"
export GOFLAGS=-modcacherw

# Build from the committed tree, never the working copy.
extract() {
  local app=$1 sha
  sha=$(git -C "$app" rev-parse --short HEAD)
  if [ -n "$(git -C "$app" status --porcelain)" ]; then
    printf 'eae-deploy: warning: %s has uncommitted changes; deploying commit %s\n' \
      "$app" "$sha" >&2
  fi
  mkdir -p "$WORK/src/$app"
  git -C "$app" archive HEAD | tar -x -C "$WORK/src/$app"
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

deploy() {
  local app=$1
  local config="$WORK/${app}.wrangler.json"
  if [ "$DRY_RUN" -eq 1 ]; then
    printf '\n%s.wrangler.json\n' "$app"
    jq . "$config"
    wrangler deploy --config "$config" --dry-run
  else
    note "deploying ${app} (${WORK}/${app}.wrangler.json)"
    wrangler deploy --config "$config"
  fi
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

# The apps under their own path prefix, as the router forwards them unrepaired:
# /tool/s/ has to resolve to tool/s/index.html.
prefixed_root() {
  local app=$1 root="$WORK/assets/$1"
  mkdir -p "$root"
  cp -al "$STAGE/$app" "$root/$app"
  printf '%s' "$root"
}

staged() {
  printf 'eae-deploy: %s: %s files staged\n' "$1" \
    "$(find "$STAGE/$1" -type f | wc -l | tr -d ' ')"
}

do_setup() {
  local want current response
  want=$(require .cloudflare.workers_subdomain)
  if [ "$DRY_RUN" -eq 1 ]; then
    note "setup: would ensure the workers.dev subdomain is '${want}'"
    return
  fi

  # Never echo a body: only `success`, `errors` and the subdomain are read.
  call_result() {
    local body
    body=$(cat)
    if [ "$(printf '%s' "$body" | jq -r '.success')" != true ]; then
      printf '%s' "$body" |
        jq -r '"setup: " + (.errors // [] | map("\(.code) \(.message)") | join("; "))' >&2
      return 1
    fi
    printf '%s' "$body" | jq -r '.result.subdomain // empty'
  }

  call() {
    curl -sS -H "Authorization: Bearer ${CLOUDFLARE_API_TOKEN}" "$@" | call_result
  }

  # 10007: the account has no workers.dev subdomain yet.
  response=$(curl -sS -H "Authorization: Bearer ${CLOUDFLARE_API_TOKEN}" \
    "${API}/accounts/${CF_ACCOUNT}/workers/subdomain") ||
    die "setup: request to the Cloudflare API failed"
  if printf '%s' "$response" | jq -e '.errors // [] | any(.code == 10007)' >/dev/null; then
    current=""
  else
    current=$(printf '%s' "$response" | call_result) ||
      die "setup: could not read the account's workers.dev subdomain"
  fi

  if [ "$current" = "$want" ]; then
    note "setup: workers.dev subdomain already '${want}'"
    return
  fi
  if [ -n "$current" ]; then
    die "setup: the account's workers.dev subdomain is '${current}', not '${want}' — set cloudflare.workers_subdomain in ${ENV_FILE} to match"
  fi

  call -X PUT -H 'Content-Type: application/json' \
    --data "$(jq -cn --arg s "$want" '{subdomain: $s}')" \
    "${API}/accounts/${CF_ACCOUNT}/workers/subdomain" >/dev/null ||
    die "setup: could not claim the workers.dev subdomain '${want}'"
  note "setup: workers.dev subdomain set to '${want}'"
}

do_website() {
  local src="$WORK/src/website"
  extract website
  printf '# SUPABASE_URL, SUPABASE_ANON_KEY and WEBSITE_WORLD come from the environment.\n' \
    >"$src/.env"
  # The makefile requires WEBSITE_DEST at parse time, for its rsync target.
  (
    cd "$src"
    SUPABASE_URL="$SUPABASE_URL" \
      SUPABASE_ANON_KEY="$SUPABASE_ANON_KEY" \
      WEBSITE_WORLD="$(require .website.world)" \
      bmake WEBSITE_DEST= build
  )
  mkdir -p "$STAGE/website"
  cp -R "$src/dist/." "$STAGE/website/"
  staged website
  assets_config website "$STAGE/website"
  deploy website
}

do_tool() {
  local src="$WORK/src/tool" env_name
  env_name=$(require .tool.env)
  extract tool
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
  (cd "$src" && bmake deps reconfig build "env=${env_name}")
  mkdir -p "$STAGE/tool/common"
  cp -R "$src/dist/." "$STAGE/tool/"
  cp -R "$WEB_ASSETS/." "$STAGE/tool/common/"
  chmod -R u+w "$STAGE/tool"
  staged tool
  assets_config tool "$(prefixed_root tool)"
  deploy tool
}

do_admin() {
  local src="$WORK/src/admin"
  extract admin
  {
    printf 'DT_BASE = "/admin"\n'
    printf 'DT_LOGO = "/admin/lib/images/eae-logo.svg"\n'
    printf 'DT_API = "%s/rest/v1"\n' "$SUPABASE_URL"
    printf 'SUPABASE_URL = "%s"\n' "$SUPABASE_URL"
    printf 'SUPABASE_ANON_KEY = "%s"\n' "$SUPABASE_ANON_KEY"
    printf 'UPLOAD_BUCKET = "%s"\n' "$(require .admin.upload_bucket)"
    printf 'UPLOAD_PREFIX = "%s"\n' "$(require .admin.upload_prefix)"
    printf 'DT_UPLOAD = "%s"\n' "$(require .admin.upload)"
    printf 'DT_PRODUCTION = "%s/tool"\n' "$ORIGIN"
    printf 'EMAIL_RESET = "%s/password-reset/"\n' "$ORIGIN"
    printf 'PAVER_ENDPOINT = "%s"\n' "$(require .admin.paver_endpoint)"
    printf 'DEPARTER_ENDPOINT = "%s"\n' "$(require .admin.departer_endpoint)"
  } >"$src/deploy.mk"
  # Explicit makefile paths: upfind walks parent directories, which a sandbox
  # build directory cannot do.
  (
    cd "$src"
    SUPABASE_URL="$SUPABASE_URL" \
      SUPABASE_ANON_KEY="$SUPABASE_ANON_KEY" \
      bmake env=deploy DEFAULTMK=./default.mk ENVMK=./deploy.mk build
  )
  mkdir -p "$STAGE/admin"
  cp -R "$src/dist/." "$STAGE/admin/"
  staged admin
  assets_config admin "$(prefixed_root admin)"
  deploy admin
}

do_router() {
  jq -n \
    --arg name "$CF_NAME" \
    --arg account "$CF_ACCOUNT" \
    --arg main "$PWD/deploy/router/index.js" \
    --arg compat "$COMPAT_DATE" \
    --argjson workers_dev "$(jq -c '.cloudflare.workers_dev' "$ENV_FILE")" \
    --argjson routes "$(jq -c '.cloudflare.routes // []' "$ENV_FILE")" \
    '{name: $name, account_id: $account, main: $main, compatibility_date: $compat,
      workers_dev: $workers_dev, preview_urls: false}
     + (if ($routes | length) > 0 then {routes: $routes} else {} end)
     + {services: [
          {binding: "WEBSITE", service: ($name + "-website")},
          {binding: "TOOL", service: ($name + "-tool")},
          {binding: "ADMIN", service: ($name + "-admin")}
        ]}' >"$WORK/router.wrangler.json"
  deploy router
}

# A green deploy means the served bytes match this build, not that wrangler
# exited 0. Query-bust so a cached copy cannot satisfy the gate.
smoke() {
  local path code failed=0 tries=0

  # A newly claimed workers.dev subdomain takes a while to resolve.
  until curl -sS -o /dev/null -m 10 "${ORIGIN}/" 2>/dev/null; do
    tries=$((tries + 1))
    [ "$tries" -lt 18 ] || die "smoke: ${ORIGIN} does not answer"
    sleep 10
  done

  if requested tool; then
    if curl -fsS "${ORIGIN}/tool/common/manifest.json" -o "$WORK/served-manifest.json" &&
      cmp -s "$STAGE/tool/common/manifest.json" "$WORK/served-manifest.json"; then
      note "smoke: ${ORIGIN}/tool/common/manifest.json matches the build"
    else
      printf 'eae-deploy: smoke: %s/tool/common/manifest.json does not match the build\n' \
        "$ORIGIN" >&2
      failed=1
    fi
  fi

  if requested router; then
    for path in "/" "/tool/s/" "/admin/"; do
      code=$(curl -sS -o /dev/null -w '%{http_code}' "${ORIGIN}${path}?verify=$(date +%s)" || true)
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

for app in "${APPS[@]}"; do
  "do_${app}"
done

if [ "$DRY_RUN" -eq 0 ]; then
  smoke
fi

note "done: ${APPS[*]} (${ENV_NAME})"
