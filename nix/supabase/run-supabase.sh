# run-supabase — Auth (GoTrue) on :54331, Storage on :54332, PostgREST on
# :54333, plus the SMTP sink Auth and Storage mail lands in.
#
# Creates its database when missing, keeps keys.env across restarts, and
# writes paver-buckets.json for paver. Runs in the checkout root.

REPO="$PWD"
DB_LOCAL="${DB_LOCAL:-$DB_LOCAL_DEFAULT}"
DB_NAME="${DB_NAME:-$DB_NAME_DEFAULT}"
DB_URL="postgresql://postgres@$DB_LOCAL/$DB_NAME"
SUPABASE_URL="${SUPABASE_URL:-http://eae.localhost}"
KID=eae-dev
AUTH_PORT=54331
STORAGE_PORT=54332
PGREST_PORT=54333
MAIL_SMTP_PORT=54334
MAIL_TEMPLATES_PORT=54335

mkdir -p "$REPO/data/supabase/storage"

[ -f "$REPO/ea-private.jwk" ] || cp -f "$DEV_JWK_PRIVATE" "$REPO/ea-private.jwk"
[ -f "$REPO/ea.jwk" ]         || cp -f "$DEV_JWK_PUBLIC" "$REPO/ea.jwk"
[ -f "$REPO/ea-public.pem" ]  || cp -f "$DEV_PUBKEY_PEM" "$REPO/ea-public.pem"
chmod 600 "$REPO/ea-private.jwk"

# The shared ea.* stay kid-less (the legacy mock-auth path verifies
# without kid); Supabase services sign and verify with kid eae-dev.
PRIVATE_JWK=$(jq -c --arg kid "$KID" '. + {kid: $kid, use: "sig", key_ops: ["sign"]}' "$REPO/ea-private.jwk")
# Storage signs its own signed upload/download URLs with an HMAC key;
# it has to be in keys[] as well, or Storage cannot verify them.
URL_SIGNING_JWK=$(node -e 'const c = require("node:crypto"); process.stdout.write(JSON.stringify({kty: "oct", k: c.randomBytes(64).toString("base64url"), alg: "HS512", kid: "storage-url-signing"}))')
JWKS=$(jq -cn --arg kid "$KID" \
  --argjson key "$(jq -c . "$REPO/ea.jwk")" \
  --argjson signing "$URL_SIGNING_JWK" \
  '{keys: [($key + {kid: $kid, alg: "RS256"}), $signing], urlSigningKey: $signing}')

# Kept across restarts: paver-buckets.json and served pages hold these.
KEYS="$REPO/data/supabase/keys.env"
if [ ! -f "$KEYS" ]; then
  {
    printf 'SUPABASE_URL=%s\n' "$SUPABASE_URL"
    printf 'SUPABASE_ANON_KEY=%s\n' "$(node "$SIGN_JWT" "$REPO/ea-private.jwk" anon)"
    printf 'SUPABASE_SERVICE_ROLE_KEY=%s\n' "$(node "$SIGN_JWT" "$REPO/ea-private.jwk" service_role)"
    printf 'SUPABASE_S3_ACCESS_KEY_ID=%s\n' "$(openssl rand -hex 16)"
    printf 'SUPABASE_S3_SECRET_ACCESS_KEY=%s\n' "$(openssl rand -hex 32)"
    printf 'SUPABASE_S3_REGION=local\n'
  } > "$KEYS"
  chmod 600 "$KEYS"
fi
key() { sed -n "s/^$1=//p" "$KEYS"; }
ANON_KEY=$(key SUPABASE_ANON_KEY)
SERVICE_KEY=$(key SUPABASE_SERVICE_ROLE_KEY)
S3_ACCESS_KEY_ID=$(key SUPABASE_S3_ACCESS_KEY_ID)
S3_SECRET_ACCESS_KEY=$(key SUPABASE_S3_SECRET_ACCESS_KEY)

# Paver's bucket set for this stack: every platform it writes to is a
# public bucket here, and only "local" is disposable. The credentials are
# named, not written: paver reads them out of the environment run-paver gives
# it, so this file holds no secret and a worktree can share it.
PUBLIC_BASE="${SUPABASE_URL%/}/storage/v1/object/public"
jq -n \
  --arg region "$(key SUPABASE_S3_REGION)" \
  --arg public "$PUBLIC_BASE" \
  '[{name: "world", provider: "supabase", bucket: "wri-public-data", directory: "EnergyAccess/paver-outputs"},
    {name: "india", provider: "supabase", bucket: "energyaccess-storage", directory: "paver-outputs"},
    {name: "local", provider: "supabase", bucket: "geotiff-test", directory: "repave", scratch: true}]
   | map(. + {endpoint: "http://127.0.0.1:54332/s3", public: $public, region: $region,
       key: "$SUPABASE_S3_ACCESS_KEY_ID", secret: "$SUPABASE_S3_SECRET_ACCESS_KEY"})' \
  > "$REPO/data/supabase/paver-buckets.json"
chmod 600 "$REPO/data/supabase/paver-buckets.json"

# Create, bootstrap and migrate eae_supabase when it is missing.
DB_EXISTS=$(psql "postgresql://$DB_LOCAL/postgres" -X -Atc "select 1 from pg_database where datname = '$DB_NAME'")
if [ -z "$DB_EXISTS" ]; then
  psql "postgresql://$DB_LOCAL/postgres" -X -q -v ON_ERROR_STOP=1 \
    -c "do \$\$ begin if not exists (select from pg_roles where rolname = 'postgres') then create role postgres superuser login; end if; end \$\$" \
    -c "create database \"$DB_NAME\" owner postgres"
  supabase-platform "$DB_URL"
fi
export DB_LOCAL DB_NAME
db migration up

PIDS=""
AUTH_LOG="$REPO/data/supabase/auth.log"
STORAGE_LOG="$REPO/data/supabase/storage.log"
PGREST_LOG="$REPO/data/supabase/postgrest.log"
MAIL_LOG="$REPO/data/supabase/mail.log"

(
  export GOTRUE_DB_DRIVER=postgres
  export GOTRUE_DB_DATABASE_URL="postgresql://supabase_auth_admin@$DB_LOCAL/$DB_NAME"
  export GOTRUE_API_HOST=127.0.0.1
  export GOTRUE_API_PORT="$AUTH_PORT"
  export API_EXTERNAL_URL="$SUPABASE_URL/auth/v1"
  export GOTRUE_SITE_URL="$SUPABASE_URL"
  export GOTRUE_URI_ALLOW_LIST="http://*.eae.localhost/**,https://*.eae.localhost/**,$SUPABASE_URL/**"
  export GOTRUE_JWT_SECRET=supabase-local
  export GOTRUE_JWT_KEYS="[$PRIVATE_JWK]"
  export GOTRUE_JWT_AUD=authenticated
  export GOTRUE_JWT_DEFAULT_GROUP_NAME=authenticated
  export GOTRUE_JWT_ADMIN_ROLES=service_role
  export GOTRUE_JWT_EXP=3600
  export GOTRUE_JWT_ISSUER="$SUPABASE_URL/auth/v1"
  export GOTRUE_SMTP_HOST=127.0.0.1
  export GOTRUE_SMTP_PORT="$MAIL_SMTP_PORT"
  export GOTRUE_SMTP_ADMIN_EMAIL=dev@eae.localhost
  export GOTRUE_MAILER_URLPATHS_CONFIRMATION=/auth/v1/verify
  export GOTRUE_MAILER_URLPATHS_RECOVERY=/auth/v1/verify
  export GOTRUE_MAILER_URLPATHS_EMAIL_CHANGE=/auth/v1/verify
  export GOTRUE_MAILER_AUTOCONFIRM="${GOTRUE_MAILER_AUTOCONFIRM:-true}"
  for email in $(jq -r 'keys[] | select(startswith("mailer_subjects_")) | ltrimstr("mailer_subjects_")' "$MAIL_TEMPLATES/auth.json"); do
    EMAIL=$(printf %s "$email" | tr a-z A-Z)
    export "GOTRUE_MAILER_SUBJECTS_$EMAIL=$(jq -r --arg k "mailer_subjects_$email" '.[$k]' "$MAIL_TEMPLATES/auth.json")"
    export "GOTRUE_MAILER_TEMPLATES_$EMAIL=http://127.0.0.1:$MAIL_TEMPLATES_PORT/$email.html"
  done
  export GOTRUE_DISABLE_SIGNUP=false
  export GOTRUE_EXTERNAL_EMAIL_ENABLED=true
  export GOTRUE_EXTERNAL_PHONE_ENABLED=false
  export GOTRUE_LOG_LEVEL=info
  exec auth serve
) >>"$AUTH_LOG" 2>&1 &
PIDS="$PIDS $!"

(
  export SERVER_HOST=127.0.0.1
  export SERVER_PORT="$STORAGE_PORT"
  export DATABASE_URL="postgresql://supabase_storage_admin@$DB_LOCAL/$DB_NAME"
  export STORAGE_BACKEND=file
  export STORAGE_FILE_BACKEND_PATH="$REPO/data/supabase/storage"
  export TENANT_ID=local
  export SERVER_REGION=local
  export AUTH_JWT_SECRET=supabase-local
  export AUTH_JWT_ALGORITHM=RS256
  export JWT_JWKS="$JWKS"
  export ANON_KEY="$ANON_KEY"
  export SERVICE_KEY="$SERVICE_KEY"
  export UPLOAD_FILE_SIZE_LIMIT=1610612736
  export UPLOAD_FILE_SIZE_LIMIT_STANDARD=1610612736
  export S3_PROTOCOL_ENABLED=true
  export S3_PROTOCOL_ACCESS_KEY_ID="$S3_ACCESS_KEY_ID"
  export S3_PROTOCOL_ACCESS_KEY_SECRET="$S3_SECRET_ACCESS_KEY"
  export STORAGE_S3_REGION=local
  export OTEL_METRICS_ENABLED=false
  export PROMETHEUS_METRICS_ENABLED=false
  export LOG_LEVEL=info
  exec supabase-storage
) >>"$STORAGE_LOG" 2>&1 &
PIDS="$PIDS $!"

(
  export PGRST_DB_URI="postgresql://authenticator@$DB_LOCAL/$DB_NAME"
  export PGRST_DB_SCHEMAS=public
  export PGRST_DB_ANON_ROLE=anon
  export PGRST_JWT_SECRET="$JWKS"
  export PGRST_JWT_ROLE_CLAIM_KEY=.role
  export PGRST_SERVER_HOST=127.0.0.1
  export PGRST_SERVER_PORT="$PGREST_PORT"
  exec postgrest
) >>"$PGREST_LOG" 2>&1 &
PIDS="$PIDS $!"

(
  exec node "$MAIL_SINK" "$REPO/data/supabase/mailbox.mbox" "$MAIL_SMTP_PORT" \
    "$MAIL_TEMPLATES/templates" "$MAIL_TEMPLATES_PORT"
) >>"$MAIL_LOG" 2>&1 &
PIDS="$PIDS $!"

tail -f "$AUTH_LOG" 2>/dev/null | sed 's/.*/\x1b[31mAUTH: &\x1b[0m/' &
PIDS="$PIDS $!"
tail -f "$STORAGE_LOG" 2>/dev/null | sed 's/.*/\x1b[32mSTORAGE: &\x1b[0m/' &
PIDS="$PIDS $!"
tail -f "$PGREST_LOG" 2>/dev/null | sed 's/.*/\x1b[33mPGREST: &\x1b[0m/' &
PIDS="$PIDS $!"
tail -f "$MAIL_LOG" 2>/dev/null | sed 's/.*/\x1b[35mMAIL: &\x1b[0m/' &
PIDS="$PIDS $!"

cleanup() {
  echo ""
  echo "Stopping Supabase services..."
  for pid in $PIDS; do
    kill "$pid" 2>/dev/null || true
  done
  wait 2>/dev/null || true
  exit
}
trap cleanup INT TERM

echo "Supabase stack:"
echo "  Auth:      http://127.0.0.1:$AUTH_PORT"
echo "  Storage:   http://127.0.0.1:$STORAGE_PORT"
echo "  PostgREST: http://127.0.0.1:$PGREST_PORT"
echo "  Mailbox:   $REPO/data/supabase/mailbox.mbox"
echo "  keys:      $REPO/data/supabase/keys.env"
echo "Press Ctrl+C to stop."
wait
