#!/usr/bin/env bash
# Runs migrate-data's repave path against stubbed Fly, Storage and Postgres
# APIs to prove the Fly runner contracts: the repave app is created when
# missing and reused, the image comes from the workers app, secrets go to Fly
# secrets and never appear in machine arguments or logs, canonical manifests
# are pulled before and pushed after, local finishing runs after a successful
# machine and not before a failed one, preview environments are refused, and
# an unset MIGRATE_RUNNER takes the local path.
#
#   bash nix/supabase/fly-fixture.sh

set -uo pipefail
cd "$(dirname -- "${BASH_SOURCE[0]}")/../.." || exit 2
repo=$PWD
git rev-parse --git-dir >/dev/null 2>&1 || {
  printf 'fly-fixture: run this from a checkout, not a source tree\n' >&2
  exit 2
}

work=$(mktemp -d ./.fly-fixture.XXXXXX) || exit 1
cleanup() {
  rm -rf "$work" environments/fly-fixture.json environments/eae-123.json
}
trap cleanup EXIT
mkdir -p "$work/bin" "$work/state/buckets" "$work/storage/objects/repave/manifests" "$work/logs"

fail() {
  printf 'fly-fixture: %s\n' "$*" >&2
  exit 1
}

secret='fixture-secret-key-DO-NOT-PRINT'
export FIXTURE_STATE="$work/state"
export FIXTURE_STORAGE="$work/storage"
export FIXTURE_LOGDIR="$work/logs"
export FIXTURE_LOG="$work/events.log"
export FIXTURE_MACHINE_EXIT=0
export FIXTURE_SECRET=$secret
: >"$FIXTURE_LOG"
printf '[{"Name":"fixture-env-workers"}]\n' >"$FIXTURE_STATE/apps.json"
: >"$FIXTURE_STATE/secrets.txt"
printf '{"old":"https://legacy.example/seeded.tif","routine":"re-encode","status":"skipped"}\n' \
  >"$FIXTURE_STORAGE/objects/repave/manifests/manifest.jsonl"

jq -n '{
  cloudflare: {name: "fixture-env"},
  workers: {
    fly: {org: "fixture-org", app: "fixture-env-workers", region: "fixture-region"},
    paver_buckets: [{name: "world", bucket: "paver-outputs", directory: ""}]
  }}' >environments/fly-fixture.json
jq -n '{
  cloudflare: {name: "eae-123"},
  workers: {
    fly: {org: "fixture-org", app: "eae-123-workers", region: "fixture-region"},
    paver_buckets: [{name: "world", bucket: "paver-outputs", directory: ""}]
  }}' >environments/eae-123.json

cat >"$work/targets.json" <<'JSON'
{
  "defaults": {
    "MIGRATE_DIR_ROOT": "data/repave",
    "MIGRATE_PAVER": "",
    "MIGRATE_RUNNER": "fly",
    "MIGRATE_CONFIRM": "",
    "PARAMS_JOBS": 1,
    "REPAVE_BUCKET": "paver-outputs",
    "REPAVE_SKIP_COUNTRIES": "",
    "REPAVE_FORCE": "",
    "REPAVE_REBUILD": "",
    "REPAVE_JOBS": 4,
    "REPAVE_LINK_HOSTS": "amazonaws\\.com",
    "REPAVE_ASSETS": "",
    "REPAVE_SKIP_URLS": "",
    "REPAVE_FLY_APP": "",
    "REPAVE_FLY_ORG": "",
    "REPAVE_FLY_REGION": "",
    "REPAVE_FLY_WORKERS_APP": "",
    "REPAVE_FLY_VM_SIZE": "performance-4x",
    "REPAVE_FLY_MEMORY": "8192",
    "REPAVE_FLY_BUCKET": "repave"
  },
  "fixture": {"TARGET_ENVIRONMENT": "environments/fly-fixture.json"},
  "localpath": {"TARGET_ENVIRONMENT": "environments/fly-fixture.json"},
  "preview": {"TARGET_ENVIRONMENT": "environments/eae-123.json"}
}
JSON
jq 'del(.defaults.MIGRATE_RUNNER)' "$work/targets.json" >"$work/targets-local.json"

cat >"$work/bin/curl" <<'STUB'
#!/usr/bin/env bash
set -uo pipefail
out="" format="" url="" method="" data="" data_file="" body_file=""
while [ "$#" -gt 0 ]; do
  case $1 in
    -o) out=$2; shift 2 ;;
    -w) format=$2; shift 2 ;;
    -H | --header) shift 2 ;;
    -X | --request) method=$2; shift 2 ;;
    -d | --data | --data-raw | --data-binary)
      case $2 in
        @-) data=$(cat) ;;
        @*) data_file=${2#@} ;;
        *) data=$2 ;;
      esac
      shift 2
      ;;
    -s | -sS | -f | -fsS | --silent | --show-error) shift ;;
    http://* | https://*) url=$1; shift ;;
    *) shift ;;
  esac
done
printf 'curl %s %s\n' "${method:-GET}" "$url" >>"$FIXTURE_LOG"
body='{}'
status=200
case $url in
  */storage/v1/bucket)
    id=$(jq -r .id <<<"$data")
    if [ -f "$FIXTURE_STATE/buckets/$id.json" ]; then
      status=400
      body='{"statusCode":"400","error":"Duplicate","message":"The resource already exists"}'
    else
      printf '%s' "$data" >"$FIXTURE_STATE/buckets/$id.json"
      body="{\"name\":\"$id\"}"
    fi
    ;;
  */storage/v1/bucket/*)
    bucket=${url##*/bucket/}
    if [ -f "$FIXTURE_STATE/buckets/$bucket.json" ]; then
      body_file="$FIXTURE_STATE/buckets/$bucket.json"
    else
      status=404
      body='{"statusCode":"404","error":"not_found","message":"Bucket not found"}'
    fi
    ;;
  */storage/v1/object/authenticated/*)
    rest=${url#*/storage/v1/object/authenticated/}
    bucket=${rest%%/*}
    key=${rest#*/}
    file="$FIXTURE_STORAGE/objects/$bucket/$key"
    if [ -f "$file" ]; then
      body_file=$file
    else
      status=404
      body='{"statusCode":"404","error":"not_found","message":"Object not found"}'
    fi
    ;;
  */storage/v1/object/*)
    rest=${url#*/storage/v1/object/}
    bucket=${rest%%/*}
    key=${rest#*/}
    file="$FIXTURE_STORAGE/objects/$bucket/$key"
    mkdir -p "$(dirname "$file")"
    if [ -n "$data_file" ]; then cp "$data_file" "$file"; else printf '%s' "$data" >"$file"; fi
    body='{"Key":"fixture"}'
    ;;
  *)
    status=404
    body='{}'
    ;;
esac
if [ -n "$out" ]; then
  if [ -n "$body_file" ]; then cp "$body_file" "$out"; else printf '%s' "$body" >"$out"; fi
elif [ -z "$format" ]; then
  if [ -n "$body_file" ]; then cat "$body_file"; else printf '%s' "$body"; fi
fi
if [ -n "$format" ]; then
  case $format in *'\n'*) printf '\n' ;; esac
  printf '%s' "${format//\\n/}" | sed 's/%{http_code}/'"$status"'/'
fi
STUB
chmod +x "$work/bin/curl"

cat >"$work/bin/flyctl" <<'STUB'
#!/usr/bin/env bash
set -uo pipefail
state=$FIXTURE_STATE
log=$FIXTURE_LOG
case "${1:-} ${2:-}" in
  "apps list")
    printf 'flyctl %s %s\n' "$1" "$2" >>"$log"
    cat "$state/apps.json"
    ;;
  "apps create")
    app=${3:-}
    org=""
    shift 3
    while [ "$#" -gt 0 ]; do
      case $1 in --org | -o) org=$2; shift 2 ;; *) shift ;; esac
    done
    printf 'flyctl apps create %s --org %s\n' "$app" "$org" >>"$log"
    jq --arg a "$app" '. + [{Name: $a}]' "$state/apps.json" >"$state/apps.next"
    mv "$state/apps.next" "$state/apps.json"
    ;;
  "secrets import")
    app=""
    stage=0
    shift 2
    while [ "$#" -gt 0 ]; do
      case $1 in
        --app | -a) app=$2; shift 2 ;;
        --stage) stage=1; shift ;;
        *) shift ;;
      esac
    done
    cat >>"$state/secrets.txt"
    names=$(cut -d= -f1 "$state/secrets.txt" | sort -u | paste -sd, -)
    printf 'flyctl secrets import --app=%s --stage=%s names=%s\n' "$app" "$stage" "$names" >>"$log"
    ;;
  "machine list")
    app=""
    shift 2
    while [ "$#" -gt 0 ]; do
      case $1 in -a | --app) app=$2; shift 2 ;; *) shift ;; esac
    done
    printf 'flyctl machine list -a %s\n' "$app" >>"$log"
    if [ "$app" = fixture-env-workers ]; then
      printf '[{"id":"worker1","name":"worker","state":"started","region":"fixture-region","config":{"image":"registry.fly.io/fixture-env-workers:live","env":{"EAE_INPUTS":"live"}}}]\n'
    else
      printf '[]\n'
    fi
    ;;
  "machine run")
    shift 2
    printf 'flyctl machine run %s\n' "$*" >>"$log"
    image="" app="" region="" vm_size="" vm_memory="" restart="" rm=0 entrypoint="" name=""
    declare -a envs=()
    while [ "$#" -gt 0 ]; do
      case $1 in
        -a | --app) app=$2; shift 2 ;;
        -r | --region) region=$2; shift 2 ;;
        --vm-size) vm_size=$2; shift 2 ;;
        --vm-memory) vm_memory=$2; shift 2 ;;
        --restart) restart=$2; shift 2 ;;
        --rm) rm=1; shift ;;
        --entrypoint) entrypoint=$2; shift 2 ;;
        --name | -n) name=$2; shift 2 ;;
        --env | -e) envs+=("$2"); shift 2 ;;
        --detach) shift ;;
        -*) shift ;;
        *) [ -n "$image" ] || image=$1; shift ;;
      esac
    done
    run_bucket="" run_prefix="" mode="" manifest="" jobs="" bucket="" repoints=0
    for e in "${envs[@]}"; do
      case $e in
        REPAVE_RUN_BUCKET=*) run_bucket=${e#*=} ;;
        REPAVE_RUN_PREFIX=*) run_prefix=${e#*=} ;;
        REPAVE_MODE=*) mode=${e#*=} ;;
        REPAVE_MANIFEST=*) manifest=${e#*=} ;;
        REPAVE_JOBS=*) jobs=${e#*=} ;;
        REPAVE_BUCKET=*) bucket=${e#*=} ;;
        REPAVE_REPOINTS=*) repoints=${e#*=} ;;
      esac
    done
    rc=${FIXTURE_MACHINE_EXIT:-0}
    canonical="$FIXTURE_STORAGE/objects/$run_bucket/manifests/$manifest"
    input="$FIXTURE_STORAGE/objects/$run_bucket/$run_prefix/$manifest"
    mkdir -p "$(dirname "$canonical")"
    if [ "$rc" = 0 ]; then
      if [ -f "$input" ]; then cp "$input" "$canonical"; else : >"$canonical"; fi
      if [ "$mode" = repave ]; then
        printf '%s\n' '{"old":"https://legacy.example/old.tif","new":"https://fixture.supabase.co/storage/v1/object/public/paver-outputs/EnergyAccess/33333333-3333-3333-3333-333333333333/22222222-2222-2222-2222-222222222222/abc.tif","dataset":"11111111-1111-1111-1111-111111111111","geography":"22222222-2222-2222-2222-222222222222","root":"33333333-3333-3333-3333-333333333333","routine":"re-encode","status":"done","old_bytes":10,"new_bytes":10,"peak_rss_bytes":123456,"wall_s":1.5}' >>"$canonical"
      else
        printf '%s\n' '{"dataset":"11111111-1111-1111-1111-111111111111","routine":"crop-raster","origin":"inferred","check":{"status":"reproduced","at":"2026-01-01T00:00:00Z"},"at":"2026-01-01T00:00:00Z","peak_rss_bytes":2048,"wall_s":2.5}' >>"$canonical"
      fi
    fi
    mkdir -p "$FIXTURE_STORAGE/objects/$run_bucket/$run_prefix"
    printf '%s\n' "$rc" >"$FIXTURE_STORAGE/objects/$run_bucket/$run_prefix/exit"
    {
      if [ "$mode" = repave ]; then
        printf '%s\n' '2026-01-01T00:00:00Z app[fixture] lhr [info]2026/01/01 00:00:00 done      re-encode   https://legacy.example/old.tif 10 -> 10 peak_rss_bytes=123456 wall_s=1.5'
      else
        printf '%s\n' '2026-01-01T00:00:00Z app[fixture] lhr [info]2026/01/01 00:00:00 reproduced crop-raster 11111111-1111-1111-1111-111111111111 ok peak_rss_bytes=2048 wall_s=2.5'
      fi
      printf '%s\n' '2026-01-01T00:00:00Z app[fixture] lhr [info]metrics rss=100B peak=100B cpu=0.1/4 cores mem_available=1.0GiB running=1'
      printf '%s\n' '2026-01-01T00:00:00Z app[fixture] lhr [info]metrics machine cpu=5 mem_used=100 mem_available=900 load=0.10'
      if [ "$rc" = 0 ]; then
        printf '%s\n' '2026-01-01T00:00:00Z app[fixture] lhr [info]repave-run: exit 0'
      else
        printf '%s\n' '2026-01-01T00:00:00Z app[fixture] lhr [error]repave-run: exit 1'
      fi
    } >"$FIXTURE_LOGDIR/machine.log"
    printf 'Success! A Machine has been successfully launched in app %s\n' "$app"
    printf ' Machine ID: fixturemachine01\n'
    printf ' Instance ID: fixtureinstance\n'
    printf ' State: started\n'
    ;;
  "machine destroy")
    printf 'flyctl machine destroy %s\n' "$*" >>"$log"
    ;;
  "logs "*)
    printf 'flyctl logs %s\n' "$*" >>"$log"
    cat "$FIXTURE_LOGDIR/machine.log" 2>/dev/null || true
    exec sleep 30
    ;;
  *)
    exit 1
    ;;
esac
STUB
chmod +x "$work/bin/flyctl"

cat >"$work/bin/psql" <<'STUB'
#!/usr/bin/env bash
set -uo pipefail
file="" sql=""
while [ "$#" -gt 0 ]; do
  case $1 in
    -f) file=$2; shift 2 ;;
    -c) sql=$2; shift 2 ;;
    -v) shift 2 ;;
    -F) shift 2 ;;
    -X | -q | -At | -AtF) shift ;;
    *) shift ;;
  esac
done
if [ -z "$file" ] && [ -z "$sql" ]; then
  sql=$(cat)
fi
if [ -n "$file" ]; then
  printf 'psql file=%s\n' "$(basename "$file")" >>"$FIXTURE_LOG"
  case $(basename "$file") in
    repave.sql)
      printf '%s\n' '{"endpoint":"https://legacy.example/old.tif","dataset":"11111111-1111-1111-1111-111111111111","geography":"22222222-2222-2222-2222-222222222222","root":"33333333-3333-3333-3333-333333333333","routine":"re-encode"}'
      ;;
    files.sql) ;;
    params.sql) ;;
  esac
  exit 0
fi
case $sql in
  *legacy_cutover*)
    exit 0
    ;;
  *information_schema.columns*)
    printf '1\n'
    ;;
  *"create temp table repointed"*)
    printf 'psql repoint\n' >>"$FIXTURE_LOG"
    out=$(sed -n 's/^\\o //p' <<<"$sql" | head -n 1)
    if [ -n "$out" ]; then
      printf '%s\n' '{"at":"2026-01-01T00:00:00Z","dataset":"11111111-1111-1111-1111-111111111111","geography":"22222222-2222-2222-2222-222222222222","column":"processed_files","from":"https://legacy.example/old.tif","to":"https://fixture.supabase.co/storage/v1/object/public/paver-outputs/EnergyAccess/33333333-3333-3333-3333-333333333333/22222222-2222-2222-2222-222222222222/abc.tif","status":"applied"}' >"$out"
    fi
    ;;
  *"select count(*) from moves"*)
    printf '0\n'
    ;;
  *"create temp table refs"*)
    printf 'psql repointed-refs\n' >>"$FIXTURE_LOG"
    printf '%s\t%s\t%s\t%s\t%s\n' \
      '11111111-1111-1111-1111-111111111111' \
      '22222222-2222-2222-2222-222222222222' \
      'processed_files' \
      'https://legacy.example/old.tif' \
      'https://fixture.supabase.co/storage/v1/object/public/paver-outputs/EnergyAccess/33333333-3333-3333-3333-333333333333/22222222-2222-2222-2222-222222222222/abc.tif'
    ;;
  *)
    exit 0
    ;;
esac
STUB
chmod +x "$work/bin/psql"

cat >"$work/bin/supabase-repave" <<STUB
#!/usr/bin/env bash
exec bash "$repo/nix/supabase/repave.sh" "\$@"
STUB
cat >"$work/bin/supabase-params" <<STUB
#!/usr/bin/env bash
exec bash "$repo/nix/supabase/params.sh" "\$@"
STUB
cat >"$work/bin/migrate-fly" <<STUB
#!/usr/bin/env bash
exec bash "$repo/nix/supabase/fly.sh" "\$@"
STUB
cat >"$work/bin/supabase-schema-guard" <<'STUB'
#!/usr/bin/env bash
exit 0
STUB
chmod +x "$work/bin/supabase-repave" "$work/bin/supabase-params" "$work/bin/migrate-fly" "$work/bin/supabase-schema-guard"

cat >"$work/bin/paver" <<'STUB'
#!/usr/bin/env bash
set -uo pipefail
mode=${1:-}
shift || true
manifest=""
while [ "$#" -gt 0 ]; do
  case $1 in
    -manifest) manifest=$2; shift 2 ;;
    *) shift ;;
  esac
done
printf 'paver %s\n' "$mode" >>"$FIXTURE_LOG"
if [ -n "$manifest" ]; then
  printf '%s\n' '{"old":"https://legacy.example/old.tif","new":"https://fixture.supabase.co/storage/v1/object/public/paver-outputs/EnergyAccess/33333333-3333-3333-3333-333333333333/22222222-2222-2222-2222-222222222222/abc.tif","dataset":"11111111-1111-1111-1111-111111111111","geography":"22222222-2222-2222-2222-222222222222","root":"33333333-3333-3333-3333-333333333333","routine":"re-encode","status":"done","old_bytes":10,"new_bytes":10}' >>"$manifest"
fi
printf '%s\n' '2026/01/01 00:00:00 done      re-encode   https://legacy.example/old.tif 10 -> 10' >&2
STUB
chmod +x "$work/bin/paver"

run_migrate() {
  local target=$1 step=$2 targets=$3 out=$4
  shift 4
  env -u MIGRATE_RUNNER -u MIGRATE_PAVER -u REPAVE_JOBS \
    MIGRATE_TARGETS="$targets" MIGRATE_DIR="$work/migrate-dir" \
    TARGET_PROJECT=fixture TARGET_POOLER=fixture.pooler:5432 \
    TARGET_SECRET_KEY="$secret" TARGET_DB_PASSWORD=fixture \
    PATH="$work/bin:$PATH" "$@" \
    bash nix/supabase/migrate-data.sh "$target" "$step" >"$out" 2>&1
}

slice_log() {
  local from=$1 to=$2
  sed -n "${from},${to}p" "$FIXTURE_LOG"
}

# A successful fly repave.
start=$(($(wc -l <"$FIXTURE_LOG") + 1))
run_migrate fixture repave "$work/targets.json" "$work/success1.log" || {
  cat "$work/success1.log" >&2
  fail 'fly success: repave failed'
}
end=$(wc -l <"$FIXTURE_LOG")
slice_log "$start" "$end" >"$work/success1.events"
events=$work/success1.events

grep -q '^flyctl apps create fixture-env-repave --org fixture-org$' "$events" ||
  fail 'fly success: the repave app was not created in the fixture org'
grep -q '^flyctl machine run registry.fly.io/fixture-env-workers:live --app fixture-env-repave --region fixture-region --vm-size performance-4x --vm-memory 8192 --restart no --rm --name repave-' "$events" ||
  fail 'fly success: machine run did not use the workers image, app, region or size'
grep -q -- '--entrypoint /usr/local/bin/repave-run' "$events" ||
  fail 'fly success: machine run did not use repave-run'
grep -q -- 'REPAVE_JOBS=8' "$events" || fail 'fly success: REPAVE_JOBS did not default to 8 for fly'
grep -q '^flyctl secrets import --app=fixture-env-repave --stage=1 names=PAVER_BUCKETS_JSON,SUPABASE_SECRET_KEY$' "$events" ||
  fail 'fly success: secrets were not imported on the repave app'
grep -qF "SUPABASE_SECRET_KEY=$secret" "$FIXTURE_STATE/secrets.txt" ||
  fail 'fly success: the Storage key did not reach Fly secrets'
if grep -qF "$secret" "$work/success1.log" || grep -qF "$secret" "$events"; then
  fail 'fly success: the Storage key appeared in output or Fly call arguments'
fi
runline=$(grep '^flyctl machine run ' "$events" | head -n 1)
case $runline in
  *PAVER_BUCKETS_JSON* | *SUPABASE_SECRET_KEY*) fail 'fly success: a secret was passed to machine run' ;;
esac

get_line=$(grep -n '^curl GET https://fixture.supabase.co/storage/v1/object/authenticated/repave/manifests/manifest.jsonl$' "$events" | head -n 1 | cut -d: -f1)
run_line=$(grep -n '^flyctl machine run ' "$events" | head -n 1 | cut -d: -f1)
post_line=$(grep -n '^curl POST https://fixture.supabase.co/storage/v1/object/repave/manifests/manifest.jsonl$' "$events" | tail -n 1 | cut -d: -f1)
[ -n "$get_line" ] && [ -n "$run_line" ] && [ -n "$post_line" ] ||
  fail 'fly success: manifest Storage traffic was not recorded'
[ "$get_line" -lt "$run_line" ] || fail 'fly success: canonical manifest was not downloaded before the machine'
[ "$post_line" -gt "$run_line" ] || fail 'fly success: canonical manifest was not uploaded after the machine'
grep -q '^psql repoint$' "$events" || fail 'fly success: local finish did not run the repoint transaction'
post_psql=$(grep -n '^psql repoint$' "$events" | head -n 1 | cut -d: -f1)
[ "$post_psql" -gt "$run_line" ] || fail 'fly success: repoint ran before the machine'

grep -q '\[1/1\]' "$work/success1.log" || fail 'fly success: progress count was not printed'
grep -q 'metrics machine cpu=' "$work/success1.log" || fail 'fly success: machine metrics line was not printed'
grep -q 'metrics re-encode: peak_rss_bytes max=123456 p95=123456 wall_s max=1.5 p95=1.5' "$work/success1.log" ||
  fail 'fly success: manifest metrics summary was not printed'
grep -q 'exited with code 0' "$work/success1.log" || fail 'fly success: exit code was not reported'
grep -q 'Repointed' "$work/success1.log" || fail 'fly success: local report did not run'
lines=$(wc -l <"$work/migrate-dir/manifest.jsonl" | tr -d ' ')
[ "$lines" = 2 ] || fail "fly success: downloaded manifest has $lines lines, not 2"
grep -q 'seeded.tif' "$work/migrate-dir/manifest.jsonl" ||
  fail 'fly success: the seeded canonical manifest was not downloaded'

# The same app is reused on the next run.
start=$(($(wc -l <"$FIXTURE_LOG") + 1))
run_migrate fixture repave "$work/targets.json" "$work/success2.log" || {
  cat "$work/success2.log" >&2
  fail 'fly reuse: repave failed'
}
end=$(wc -l <"$FIXTURE_LOG")
slice_log "$start" "$end" >"$work/success2.events"
grep -q '^flyctl apps create ' "$work/success2.events" &&
  fail 'fly reuse: the existing repave app was created again'
grep -q '^flyctl machine run ' "$work/success2.events" || fail 'fly reuse: no machine was run'

# Lines only the local log holds survive the download, once, and are uploaded.
stored="$FIXTURE_STORAGE/objects/repave/manifests/repoints.jsonl"
local_only='{"dataset":"local-only","from":"a","to":"b","status":"applied"}'
grep -q . "$stored" || fail 'fly merge: no repoints were uploaded to start from'
printf '%s\n' "$local_only" >>"$work/migrate-dir/repoints.jsonl"
run_migrate fixture repave "$work/targets.json" "$work/merge.log" || {
  cat "$work/merge.log" >&2
  fail 'fly merge: repave failed'
}
for log in "$stored" "$work/migrate-dir/repoints.jsonl"; do
  [ "$(grep -cF "$local_only" "$log")" = 1 ] || fail "fly merge: ${log##*/} does not hold the local line once"
done

# A failing machine stops before repointing.
repoints_before=$(grep -c '^psql repoint$' "$FIXTURE_LOG")
start=$(($(wc -l <"$FIXTURE_LOG") + 1))
if run_migrate fixture repave "$work/targets.json" "$work/failure.log" \
  env FIXTURE_MACHINE_EXIT=1; then
  fail 'fly failure: a failing machine still succeeded'
fi
end=$(wc -l <"$FIXTURE_LOG")
slice_log "$start" "$end" >"$work/failure.events"
grep -q 'exited with code 1' "$work/failure.log" || fail 'fly failure: exit code was not reported'
repoints_after=$(grep -c '^psql repoint$' "$FIXTURE_LOG")
[ "$repoints_after" = "$repoints_before" ] ||
  fail 'fly failure: local repoint ran after a failed machine'

# Preview environments are refused before any Fly call.
start=$(($(wc -l <"$FIXTURE_LOG") + 1))
if run_migrate preview repave "$work/targets.json" "$work/preview.log"; then
  fail 'preview: an eae-123 environment was not refused'
fi
end=$(wc -l <"$FIXTURE_LOG")
slice_log "$start" "$end" >"$work/preview.events"
grep -q 'refusing' "$work/preview.log" || fail 'preview: the refusal was not explained'
grep -q '^flyctl ' "$work/preview.events" &&
  fail 'preview: Fly was called for an eae-123 environment'
grep -q 'eae-123-repave' "$work/preview.events" &&
  fail 'preview: an eae-123 repave app was named'

# MIGRATE_RUNNER unset takes the local path and never touches Fly.
paver_log_len=$(wc -l <"$FIXTURE_LOG")
start=$((paver_log_len + 1))
run_migrate localpath repave "$work/targets-local.json" "$work/local.log" \
  env MIGRATE_PAVER="$work/bin/paver" || {
  cat "$work/local.log" >&2
  fail 'local path: repave failed'
}
end=$(wc -l <"$FIXTURE_LOG")
slice_log "$start" "$end" >"$work/local.events"
grep -q '^paver repave$' "$work/local.events" || fail 'local path: the local paver did not run'
grep -q '^psql repoint$' "$work/local.events" || fail 'local path: local repoint did not run'
grep -q '^flyctl ' "$work/local.events" && fail 'local path: Fly was called'
grep -q '\[1/1\]' "$work/local.log" || fail 'local path: progress count was not printed'
grep -q 'Repointed' "$work/local.log" || fail 'local path: local report did not run'

# The machine user cannot create /work; its default workspace belongs in /tmp.
mkdir -p "$FIXTURE_STORAGE/objects/repave/workspace"
: >"$FIXTURE_STORAGE/objects/repave/workspace/list.jsonl"
: >"$FIXTURE_STORAGE/objects/repave/workspace/manifest.jsonl"
env -u REPAVE_WORK TMPDIR="$work/machine-tmp" \
  SUPABASE_URL=https://fixture.supabase.co SUPABASE_SECRET_KEY="$secret" \
  PAVER_BUCKETS_JSON='[]' REPAVE_RUN_BUCKET=repave REPAVE_RUN_PREFIX=workspace \
  REPAVE_MODE=repave REPAVE_MANIFEST=manifest.jsonl REPAVE_JOBS=1 \
  REPAVE_BUCKET=paver-outputs PATH="$work/bin:$PATH" \
  bash workers/repave-run.sh >"$work/workspace.log" 2>&1 || {
  cat "$work/workspace.log" >&2
  fail 'machine workspace: repave-run failed with its default workspace'
}
[ -d "$work/machine-tmp/repave/tmp" ] ||
  fail 'machine workspace: the default workspace was not created under TMPDIR'
grep -q '^paver repave$' "$FIXTURE_LOG" || fail 'machine workspace: paver did not run'

printf 'fly-fixture: ok (fly success/reuse/failure, preview refusal, local runner, machine workspace)\n'
