#!/bin/bash
# departer-build <builds dir> <build id> <os> — departer's build script: the
# offroad export for the geographies in <builds dir>/<build id>, uploaded to
# $DEPARTER_BUCKET. The last line printed is the download link departer
# reports.
set -euo pipefail

builds=$1 id=$2 os=$3
zip="energyaccessexplorer-$id.zip"

# The exported program must run without the build Machine's C libraries.
export CGO_ENABLED=0

cd "$OFFROAD_WORKSPACE"
IDSFILE="$builds/$id" ID="$id" bmake gobuild website tool fetch zip "os=$os"

curl -fsS -X POST \
  -H @<(printf 'apikey: %s\nAuthorization: Bearer %s\n' "$SUPABASE_SECRET_KEY" "$SUPABASE_SECRET_KEY") \
  -H "Content-Type: application/zip" \
  -H "x-upsert: true" \
  --data-binary "@$zip" \
  "$SUPABASE_URL/storage/v1/object/$DEPARTER_BUCKET/$zip" >/dev/null
rm -f "$zip"

echo "$SUPABASE_URL/storage/v1/object/public/$DEPARTER_BUCKET/$zip"
