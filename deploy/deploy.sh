# Deploys Auth emails, paver/departer, and the website, tool and admin behind
# the Cloudflare router. Every input comes from environments/<environment>.json;
# tokens come from the environment. See deploy/README.md.
#
# Nix prepends WEB_ASSETS and MAIL_TEMPLATES: the built assets and Auth emails.

COMPAT_DATE="2026-12-01"
API="https://api.cloudflare.com/client/v4"
SUPABASE_API="https://api.supabase.com/v1"

usage() {
  cat >&2 <<'EOF'
usage: eae-deploy [--dry-run | --check] <environment> <app>...

  apps: setup supabase auth workers website tool admin router — always run
        in that order, or `all`.

  --dry-run  build and stage everything, print the generated wrangler configs
             and run `wrangler deploy --dry-run`; no token, no upload, no
             setup, no smoke checks.
  --check    read only: report what differs from the environment file and
             exit non-zero if anything does (supabase only so far).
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
CHECK=0
DRIFT=0
ARGV=()
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    --check) CHECK=1 ;;
    -h | --help) usage ;;
    -*) usage ;;
    *) ARGV+=("$arg") ;;
  esac
done

[ "${#ARGV[@]}" -ge 2 ] || usage
[ "$((DRY_RUN + CHECK))" -le 1 ] || usage

ENV_NAME="${ARGV[0]}"
REQUESTED=("${ARGV[@]:1}")

for want in "${REQUESTED[@]}"; do
  case "$want" in
    all | setup | supabase | auth | workers | website | tool | admin | router) ;;
    *) die "unknown app '$want' (setup, supabase, auth, workers, website, tool, admin, router or all)" ;;
  esac
done

APPS=()
for app in setup supabase auth workers website tool admin router; do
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

if [ "$DRY_RUN" -eq 0 ] && [ "$CHECK" -eq 0 ]; then
  for app in "${APPS[@]}"; do
    if [ "$app" = setup ] || [ "$app" = website ] || [ "$app" = tool ] ||
      [ "$app" = admin ] || [ "$app" = router ]; then
      [ -n "${CLOUDFLARE_API_TOKEN:-}" ] ||
        die "CLOUDFLARE_API_TOKEN is not set (see deploy/README.md)"
      break
    fi
  done
fi

CF_ACCOUNT=$(require .cloudflare.account_id)
CF_NAME=$(require .cloudflare.name)
ORIGIN=$(require .origin)
SUPABASE_REF=$(require .supabase.project_ref)
SUPABASE_URL="https://${SUPABASE_REF}.supabase.co"
SUPABASE_ANON_KEY=$(require .supabase.anon_key)
SUPABASE_SECRET_KEY=""

export CLOUDFLARE_ACCOUNT_ID="$CF_ACCOUNT"
export WRANGLER_SEND_METRICS=false

# wrangler, npm and go all want a writable HOME under the sandbox.
WORK=$(mktemp -d "${TMPDIR:-/tmp}/eae-deploy.XXXXXX")
cleanup() {
  SUPABASE_SECRET_KEY=""
  rm -rf "$WORK"
}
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

# Management API calls. Bodies travel on stdin and responses stay out of the
# terminal: an error prints only the status and the API's message.
management() {
  local method=$1 path=$2 body=${3:-} status
  status=$(printf '%s' "$body" | curl -sS -o "$WORK/management.out" -w '%{http_code}' \
    -X "$method" -H "Authorization: Bearer ${SUPABASE_ACCESS_TOKEN}" \
    -H 'Content-Type: application/json' ${body:+--data-binary @-} \
    "${SUPABASE_API}${path}") || return 1
  case $status in
    2??) cat "$WORK/management.out" ;;
    *)
      printf 'eae-deploy: %s %s: HTTP %s %s\n' "$method" "$path" "$status" \
        "$(jq -r '.message // empty' "$WORK/management.out" 2>/dev/null)" >&2
      return 1
      ;;
  esac
}

# The project's secret API key, held in memory only: Storage writes and Fly
# secrets read it from here.
secret_key() {
  if [ -z "$SUPABASE_SECRET_KEY" ]; then
    SUPABASE_SECRET_KEY=$(management GET "/projects/${SUPABASE_REF}/api-keys?reveal=true" |
      jq -er 'map(select(.type == "secret")) + map(select(.name == "service_role"))
        | first | .api_key') || die "could not read the project's secret API key"
  fi
}

storage() {
  local method=$1 path=$2 body=${3:-} status
  status=$(printf '%s' "$body" | curl -sS -o "$WORK/storage.out" -w '%{http_code}' \
    -X "$method" -H "apikey: ${SUPABASE_SECRET_KEY}" \
    -H "Authorization: Bearer ${SUPABASE_SECRET_KEY}" \
    -H 'Content-Type: application/json' ${body:+--data-binary @-} \
    "${SUPABASE_URL}/storage/v1${path}") || return 1
  case $status in
    2??) cat "$WORK/storage.out" ;;
    *)
      printf 'eae-deploy: storage %s %s: HTTP %s %s\n' "$method" "$path" "$status" \
        "$(jq -r '.message // empty' "$WORK/storage.out" 2>/dev/null)" >&2
      return 1
      ;;
  esac
}

# Reports a difference; under --check it is only counted.
drift() {
  if [ "$CHECK" -eq 1 ]; then
    printf 'eae-deploy: drift: %s\n' "$*"
    DRIFT=1
    return 1
  fi
  note "$*"
}

supabase_project() {
  local org name ref status tries=0
  org=$(require .supabase.organization)
  name=$(require .supabase.name)
  ref=$(management GET "/organizations/${org}/projects?search=${name}" |
    jq -r --arg n "$name" '[.projects[] | select(.name == $n)]
      | if length > 1 then error("several projects named \($n)") else (first.ref // "") end') ||
    die "supabase: could not list the projects of ${org}"
  [ -n "$ref" ] || die "supabase: ${org} has no project named ${name}"
  [ "$ref" = "$SUPABASE_REF" ] ||
    die "supabase: project ${name} is ${ref}, but ${ENV_FILE} pins ${SUPABASE_REF}"

  until status=$(management GET "/projects/${ref}" | jq -r .status) &&
    [ "$status" = ACTIVE_HEALTHY ]; do
    tries=$((tries + 1))
    [ "$tries" -lt 60 ] || die "supabase: ${name} is ${status:-unreachable}, not ACTIVE_HEALTHY"
    [ "$tries" -gt 1 ] || note "supabase: waiting for ${name} (${status:-unreachable})"
    sleep 10
  done
  note "supabase: ${name} is ${ref}, healthy"
}

# Sends the fields of $3 that differ from what $2 reports back to $2.
# Settings the environment file leaves out are not managed; redirect URLs
# compare as a set.
converge() {
  local label=$1 path=$2 want=$3 have changed
  have=$(management GET "$path") || die "supabase: could not read ${label}"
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
  management PATCH "$path" "$changed" >/dev/null || die "supabase: could not set ${label}"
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
    + (.auth.smtp // {} | with_entries(.key = "smtp_" + .key))' "$ENV_FILE")"
}

# Pending migrations are those of the committed database tree the project's
# history lacks; only applying them needs the database password.
supabase_migrations() {
  local src="$WORK/src/database" here applied unknown pending pooler
  extract database
  here=$(find "$src/supabase/migrations" -maxdepth 1 -name '*.sql' -exec basename {} \; |
    sed -n 's/^\([0-9][0-9]*\)_.*\.sql$/\1/p' | sort)
  applied=$(management GET "/projects/${SUPABASE_REF}/database/migrations" | jq -r '.[].version' | sort) ||
    die "supabase: could not read the migration history"
  unknown=$(comm -13 <(printf '%s\n' "$here") <(printf '%s\n' "$applied") | grep . || true)
  [ -z "$unknown" ] ||
    die "supabase: the project has migrations database/ lacks: $(printf '%s' "$unknown" | tr '\n' ' ')"
  pending=$(comm -23 <(printf '%s\n' "$here") <(printf '%s\n' "$applied") | grep . || true)
  if [ -z "$pending" ]; then
    note "supabase: migrations up to date ($(printf '%s\n' "$applied" | grep -c .) applied)"
    return
  fi
  drift "supabase: migrations pending: $(printf '%s' "$pending" | tr '\n' ' ')" || return 0

  [ -n "${SUPABASE_DB_PASSWORD:-}" ] || die "supabase: SUPABASE_DB_PASSWORD is not set"
  # Session mode, which migrations need; the API reports the transaction port.
  pooler=$(management GET "/projects/${SUPABASE_REF}/config/database/pooler" |
    jq -er '[.[] | select(.database_type == "PRIMARY")] | first | "\(.db_user)@\(.db_host):5432"') ||
    die "supabase: could not read the pooler"
  PGPASSWORD="$SUPABASE_DB_PASSWORD" supabase db push --yes --workdir "$src" \
    --db-url "postgresql://${pooler}/postgres"

  applied=$(management GET "/projects/${SUPABASE_REF}/database/migrations" | jq -r '.[].version' | sort)
  [ -z "$(comm -23 <(printf '%s\n' "$here") <(printf '%s\n' "$applied") | grep . || true)" ] ||
    die "supabase: migrations still pending after db push"
  note "supabase: migrations applied"
}

# Declared buckets are created or brought in line; undeclared ones are
# reported and left alone.
supabase_buckets() {
  local have bucket id current changed
  secret_key
  have=$(storage GET /bucket) || die "supabase: could not list the buckets"
  while read -r bucket; do
    id=$(jq -r .name <<<"$bucket")
    current=$(jq -c --arg id "$id" 'map(select(.id == $id)) | first // empty' <<<"$have")
    if [ -z "$current" ]; then
      drift "supabase: bucket ${id} is missing" || continue
      storage POST /bucket "$(jq -c '{id: .name} + .' <<<"$bucket")" >/dev/null ||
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
    storage PUT "/bucket/${id}" "$(jq -c --argjson have "$current" \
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
    note "supabase: would converge $(require .supabase.name) (${SUPABASE_REF}):"
    jq '{api: .supabase.api, storage: .supabase.storage, buckets: .supabase.buckets,
         auth: {site_url: .auth.site_url, redirect_urls: (.auth.redirect_urls + [.origin + "/**"] | unique),
                smtp: (.auth.smtp // null)}}' "$ENV_FILE"
    return
  fi

  [ -n "${SUPABASE_ACCESS_TOKEN:-}" ] || die "supabase: SUPABASE_ACCESS_TOKEN is not set"
  supabase_project
  supabase_settings
  supabase_migrations
  supabase_buckets
}

do_auth() {
  if [ "$DRY_RUN" -eq 1 ]; then
    note "auth: would push $(jq 'length' "$MAIL_TEMPLATES/auth.json") rendered Auth email fields to ${SUPABASE_REF}"
    return
  fi

  [ -n "${SUPABASE_ACCESS_TOKEN:-}" ] || die "auth: SUPABASE_ACCESS_TOKEN is not set"
  if [ "$CHECK" -eq 1 ]; then
    if mail-templates diff "$SUPABASE_REF" >/dev/null; then
      note "auth: email templates up to date"
    else
      drift "auth: email templates differ" || true
    fi
    return
  fi
  mail-templates push "$SUPABASE_REF"
}

# The workers image is built on Fly's builder from the committed trees of the
# root and the submodules it builds, never the working copy.
workers_context() {
  local ctx="$WORK/workers-context" name sha
  mkdir -p "$ctx/.revisions"
  git archive HEAD | tar -x -C "$ctx"
  for name in paver departer offroad; do
    sha=$(git -C "$name" rev-parse --short HEAD)
    if [ -n "$(git -C "$name" status --porcelain --untracked-files=no)" ]; then
      printf 'eae-deploy: warning: %s has uncommitted changes; deploying commit %s\n' \
        "$name" "$sha" >&2
    fi
    mkdir -p "$ctx/$name"
    git -C "$name" archive HEAD | tar -x -C "$ctx/$name"
    printf '%s' "$sha" >"$ctx/.revisions/$name"
    printf '%s %s\n' "$name" "$sha"
  done
  printf '%s' "$ctx"
}

do_workers() {
  local app org region ctx config
  app=$(require .workers.fly.app)
  org=$(require .workers.fly.org)
  region=$(require .workers.fly.region)
  WORKERS_ORIGIN="https://${app}.fly.dev"

  ctx=$(workers_context | tee /dev/stderr | tail -1)
  config="$ctx/fly.json"
  jq -n \
    --arg app "$app" --arg region "$region" \
    --arg size "$(require .workers.fly.vm_size)" --arg memory "$(require .workers.fly.memory)" \
    --arg url "$SUPABASE_URL" --arg anon "$SUPABASE_ANON_KEY" \
    --arg idle "$(require .workers.idle)" \
    --argjson env "$(jq -c .workers "$ENV_FILE")" \
    '{app: $app, primary_region: $region,
      build: {dockerfile: "workers/Dockerfile"},
      env: {
        SUPABASE_URL: $url, SUPABASE_ANON_KEY: $anon, WORKERS_IDLE: $idle,
        PAVER_BUCKETS: ($env.paver_buckets | tojson),
        PAVER_ORIGINS: ($env.origins | join(",")),
        DEPARTER_BUCKET: $env.departer_bucket,
        OFFROAD_STORAGE_URL: $env.storage_url
      },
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
    return
  fi

  [ -n "${FLY_API_TOKEN:-}" ] || die "workers: FLY_API_TOKEN is not set"
  [ -n "${SUPABASE_ACCESS_TOKEN:-}" ] || die "workers: SUPABASE_ACCESS_TOKEN is not set"

  if ! flyctl apps list --org "$org" --json | jq -e --arg a "$app" 'any(.Name == $a)' >/dev/null; then
    flyctl apps create "$app" --org "$org" >/dev/null
    note "workers: created the Fly app ${app}"
  fi

  secret_key
  printf 'SUPABASE_SECRET_KEY=%s\n' "$SUPABASE_SECRET_KEY" |
    flyctl secrets import --app "$app" --stage >/dev/null

  note "workers: deploying ${app} (built on Fly's builder)"
  (cd "$ctx" && flyctl deploy --config fly.json --app "$app" --remote-only \
    --ha=false --yes --wait-timeout 20m)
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
  local path code failed=0 tries=0 name want got

  if requested workers; then
    for name in paver departer; do
      want=$(cat "$WORK/workers-context/.revisions/$name")
      tries=0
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
    done
  fi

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
  case "$CHECK:$app" in
    1:setup | 1:workers | 1:website | 1:tool | 1:admin | 1:router)
      note "${app}: --check does not cover this step yet"
      ;;
    *) "do_${app}" ;;
  esac
done

if [ "$CHECK" -eq 1 ]; then
  [ "$DRIFT" -eq 0 ] || die "drift: ${ENV_NAME} differs from ${ENV_FILE}"
  note "check: ${ENV_NAME} matches ${ENV_FILE}"
  exit 0
fi

if [ "$DRY_RUN" -eq 0 ]; then
  smoke
fi

note "done: ${APPS[*]} (${ENV_NAME})"
