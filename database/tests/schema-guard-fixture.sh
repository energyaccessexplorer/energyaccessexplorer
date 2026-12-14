#!/usr/bin/env bash
# schema-guard-fixture — proves db schema guard, and with it the guard the
# load runs before it replaces a database, refuses an out-of-date database and
# names the command that brings it up to date. Works on a copy of database/
# and a scratch database of its own; needs a local Postgres cluster and db on
# PATH (nix develop ./database).
#
#   bash database/tests/schema-guard-fixture.sh

set -euo pipefail

command -v db >/dev/null || {
	echo "schema-guard-fixture: db is not on PATH (nix develop ./database)" >&2
	exit 2
}

DATABASE_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
DB_LOCAL=${DB_LOCAL:-localhost:5432}
export DB_NAME=${DB_NAME:-eae_schema_guard_fixture}
export DB_URL="postgresql://postgres@$DB_LOCAL/$DB_NAME"
export DO_NOT_TRACK=1
unset DB_ENVIRONMENT MIGRATE_TARGET

WORK=$(mktemp -d)
drop_db() {
	psql "postgresql://$DB_LOCAL/postgres" -X -q \
		-c "drop database if exists \"$DB_NAME\" with (force)" >/dev/null 2>&1 || true
}
cleanup() {
	drop_db
	rm -rf "$WORK"
}
trap cleanup EXIT
drop_db

cp -R "$DATABASE_DIR/sql" "$DATABASE_DIR/supabase" "$DATABASE_DIR/scripts" "$WORK/"
cd "$WORK"

status=0
ok() { printf 'ok   %s\n' "$*"; }
fail() {
	printf 'FAIL %s\n' "$*" >&2
	status=1
}

try() {
	set +e
	out=$("$@" </dev/null 2>&1)
	code=$?
	set -e
}

passes() {
	try "$@"
	if [ "$code" = 0 ]; then
		ok "$*"
	else
		printf '%s\n' "$out" >&2
		fail "$* exited $code"
	fi
}

refuses() {
	local want=$1
	shift
	try "$@"
	if [ "$code" = 0 ]; then
		fail "$* passed"
		return
	fi
	if grep -Fq -- "$want" <<<"$out"; then
		ok "$* refused with: $want"
	else
		printf '%s\n' "$out" >&2
		fail "$* did not say: $want"
	fi
}

migration="supabase/migrations/$(date -u +%Y%m%d%H%M%S)_fixture_guard.sql"

passes db reset
passes db schema guard

cat >"$migration" <<'SQL'
-- pg-delta schema apply --dry-run
BEGIN;
SET LOCAL search_path = pg_catalog;
ALTER TABLE "public"."categories" ADD COLUMN "fixture_guard" text;
COMMIT;
SQL
refuses "db migration up" db schema guard
passes db migration up
refuses "db schema export" db schema guard
passes db schema export
passes db schema guard

printf '\nalter table "public"."categories"\n  add column "fixture_sql_only" text;\n' \
	>>sql/public/tables/categories.sql
refuses "db migration new <name>" db schema guard
sleep 1
passes db migration new fixture_sql_only
passes db migration up
passes db schema guard

psql "$DB_URL" -X -q -c 'alter table public.categories add column fixture_drift text'
refuses "Drift detected" db schema guard
psql "$DB_URL" -X -q -c 'alter table public.categories drop column fixture_drift'
passes db schema guard

if [ "$status" = 0 ]; then
	echo "schema-guard-fixture: ok"
else
	echo "schema-guard-fixture: FAILED" >&2
fi
exit "$status"
