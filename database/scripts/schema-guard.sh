# shellcheck shell=bash
# schema-guard — fail unless a database has exactly the migrations committed
# to the tree above the working directory. The check every step that replaces
# a database's contents runs before it writes: a load into a database that is
# behind the tree truncates first and then copies columns it may not have,
# leaving nothing behind; and migrations applied later meet data the tree and
# the database no longer agree on.
#
#   schema-guard <postgres-url>
#
# Read only. A password comes from PGPASSWORD, as for psql.

set -euo pipefail

export DO_NOT_TRACK=1
export PGOPTIONS="-c client_min_messages=warning"

NAME=schema-guard
die() {
	echo "$NAME: $*" >&2
	exit 1
}

[ $# = 1 ] || die "usage: schema-guard <postgres-url>"
url=$1

root=$PWD
while [ "$root" != / ]; do
	if [ -f "$root/sql/.pgdelta-export.json" ]; then
		break
	fi
	if [ -f "$root/database/sql/.pgdelta-export.json" ]; then
		root=$root/database
		break
	fi
	root=$(dirname "$root")
done
[ -f "$root/sql/.pgdelta-export.json" ] || die "no database tree at or above $PWD"

committed=$(
	find "$root/supabase/migrations" -maxdepth 1 -name '*.sql' -exec basename {} \; |
		sed -n 's/^\([0-9][0-9]*\)_.*\.sql$/\1/p' | sort
)
[ -n "$committed" ] || die "no migrations in $root/supabase/migrations"

where=${url#*://}
where=${where#*@}

psql_url() {
	command psql "$url" -X -q -At -v ON_ERROR_STOP=1 "$@" || die "cannot read $where"
}

behind() {
	local target=${MIGRATE_TARGET:-${DB_ENVIRONMENT:-}}
	echo "$NAME: $*" >&2
	echo "$NAME: apply them first: db migration up" >&2
	[ "$target" = local ] ||
		echo "$NAME: a hosted project applies them with: nix run .#deploy -- ${target:-<environment>} supabase" >&2
	exit 1
}

have=$(psql_url -c "select to_regclass('supabase_migrations.schema_migrations') is not null")
[ "$have" = t ] || behind "the migrations have never been applied to $where"

applied=$(psql_url -c "select version from supabase_migrations.schema_migrations order by version")
pending=$(comm -23 <(printf '%s\n' "$committed") <(printf '%s\n' "$applied") | grep . || true)
unknown=$(comm -13 <(printf '%s\n' "$committed") <(printf '%s\n' "$applied") | grep . || true)

if [ -n "$unknown" ]; then
	die "$where has migrations this tree lacks: $(printf '%s' "$unknown" | tr '\n' ' ')
$NAME: it was migrated by a checkout ahead of this one; migrate from that checkout, or restore the database from this tree"
fi
[ -z "$pending" ] ||
	behind "$(printf '%s\n' "$pending" | grep -c .) committed migration(s) not applied to $where: $(printf '%s' "$pending" | tr '\n' ' ')"

echo "$NAME: $(printf '%s\n' "$committed" | grep -c .) committed migrations applied to $where"
