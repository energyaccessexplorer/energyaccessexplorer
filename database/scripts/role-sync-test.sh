#!/usr/bin/env bash
# role-sync-test — public.users.role reaching Auth's app_metadata, against a
# throwaway database on the local cluster and a local Auth of its own, so the
# session a user gets after a role change carries the new role while the token
# they already hold keeps the one it was issued with.
#
#   database/scripts/role-sync-test.sh
#
# Needs the devShell: psql, supabase-platform, supabase (CLI), auth, curl, jq.

set -euo pipefail

DB_LOCAL=${DB_LOCAL:-localhost:5432}
ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
DB_NAME="eae_role_sync_test_$$"
URL="postgresql://postgres@$DB_LOCAL/$DB_NAME"
AUTH_PORT=${AUTH_PORT:-54351}
AUTH=http://127.0.0.1:$AUTH_PORT

ADMIN_USER=00000000-0000-0000-0000-0000000000a0
EMAIL=token@role-sync.test
PASSWORD=role-sync-test-password

AUTH_PID=
LOG=$(mktemp)
cleanup() {
	local rc=$?
	if [ -n "$AUTH_PID" ]; then
		kill "$AUTH_PID" 2>/dev/null || true
		wait "$AUTH_PID" 2>/dev/null || true
	fi
	rm -f "$LOG"
	psql "postgresql://$DB_LOCAL/postgres" -X -q \
		-c "drop database if exists \"$DB_NAME\" with (force)" >/dev/null 2>&1 || true
	exit $rc
}
trap cleanup EXIT

fail() {
	echo "role-sync-test: $*" >&2
	exit 1
}

step() {
	printf '[%3ss] %s\n' "$SECONDS" "$*"
}

step "Creating $DB_NAME..."
psql "postgresql://$DB_LOCAL/postgres" -X -q -v ON_ERROR_STOP=1 \
	-c "create database \"$DB_NAME\" owner postgres"
supabase-platform "$URL" >/dev/null
PGSSLMODE=disable supabase db push --db-url "$URL" --workdir "$ROOT/database" --yes \
	>"$LOG" 2>&1 || {
	cat "$LOG" >&2
	exit 1
}

step "Checking the trigger..."
psql "$URL" -X -q -v ON_ERROR_STOP=1 -f "$ROOT/database/scripts/role-sync-test.sql"

step "Starting Auth on port $AUTH_PORT..."
GOTRUE_DB_DRIVER=postgres \
GOTRUE_DB_DATABASE_URL="postgresql://supabase_auth_admin@$DB_LOCAL/$DB_NAME" \
GOTRUE_API_HOST=127.0.0.1 \
GOTRUE_API_PORT="$AUTH_PORT" \
API_EXTERNAL_URL="$AUTH" \
GOTRUE_SITE_URL="$AUTH" \
GOTRUE_JWT_SECRET=supabase-local \
GOTRUE_JWT_AUD=authenticated \
GOTRUE_JWT_DEFAULT_GROUP_NAME=authenticated \
GOTRUE_JWT_EXP=3600 \
GOTRUE_JWT_ADMIN_ROLES=service_role \
GOTRUE_MAILER_AUTOCONFIRM=true \
GOTRUE_DISABLE_SIGNUP=false \
GOTRUE_EXTERNAL_EMAIL_ENABLED=true \
GOTRUE_EXTERNAL_PHONE_ENABLED=false \
GOTRUE_LOG_LEVEL=error \
	auth serve >"$LOG" 2>&1 &
AUTH_PID=$!

for _ in $(seq 60); do
	curl -fsS "$AUTH/health" >/dev/null 2>&1 && break
	kill -0 "$AUTH_PID" 2>/dev/null || {
		cat "$LOG" >&2
		fail "auth exited"
	}
	sleep 0.5
done
curl -fsS "$AUTH/health" >/dev/null 2>&1 || {
	cat "$LOG" >&2
	fail "auth never became healthy"
}

# claim reads a field of the token's payload — jq's // makes a missing role the
# guest it stands for.
claim() {
	local payload
	payload=$(cut -d. -f2 <<<"$1" | tr -- '_-' '/+')
	while [ $((${#payload} % 4)) -ne 0 ]; do payload="$payload="; done
	printf '%s' "$payload" | base64 -d | jq -r "$2"
}

post() { # post <path> <json> -> the response body, failing on anything but 2xx
	curl -fsS -X POST "$AUTH$1" -H 'Content-Type: application/json' -d "$2"
}

step "Signing up..."
signedup=$(post /signup "$(jq -nc --arg e "$EMAIL" --arg p "$PASSWORD" '{email: $e, password: $p}')")
token=$(jq -r .access_token <<<"$signedup")
refresh=$(jq -r .refresh_token <<<"$signedup")
[ -n "$token" ] && [ "$token" != null ] || fail "signup returned no session: $signedup"

got=$(claim "$token" '.app_metadata.role // "guest"')
[ "$got" = guest ] || fail "a new signup's token says role '$got'"
echo "ok: a new signup's token is guest"

step "Promoting to admin in public.users..."
psql "$URL" -X -q -v ON_ERROR_STOP=1 <<SQL
select set_config('request.jwt.claims', '{"sub":"$ADMIN_USER","role":"authenticated"}', false) \g /dev/null
update public.users set role = 'admin' where email = '$EMAIL';
SQL

got=$(claim "$token" '.app_metadata.role // "guest"')
[ "$got" = guest ] || fail "the token issued before the promotion now says role '$got'"
echo "ok: the old token keeps its old claims"

step "Refreshing the session..."
refreshed=$(post '/token?grant_type=refresh_token' "$(jq -nc --arg r "$refresh" '{refresh_token: $r}')")
token=$(jq -r .access_token <<<"$refreshed")
[ -n "$token" ] && [ "$token" != null ] || fail "refresh returned no session: $refreshed"
refresh=$(jq -r .refresh_token <<<"$refreshed")

got=$(claim "$token" '.app_metadata.role')
[ "$got" = admin ] || fail "a refreshed token says role '$got', not admin"
[ "$(jq -r .user.app_metadata.role <<<"$refreshed")" = admin ] || fail "the refreshed user says $refreshed"
echo "ok: a refreshed session carries the new role"

step "Signing in again..."
signedin=$(post '/token?grant_type=password' "$(jq -nc --arg e "$EMAIL" --arg p "$PASSWORD" '{email: $e, password: $p}')")
got=$(claim "$(jq -r .access_token <<<"$signedin")" '.app_metadata.role')
[ "$got" = admin ] || fail "a new session says role '$got', not admin"
echo "ok: a fresh session carries the new role"

step "Demoting to guest..."
psql "$URL" -X -q -v ON_ERROR_STOP=1 <<SQL
select set_config('request.jwt.claims', '{"sub":"$ADMIN_USER","role":"authenticated"}', false) \g /dev/null
update public.users set role = 'guest' where email = '$EMAIL';
SQL
refreshed=$(post '/token?grant_type=refresh_token' "$(jq -nc --arg r "$refresh" '{refresh_token: $r}')")
got=$(claim "$(jq -r .access_token <<<"$refreshed")" '.app_metadata.role')
[ "$got" = guest ] || fail "a demoted user's session says role '$got'"
echo "ok: a demotion reaches the next session too"

echo "role-sync-test: ok"
