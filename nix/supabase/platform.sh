# supabase-platform — what Supabase Cloud provides before any user migration:
# roles, the auth and storage schemas from their own migrations, public
# buckets. Idempotent; <postgres-url> names a superuser.
#
#   supabase-platform <postgres-url>

url="${1:?usage: supabase-platform <postgres-url>}"
dir=$PWD
until [ -f "$dir/database/supabase/platform.sql" ]; do
  dir=$(dirname "$dir")
  if [ "$dir" = / ]; then
    echo "supabase-platform: no database checkout at or above $PWD" >&2
    exit 1
  fi
done
platform="$dir/database/supabase/platform.sql"

psql() { command psql "$url" -X -q -v ON_ERROR_STOP=1 "$@"; }

psql -f "$platform"

auth_url=$(printf '%s' "$url" | sed 's#://[^@/]*@#://supabase_auth_admin@#')
GOTRUE_DB_DRIVER=postgres \
GOTRUE_DB_DATABASE_URL="$auth_url" \
API_EXTERNAL_URL=http://127.0.0.1:54331 \
GOTRUE_SITE_URL=http://eae.localhost \
GOTRUE_URI_ALLOW_LIST="http://*.eae.localhost,https://*.eae.localhost" \
GOTRUE_JWT_SECRET=supabase-local \
  auth migrate

storage_url=$(printf '%s' "$url" | sed 's#://[^@/]*@#://supabase_storage_admin@#')
DATABASE_URL="$storage_url" \
AUTH_JWT_SECRET=supabase-local \
UPLOAD_FILE_SIZE_LIMIT=1610612736 \
  supabase-storage-migrate

psql -c "insert into storage.buckets (id, name, public)
         values ('wri-public-data', 'wri-public-data', true),
                ('energyaccess-storage', 'energyaccess-storage', true),
                ('geotiff-test', 'geotiff-test', true)
         on conflict (id) do nothing;"
