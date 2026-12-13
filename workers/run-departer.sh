#!/bin/bash
# run-departer — departer on $DEPARTER_SOCKET for the environment the Machine
# runs in. offroad builds in place and clones the apps into its workspace, so
# it runs from a writable copy.
#
#   SUPABASE_URL         the project: tokens, the data an export holds, and
#                        the Storage its zips go to
#   SUPABASE_ANON_KEY    its publishable key, for the REST API
#   SUPABASE_SECRET_KEY  secret API key the zips are uploaded with
#   DEPARTER_BUCKET      public bucket for the zips
#   OFFROAD_STORAGE_URL  the public base the datasets' files are named under

set -euo pipefail
: "${SUPABASE_URL:?}" "${SUPABASE_ANON_KEY:?}" "${SUPABASE_SECRET_KEY:?}"
: "${DEPARTER_BUCKET:?}" "${OFFROAD_STORAGE_URL:?}"
: "${DEPARTER_SOCKET:=/tmp/departer.sock}" "${DEPARTER_DIR:=/tmp/departer}"

mkdir -p "$DEPARTER_DIR/builds"

rm -rf "$DEPARTER_DIR/offroad"
cp -R "$OFFROAD_SRC" "$DEPARTER_DIR/offroad"
chmod -R u+w "$DEPARTER_DIR/offroad"
touch "$DEPARTER_DIR/offroad/.env"

export OFFROAD_WORKSPACE="$DEPARTER_DIR/offroad"
export API="$SUPABASE_URL/rest/v1"
export API_KEY="$SUPABASE_ANON_KEY"
export STORAGE_URL="$OFFROAD_STORAGE_URL"

exec departer \
  -jwks "$SUPABASE_URL/auth/v1/.well-known/jwks.json" \
  -socket "$DEPARTER_SOCKET" \
  -tmpdir "$DEPARTER_DIR/builds" \
  -script "$DEPARTER_BUILD" \
  -role master -role root -role leader
