#!/bin/bash
# run-paver — paver on $PAVER_SOCKET for the environment the Machine runs in.
#
#   SUPABASE_URL           the project; its JWKS checks tokens, its Storage
#                          holds the buckets
#   SUPABASE_SECRET_KEY    secret API key paver writes into Storage with
#   PAVER_BUCKETS          JSON list of {name, bucket, directory}: the buckets
#                          admin names (world, ...), all in the project's Storage
#   PAVER_EXTERNAL_BUCKETS optional JSON list of complete bucket entries kept
#                          outside Supabase, credentials included (a secret,
#                          from the environment file's workers.external_buckets)
#   PAVER_ORIGINS          comma-separated host patterns allowed to open the
#                          progress WebSocket

set -euo pipefail
: "${SUPABASE_URL:?}" "${SUPABASE_SECRET_KEY:?}" "${PAVER_BUCKETS:?}" "${PAVER_ORIGINS:?}"
: "${PAVER_SOCKET:=/tmp/paver.sock}" "${PAVER_DIR:=/tmp/paver}"

mkdir -p "$PAVER_DIR/work"

# The credentials reach jq through its environment, and its errors could echo
# them: the list is checked first, quietly.
export PAVER_EXTERNAL_BUCKETS=${PAVER_EXTERNAL_BUCKETS:-[]}
jq -e -n '$ENV.PAVER_EXTERNAL_BUCKETS | fromjson | type == "array"' >/dev/null 2>&1 ||
  { echo "run-paver: PAVER_EXTERNAL_BUCKETS is not a JSON array" >&2; exit 1; }
PAVER_BUCKETS_JSON=$(jq -nc \
  --argjson buckets "$PAVER_BUCKETS" \
  --arg url "$SUPABASE_URL" \
  '($buckets | map({name, provider: "supabase", bucket, directory,
      public: ($url + "/storage/v1/object/public"),
      storage: ($url + "/storage/v1"),
      service_key: $ENV.SUPABASE_SECRET_KEY})) + ($ENV.PAVER_EXTERNAL_BUCKETS | fromjson)')
export PAVER_BUCKETS_JSON
unset PAVER_EXTERNAL_BUCKETS SUPABASE_SECRET_KEY

exec paver \
  -jwks "$SUPABASE_URL/auth/v1/.well-known/jwks.json" \
  -socket "$PAVER_SOCKET" \
  -tmpdir "$PAVER_DIR/work" \
  -origins "$PAVER_ORIGINS" \
  -log /dev/stdout
