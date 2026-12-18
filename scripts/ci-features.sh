#!/usr/bin/env bash
#
# EAE-521 pre-merge gate: seed fixtures + unit tests + step-vocabulary lint +
# the full pinned Gherkin feature suite, with honest exit codes and NO silent
# narrowing.  This is THE pre-merge gate entrypoint (see features/README.md
# for the full prerequisite/exit-code contract and the gate one-liner).
#
#   ./scripts/ci-features.sh                       # the gate (run this before merging)
#   ./scripts/ci-features.sh --base-url URL        # non-default app URL
#   ./scripts/ci-features.sh --feature FILE        # scoped run (LOUD partial result)
#   ./scripts/ci-features.sh --scenario SUBSTR     # scoped run (LOUD partial result)
#
# Stages
#   1. preflight   tools + services, capability report (nothing run yet)
#   2. fixtures    python3 features/fixtures/seed.py   (rows + Auth user + Storage payloads)
#   3. unit        bmake -C tool test                   (tool unit tests; $EAE_UNIT_TEST_CMD overrides)
#   4. lint        python3 features/run.py --lint       (validate_steps-equivalent)
#   5. features    python3 features/run.py              (pinned scenarios, headless Chrome)
#
# What this entrypoint brings up itself: the versioned fixtures (stage 2) and
# headless Chrome via chrome-ctl (stage 5, stopped again on exit if it was
# started here).  What it REQUIRES standing (never started here — shared
# services belong to the main checkout): Postgres (/tmp/eae-postgres),
# local Supabase Auth :54331, Storage :54332 and PostgREST :54333, the
# dev-server serving this checkout, and Paver (/tmp/paver-server*.sock,
# admin-paver scenario only).  Anything missing is reported LOUDLY and blocks
# its stage — it is never quietly dropped.  The admin-paver scenario still
# reads its raster inputs from the S3 URLs stored in the dataset rows
# server-side (Paver's result upload goes to local Supabase Storage); that is
# the suite's ONE residual network dependency (features/fixtures/README.md).
#
# Exit codes
#   0  the FULL gate ran and everything was green (a scoped run that skipped
#      anything says so LOUDLY and is not a full gate result)
#   1  a stage ran and went red (unit failure, lint violation, red scenario)
#   2  a stage could not run (missing prerequisite/tool, seed failure) — the
#      summary says exactly which parts ran and which were skipped;
#      --allow-missing-features downgrades unrunnable feature work to a LOUD
#      skip (exit code from what DID run) for environments that accept that
#
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

# ---------------------------------------------------------------- options ---

BASE_URL="${EAE_BASE_URL:-}"
if [ -z "$BASE_URL" ]; then
  if [ -f .worktree ]; then
    BASE_URL="http://$(cat .worktree).eae.localhost"
  else
    BASE_URL="http://eae.localhost"
  fi
fi
UNIT_TEST_CMD="${EAE_UNIT_TEST_CMD:-bmake -C tool test}"
SCENARIO_FILTER=""
FEATURE_ARGS=()
SKIP_ARGS=()
ALLOW_MISSING_FEATURES=0
CHROME_OWNED=0

while [ $# -gt 0 ]; do
  case "$1" in
    --base-url)   BASE_URL="$2"; shift 2 ;;
    --scenario)   SCENARIO_FILTER="$2"; shift 2 ;;
    --feature)    FEATURE_ARGS+=("$2"); shift 2 ;;
    --skip-feature) SKIP_ARGS+=(--skip-feature "$2"); shift 2 ;;
    --allow-missing-features) ALLOW_MISSING_FEATURES=1; shift ;;
    -h|--help)    sed -n '2,/^set -u$/p' "$0" | sed '$d;s/^# \{0,1\}//' ; exit 0 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done

# Stage bookkeeping (bash-3 compatible: parallel plain arrays)
STAGES="preflight fixtures unit lint features"
STATE_preflight="RAN";  NOTE_preflight=""
STATE_fixtures="SKIP";  NOTE_fixtures="not reached"
STATE_unit="SKIP";      NOTE_unit="not reached"
STATE_lint="SKIP";      NOTE_lint="not reached"
STATE_features="SKIP";  NOTE_features="not reached"
OVERALL=0

note()  { printf '%s\n' "$*"; }
loud()  { printf '\n!!! %s\n\n' "$*"; }

set_state() { # stage state note
  eval "STATE_$1=\"\$2\"; NOTE_$1=\"\$3\""
  case "$2" in
    FAIL)    [ "$OVERALL" -lt 1 ] && OVERALL=1 ;;
    BLOCKED) OVERALL=2 ;;
  esac
  return 0
}

on_exit() {
  if [ "$CHROME_OWNED" = "1" ]; then
    note "(stopping the headless Chrome this run started)"
    chrome-ctl stop > /dev/null 2>&1 || true
  fi
}
trap on_exit EXIT

# ------------------------------------------------------------- 1. preflight --

note "== EAE-521 pre-merge gate =="
note "root:      $ROOT"
note "base URL:  $BASE_URL"
note ""
note "== stage 1/5: preflight (tools + services) =="

MISSING_UNIT=""
MISSING_SEED=""
MISSING_FEAT=""
MISSING_PAVER=""

have() { command -v "$1" > /dev/null 2>&1; }

add_missing() { # bucket names...
  local bucket="$1"; shift
  local n
  for n in "$@"; do
    case "$bucket" in
      unit)  MISSING_UNIT="$MISSING_UNIT $n" ;;
      seed)  MISSING_SEED="$MISSING_SEED $n" ;;
      feat)  MISSING_FEAT="$MISSING_FEAT $n" ;;
      paver) MISSING_PAVER="$MISSING_PAVER $n" ;;
    esac
  done
}

check_tool() { # tool bucket
  if have "$1"; then
    note "  tool      OK       $1 ($(command -v "$1"))"
  else
    note "  tool      MISSING  $1"
    add_missing "$2" "$1"
  fi
}

check_tool python3 seed
check_tool bmake unit
check_tool node unit
check_tool tsc unit
if have psql; then
  note "  tool      OK       psql ($(command -v psql))"
else
  note "  tool      MISSING  psql"
  add_missing seed psql
  add_missing paver psql
fi
check_tool gdalinfo paver
check_tool agent-browser feat
check_tool chrome-ctl feat

check_sock() { # label path buckets...
  local label="$1" path="$2"; shift 2
  if [ -e "$path" ]; then
    note "  service   OK       $label ($path)"
  else
    note "  service   MISSING  $label ($path)"
    local b
    for b in "$@"; do add_missing "$b" "$label"; done
  fi
}

check_port() { # label port buckets...
  local label="$1" port="$2"; shift 2
  if python3 - "$port" <<'PORTCHECK'
import socket, sys
s = socket.socket()
s.settimeout(2)
try:
    s.connect(("127.0.0.1", int(sys.argv[1])))
except OSError:
    sys.exit(1)
finally:
    s.close()
PORTCHECK
  then
    note "  service   OK       $label (127.0.0.1:$port)"
  else
    note "  service   MISSING  $label (127.0.0.1:$port)"
    local b
    for b in "$@"; do add_missing "$b" "$label"; done
  fi
}

check_sock "postgres" "/tmp/eae-postgres/.s.PGSQL.5432" seed paver
check_port "auth"      54331 seed feat
check_port "storage"   54332 seed feat
check_port "postgrest" 54333 feat

WT_NAME=""
[ -f .worktree ] && WT_NAME="$(cat .worktree)"
PAVER_SOCK=""
for cand in "/tmp/paver-server-$WT_NAME.sock" /tmp/paver-server.sock /tmp/paver-server-*.sock; do
  if [ -e "$cand" ]; then PAVER_SOCK="$cand"; break; fi
done
if [ -n "$PAVER_SOCK" ]; then
  note "  service   OK       paver ($PAVER_SOCK)"
else
  note "  service   MISSING  paver (/tmp/paver-server*.sock)"
  add_missing paver paver
fi

if python3 - "$BASE_URL" <<'PY'
import http.client, sys, urllib.parse
u = urllib.parse.urlparse(sys.argv[1])
host, port = (u.hostname or "127.0.0.1"), (u.port or 80)
if host.endswith(".localhost"):
    host = "127.0.0.1"          # *.localhost resolves in Chrome, not necessarily here
c = http.client.HTTPConnection(host, port, timeout=10)
c.request("GET", "/tool/s/", headers={"Host": u.hostname})
r = c.getresponse()
r.read()
sys.exit(0 if r.status == 200 else 1)
PY
then
  note "  service   OK       dev-server ($BASE_URL/tool/s/ -> 200)"
else
  note "  service   MISSING  dev-server ($BASE_URL/tool/s/ did not answer 200)"
  add_missing feat dev-server
fi

note ""
note "  network   NOTE     admin-paver scenario: Paver reads its raster inputs from"
note "                      the S3 URLs in the dataset rows server-side (result uploads"
note "                      go to local Supabase Storage). Those input reads still need"
note "                      outbound S3 access; everything else is offline once seeded."

ALL_MISSING="$MISSING_UNIT$MISSING_SEED$MISSING_FEAT$MISSING_PAVER"
if [ -z "$ALL_MISSING" ]; then
  set_state preflight PASS "all tools and services present"
else
  set_state preflight WARN "missing:$ALL_MISSING"
fi

# ------------------------------------------------------------ 2/3/4: stages --

run_stage() { # stage title command...
  local st="$1" title="$2" rc=0; shift 2
  note ""
  note "== $title =="
  "$@" || rc=$?
  if [ "$rc" = "0" ]; then
    set_state "$st" PASS ""
  elif [ "$rc" = "2" ]; then
    set_state "$st" BLOCKED "command could not run (exit 2): $*"
    loud "stage '$st' could not run — see its output above"
  else
    set_state "$st" FAIL "command failed (exit $rc): $*"
    loud "stage '$st' FAILED (exit $rc) — continuing so the summary covers every stage"
  fi
}

if [ -n "$MISSING_SEED" ]; then
  set_state fixtures BLOCKED "missing:$MISSING_SEED"
  loud "fixtures stage BLOCKED — missing:$MISSING_SEED. The suite's pinned numbers are functions of the versioned fixtures; features will NOT run against unseeded data."
  MISSING_FEAT="$MISSING_FEAT fixtures(not-seeded)"
else
  run_stage fixtures "stage 2/5: seed versioned fixtures (features/fixtures/seed.py)" \
    python3 features/fixtures/seed.py --quiet
fi

if [ -n "$MISSING_UNIT" ]; then
  set_state unit BLOCKED "missing:$MISSING_UNIT"
  loud "unit stage BLOCKED — missing:$MISSING_UNIT"
else
  run_stage unit "stage 3/5: unit tests ($UNIT_TEST_CMD)" \
    bash -c "$UNIT_TEST_CMD"
fi

if have python3; then
  run_stage lint "stage 4/5: step-vocabulary lint (features/run.py --lint)" \
    python3 features/run.py --lint
else
  set_state lint BLOCKED "missing: python3"
fi

# ------------------------------------------------------- 5: feature suite ----

FEATURES_CMD=(python3 features/run.py --base-url "$BASE_URL")
[ -n "$SCENARIO_FILTER" ] && FEATURES_CMD+=(--scenario "$SCENARIO_FILTER")
[ ${#FEATURE_ARGS[@]} -gt 0 ] && FEATURES_CMD+=("${FEATURE_ARGS[@]}")

note ""
note "== stage 5/5: pinned feature suite — runnability check =="

RUN_FEATURES=1
if [ -n "$MISSING_FEAT" ]; then
  RUN_FEATURES=0
  if [ "$ALLOW_MISSING_FEATURES" = "1" ]; then
    set_state features SKIP "missing:$MISSING_FEAT (--allow-missing-features)"
    loud "FEATURE SUITE SKIPPED (missing:$MISSING_FEAT) — accepted via --allow-missing-features. NOT A PRE-MERGE GATE RESULT: the pinned scenarios did NOT run."
  else
    set_state features BLOCKED "missing:$MISSING_FEAT"
    loud "FEATURE SUITE COULD NOT RUN — missing:$MISSING_FEAT. Refusing to quietly drop scenarios: fix the prerequisite, or pass --allow-missing-features to accept a LOUD skip instead of this failure."
  fi
else
  if [ -n "$MISSING_PAVER" ]; then
    if [ "$ALLOW_MISSING_FEATURES" = "1" ]; then
      SKIP_ARGS+=(--skip-feature features/admin-paver.feature)
      loud "admin-paver scenario CANNOT run (missing:$MISSING_PAVER) — skipping that one feature LOUDLY under --allow-missing-features. NOT A FULL SUITE."
    else
      RUN_FEATURES=0
      MISSING_FEAT="admin-paver prerequisites missing:$MISSING_PAVER"
      set_state features BLOCKED "$MISSING_FEAT"
      loud "FEATURE SUITE WOULD BE INCOMPLETE — $MISSING_FEAT. Refusing to quietly drop that scenario: fix the prerequisite, or explicitly pass --skip-feature features/admin-paver.feature (LOUD partial) or --allow-missing-features."
    fi
  fi
fi

if [ "$RUN_FEATURES" = "1" ]; then
  if [ ${#SKIP_ARGS[@]} -gt 0 ]; then
    loud "running a PARTIAL suite — ${SKIP_ARGS[*]}. This is NOT a full pre-merge gate result."
    FEATURES_CMD+=("${SKIP_ARGS[@]}")
  fi
  if chrome-ctl start > /tmp/ci-features-chrome.json 2>&1; then
    if ! python3 -c 'import json,sys; sys.exit(0 if json.load(open(sys.argv[1])).get("reused") else 1)' \
         /tmp/ci-features-chrome.json; then
      CHROME_OWNED=1
    fi
  else
    set_state features BLOCKED "chrome-ctl start failed"
    loud "chrome-ctl start failed — feature suite cannot run:"
    cat /tmp/ci-features-chrome.json
  fi
fi

if [ "$RUN_FEATURES" = "1" ]; then
  if [ ${#SKIP_ARGS[@]} -gt 0 ]; then
    run_stage features "stage 5/5: pinned feature suite (PARTIAL)" "${FEATURES_CMD[@]}"
  else
    run_stage features "stage 5/5: pinned feature suite" "${FEATURES_CMD[@]}"
  fi
fi

# ------------------------------------------------------------------ summary --

note ""
note "== pre-merge gate summary =="
for st in $STAGES; do
  eval "s=\$STATE_$st; n=\$NOTE_$st"
  printf '  %-10s %-7s %s\n' "$st" "$s" "$n"
done
if [ -n "$SCENARIO_FILTER" ] || [ ${#FEATURE_ARGS[@]} -gt 0 ] || [ ${#SKIP_ARGS[@]} -gt 0 ]; then
  loud "PARTIAL RUN (scoped via --scenario/--feature/--skip-feature) — NOT a full pre-merge gate result, whatever the exit code says."
fi
case "$OVERALL" in
  0) note ""
     note "GATE GREEN — safe to merge (every stage ran and passed)." ;;
  1) loud "GATE RED — at least one stage ran and failed. Do not merge." ;;
  2) loud "GATE INCOMPLETE — a stage could not run (see summary). Do not treat this as green." ;;
esac
exit "$OVERALL"
