# supabase-load — copy the legacy database into a Supabase project; the db
# step of migrate-infra.
#
# Dumps the legacy tables from production (through an ssh tunnel to
# SOURCE_SSH) or SOURCE_DB_URL, loads them into TARGET_DB_URL, checks every
# table against the source, merges users whose emails differ only in case,
# and gives every user an Auth account with the same id, app_metadata.role
# and no password (LOAD_PASSWORD when set). Existing Auth accounts keep
# their password; reruns replace the public data and refresh roles.
#
# Refuses to start unless the target has every migration committed here: it
# replaces what a project holds, and a project behind the tree has no columns
# to replace it with.
#
# Run through migrate-infra, which sets these from the flake's migrate-targets:
#
#   TARGET_DB_URL       postgresql://postgres.<ref>@<pooler>:<port>/postgres
#   TARGET_DB_PASSWORD  its password, if it takes one (kept out of the URL: it needs no encoding)
#   TARGET_URL          https://<ref>.supabase.co
#   TARGET_SECRET_KEY   a secret API key (sb_secret_…)
#   SOURCE_DB_URL       the legacy database; production's, through SOURCE_SSH, when empty
#   SOURCE_NAME         what to call it in the output
#   SOURCE_SSH          ssh host whose /etc/postgrest/ea.conf names production
#   SOURCE_TUNNEL_PORT  local port of the tunnel to production
#   LOAD_PASSWORD       optional password for every account it creates
#   LOAD_TEST_USERS     optional comma-separated emails that get LOAD_TEST_PASSWORD

set -euo pipefail

: "${TARGET_DB_URL:?}" "${TARGET_URL:?}" "${TARGET_SECRET_KEY:?}"
TARGET_DB_PASSWORD=${TARGET_DB_PASSWORD:-}
: "${SOURCE_NAME:?}"
SOURCE_DB_URL=${SOURCE_DB_URL:-}
[ -n "$SOURCE_DB_URL" ] || : "${SOURCE_SSH:?}" "${SOURCE_TUNNEL_PORT:?}"
LOAD_PASSWORD=${LOAD_PASSWORD:-}
LOAD_TEST_USERS=${LOAD_TEST_USERS:-}
TABLES=(categories geographies users datasets access datasets_permissions follows snapshots events_queue)
# Production keeps every table in public; the Supabase schema moved these.
declare -A MOVED=([events_queue]=private)
target_table() {
	echo "${MOVED[$1]:-public}.$1"
}
REPO=${REPO:-$PWD}

WORK=$(mktemp -d)
close_tunnel() {
	[ ! -S "$WORK/ssh.sock" ] || ssh -S "$WORK/ssh.sock" -O exit "$SOURCE_SSH" 2>/dev/null || true
}
cleanup() {
	close_tunnel
	rm -rf "$WORK"
}
trap cleanup EXIT

step() {
	printf '[%4ss] %s\n' "$SECONDS" "$*"
}

target() {
	PGPASSWORD=$TARGET_DB_PASSWORD psql "$TARGET_DB_URL" -X -q -v ON_ERROR_STOP=1 "$@"
}

step "Checking that $TARGET_URL has every committed migration..."
PGPASSWORD=$TARGET_DB_PASSWORD supabase-schema-guard "$TARGET_DB_URL"

if [ -n "$SOURCE_DB_URL" ]; then
	source_uri=$SOURCE_DB_URL
else
	step "Reading production's connection from $SOURCE_SSH..."
	prod_uri=$(ssh "$SOURCE_SSH" "awk -F'\"' '/^db-uri/{print \$2}' /etc/postgrest/ea.conf")
	prod_addr=$(sed -E 's|^[^@]*@([^/?]*).*|\1|' <<<"$prod_uri")
	prod_host=${prod_addr%:*}
	prod_port=5432
	[ "$prod_addr" = "$prod_host" ] || prod_port=${prod_addr##*:}
	ssh -f -N -M -S "$WORK/ssh.sock" -o ExitOnForwardFailure=yes \
		-L "$SOURCE_TUNNEL_PORT:$prod_host:$prod_port" "$SOURCE_SSH"
	source_uri=$(sed -E "s|@[^/?]*|@localhost:$SOURCE_TUNNEL_PORT|" <<<"$prod_uri")
fi

# Legacy RLS reads the role from this GUC; root sees every row. Not pg_dump:
# its empty search_path breaks policies whose functions name tables unqualified.
prod() {
	PGOPTIONS="-c user.role=root" psql "$source_uri" -X -q -v ON_ERROR_STOP=1 "$@"
}

# Same text output on both servers, so the dump keeps every digit and the
# checksums compare values. Set per session: the pooler drops startup options,
# and Supabase defaults extra_float_digits to 0, which rounds doubles.
OUTPUT_FORMAT="set timezone = 'UTC'; set datestyle = 'ISO, MDY'; set extra_float_digits = 3;"

declare -A COLS
for t in "${TABLES[@]}"; do
	COLS[$t]=$(prod -At -c "select string_agg(quote_ident(column_name), ', ' order by ordinal_position)
		from information_schema.columns where table_schema = 'public' and table_name = '$t'")
done

# Rows, and an md5 over every row's text in a collation-independent order.
summary() {
	local side=$1 table
	for t in "${TABLES[@]}"; do
		table=public.$t
		[ "$side" = source ] || table=$(target_table "$t")
		printf '%s\n' "select '$t', count(*), md5(coalesce(string_agg(r, E'\\n' order by r collate \"C\"), ''))
			from (select row(${COLS[$t]})::text r from $table) x union all"
	done
	echo "select null, null, null where false;"
}

step "Dumping ${#TABLES[@]} tables from $SOURCE_NAME..."
{
	echo "begin isolation level repeatable read read only;"
	echo "$OUTPUT_FORMAT"
	for t in "${TABLES[@]}"; do
		printf '%s\n' "\\echo '         $t'" "\\copy (select ${COLS[$t]} from public.$t) to '$WORK/$t.copy'"
	done
	printf '%s\n' "\\echo '         checksums'" "\\o $WORK/source-summary"
	summary source
	printf '%s\n' "\\o $WORK/source-skipped"
	echo "select table_name, (xpath('/row/c/text()', query_to_xml(format('select count(*) as c from public.%I', table_name), false, true, '')))[1]
		from information_schema.tables where table_schema = 'public' and table_type = 'BASE TABLE'
		and table_name <> all ('{$(IFS=,; echo "${TABLES[*]}")}') order by 1;"
	printf '%s\n' "\\o $WORK/source-emails"
	echo "select distinct lower(email) from public.users order by 1;"
	printf '%s\n' "\\o"
	echo "commit;"
} | prod -At -F ' '
close_tunnel
if [ -s "$WORK/source-skipped" ]; then
	step "Not copied, not in the Supabase schema: $(awk '{printf "%s%s (%s rows)", sep, $1, $2; sep=", "}' "$WORK/source-skipped")."
fi

step "Loading into $TARGET_URL..."
{
	echo "set session_replication_role = replica;"
	echo "$OUTPUT_FORMAT"
	echo "truncate $(for t in "${TABLES[@]}"; do target_table "$t"; done | paste -sd, -) cascade;"
	for t in "${TABLES[@]}"; do
		printf '%s\n' "\\echo '         $t ($(wc -l <"$WORK/$t.copy" | tr -d ' ') rows)'"
		echo "copy $(target_table "$t") (${COLS[$t]}) from stdin;"
		cat "$WORK/$t.copy"
		echo '\.'
	done
} | target

step "Comparing every table with $SOURCE_NAME..."
{ echo "$OUTPUT_FORMAT"; summary target; } | target -At -F ' ' >"$WORK/target-summary"
diff "$WORK/source-summary" "$WORK/target-summary" >&2 ||
	{ echo "table contents differ (< $SOURCE_NAME, > $TARGET_URL)" >&2; exit 1; }
step "Every table matches $SOURCE_NAME: $(awk '{printf "%s%s=%s", sep, $1, $2; sep=", "}' "$WORK/source-summary")."

step "Merging users whose emails differ only in case..."
# Before the accounts exist, it reports every user as lacking one.
target -f "$REPO/database/scripts/dedupe-users.sql" 2>&1 | { grep -v 'no Auth account' || true; }

# The key and the body, which can hold a password, stay off the command line.
auth() {
	printf '%s' "$3" | curl -s -o "$WORK/auth.out" -w '%{http_code}' -X "$1" "$TARGET_URL/auth/v1/admin/users$2" \
		-H @<(printf 'apikey: %s\nAuthorization: Bearer %s\n' "$TARGET_SECRET_KEY" "$TARGET_SECRET_KEY") \
		-H "Content-Type: application/json" --data-binary @-
}

target -At -F $'\t' -c "select id, email, coalesce(role::text, 'guest') from public.users order by email" >"$WORK/users"
total=$(wc -l <"$WORK/users" | tr -d ' ')
step "Creating Auth accounts for $total users..."
created=0 updated=0 failed=0 done_=0
progress() {
	if [ -t 1 ]; then
		printf '\r         %d/%d (%d created, %d updated, %d failed)' "$done_" "$total" "$created" "$updated" "$failed"
		[ "$done_" != "$total" ] || echo
	elif [ $((done_ % 100)) = 0 ] || [ "$done_" = "$total" ]; then
		printf '         %d/%d\n' "$done_" "$total"
	fi
}
while IFS=$'\t' read -r id email role; do
	done_=$((done_ + 1))
	meta=$(jq -nc --arg role "$role" '{role: $role, provider: "email", providers: ["email"]}')
	status=$(auth POST "" "$(LOAD_PASSWORD=$LOAD_PASSWORD jq -nc --arg id "$id" --arg email "$email" --argjson meta "$meta" \
		'{id: $id, email: $email, email_confirm: true, app_metadata: $meta} + if $ENV.LOAD_PASSWORD == "" then {} else {password: $ENV.LOAD_PASSWORD} end')")
	case $status in
		200 | 201) created=$((created + 1)); progress; continue ;;
		409 | 422) status=$(auth PUT "/$id" "$(jq -nc --argjson meta "$meta" '{app_metadata: $meta}')") ;;
	esac
	if [ "$status" = 200 ]; then
		updated=$((updated + 1))
	else
		[ ! -t 1 ] || echo
		echo "no Auth account for $email ($id): HTTP $status $(head -c 200 "$WORK/auth.out")" >&2
		failed=$((failed + 1))
	fi
	progress
done <"$WORK/users"

# Accounts created on the project itself have no row in the source's data.
target -c "insert into public.users (id, email)
	select id, email from auth.users where id not in (select id from public.users)
	on conflict do nothing"

if [ -n "$LOAD_TEST_USERS" ]; then
	: "${LOAD_TEST_PASSWORD:?LOAD_TEST_USERS needs LOAD_TEST_PASSWORD}"
	IFS=, read -ra test_users <<<"$LOAD_TEST_USERS"
	for email in "${test_users[@]}"; do
		id=$(echo "select id from auth.users where lower(email) = lower(:'email')" | target -At -v email="$email")
		[ -n "$id" ] || { echo "no Auth account for test user $email" >&2; failed=$((failed + 1)); continue; }
		status=$(auth PUT "/$id" "$(LOAD_TEST_PASSWORD=$LOAD_TEST_PASSWORD jq -nc '{password: $ENV.LOAD_TEST_PASSWORD}')")
		[ "$status" = 200 ] || { echo "password for $email: HTTP $status" >&2; failed=$((failed + 1)); }
	done
fi

step "Auth accounts: $created created, $updated updated, $failed failed."

step "Checking users against $SOURCE_NAME..."
# Each row names a broken invariant and how many users break it.
{
	echo "create temp table source_emails (email text);"
	printf '%s\n' "\\copy source_emails from '$WORK/source-emails'"
	cat <<'SQL'
select * from (
	select 'source emails missing', count(*) from source_emails s
		where not exists (select from public.users u where u.email = s.email)
	union all select 'emails differing only in case', count(*) from (
		select from public.users group by lower(email) having count(*) > 1) d
	union all select 'users without an Auth account', count(*) from public.users u
		where not exists (select from auth.users a where a.id = u.id and a.email = u.email)
	union all select 'Auth accounts without a user', count(*) from auth.users a
		where not exists (select from public.users u where u.id = a.id)
	union all select 'app_metadata.role differs from users.role', count(*) from public.users u
		join auth.users a using (id)
		where a.raw_app_meta_data->>'role' is distinct from coalesce(u.role::text, 'guest')
) checks where count > 0;
SQL
} | target -At -F ': ' >"$WORK/broken"
if [ -s "$WORK/broken" ]; then
	sed 's/^/broken: /' "$WORK/broken" >&2
	exit 1
fi
step "Every user of $SOURCE_NAME has a matching Auth account and role."
[ "$failed" = 0 ]
