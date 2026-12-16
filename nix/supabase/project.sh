# supabase-project — an environment's Supabase project: supabase.ref when
# pinned, else looked up by supabase.name in supabase.organization.
#
#   supabase-project show <environment-file>
#       JSON {ref, url, region, status, pooler, anon_key}; exit 3 when the
#       project is absent (an unknown pinned ref, or no project of that name)
#   supabase-project ensure <environment-file>
#       creates the project when unpinned and missing (SUPABASE_DB_PASSWORD),
#       restores it when paused, waits until it and its services are healthy,
#       then shows it
#   supabase-project secret-key <ref>
#       the project's secret API key, for command substitution only
#
# The environment file names the project: supabase.organization (slug),
# supabase.name, supabase.region and, optionally, supabase.instance_size.
# supabase.ref pins a provisioned project, skipping the organization lookup. A
# token scoped to that project needs Project settings read (read and write to
# restore), Connection pooling read, API keys read and API key secrets read;
# creating or looking a project up by name also needs Organization projects,
# read and read-write respectively.

set -euo pipefail

API=https://api.supabase.com/v1

die() {
	printf 'supabase-project: %s\n' "$*" >&2
	exit 1
}

: "${SUPABASE_ACCESS_TOKEN:?a Supabase personal access token}"

# Responses, which can hold secret keys, stay in memory and out of the
# terminal: an error prints only the status and the API's message. The status
# stays in CALL_STATUS for a caller that distinguishes 404 from a failure.
CALL_STATUS=000
call() {
	local method=$1 path=$2 body=${3:-} out status
	out=$(printf '%s' "$body" | curl -sS -w '\n%{http_code}' -X "$method" \
		-H @<(printf 'Authorization: Bearer %s\n' "$SUPABASE_ACCESS_TOKEN") -H 'Content-Type: application/json' \
		${body:+--data-binary @-} "$API$path") || return 1
	status=${out##*$'\n'}
	CALL_STATUS=$status
	out=${out%$'\n'*}
	if [ "${status:0:1}" != 2 ]; then
		printf 'supabase-project: %s %s: HTTP %s %s\n' "$method" "$path" "$status" \
			"$(jq -r '.message // empty' <<<"$out" 2>/dev/null)" >&2
		return 1
	fi
	printf '%s' "$out"
}

field() {
	local value
	value=$(jq -er "$1 // empty" "$FILE") || die "$FILE: missing $1"
	printf '%s' "$value"
}

# The ref of the organization's project named in the file, empty when none.
find_ref() {
	local ref
	ref=$(jq -r '.supabase.ref // empty' "$FILE")
	if [ -n "$ref" ]; then
		printf '%s' "$ref"
		return
	fi
	call GET "/organizations/$ORG/projects?search=$NAME" |
		jq -er --arg n "$NAME" '[.projects[] | select(.name == $n)]
			| if length > 1 then error("several projects are named \($n)") else (first.ref // "") end' ||
		die "could not list the projects of $ORG"
}

show() {
	local ref=$1 project pooler anon
	project=$(call GET "/projects/$ref") ||
		{ [ "$CALL_STATUS" != 404 ] || exit 3; die "could not read project $ref"; }
	[ "$(jq -r .name <<<"$project")" = "$NAME" ] || die "$ref is not named $NAME"
	# The pooler host and its port differ per project; both come from the API.
	pooler=$(call GET "/projects/$ref/config/database/pooler" 2>/dev/null |
		jq -r '[.[] | select(.database_type == "PRIMARY")] | first |
			if . == null then empty else "\(.db_host):\(.db_port)" end' || true)
	# The legacy anon key while the project has one, else the publishable key.
	anon=$(call GET "/projects/$ref/api-keys" 2>/dev/null |
		jq -r '(map(select(.name == "anon")) + map(select(.type == "publishable")))
			| map(.api_key // empty) | first // empty' || true)
	jq -c --arg pooler "$pooler" --arg anon "$anon" \
		'{ref: .ref, url: "https://\(.ref).supabase.co", region, status,
		  pooler: ($pooler | select(. != "")), anon_key: ($anon | select(. != ""))}' <<<"$project"
}

healthy() {
	local ref=$1
	[ "$(call GET "/projects/$ref" | jq -r .status)" = ACTIVE_HEALTHY ] &&
		call GET "/projects/$ref/health?services=auth&services=rest&services=storage&services=db" |
		jq -e 'length == 4 and all(.healthy)' >/dev/null
}

ensure() {
	local ref status region size body tries=0
	ref=$(find_ref)
	region=$(field .supabase.region)
	if [ -z "$ref" ]; then
		: "${SUPABASE_DB_PASSWORD:?creating $NAME needs SUPABASE_DB_PASSWORD}"
		size=$(jq -r '.supabase.instance_size // empty' "$FILE")
		body=$(jq -n --arg name "$NAME" --arg org "$ORG" --arg region "$region" --arg size "$size" \
			'{name: $name, organization_slug: $org, db_pass: $ENV.SUPABASE_DB_PASSWORD,
			  region_selection: {type: "specific", code: $region}}
			 + (if $size == "" then {} else {desired_instance_size: $size} end)')
		ref=$(call POST /projects "$body" | jq -er .ref) || die "could not create $NAME in $ORG"
		body=""
		printf 'supabase-project: created %s (%s) in %s\n' "$NAME" "$ref" "$region" >&2
	fi

	status=$(call GET "/projects/$ref") || die "could not read project $ref"
	[ "$(jq -r .name <<<"$status")" = "$NAME" ] || die "$ref is not named $NAME"
	[ "$(jq -r .region <<<"$status")" = "$region" ] ||
		die "$NAME ($ref) is in $(jq -r .region <<<"$status"), but $FILE declares $region; a project cannot move"
	if [ "$(jq -r .status <<<"$status")" = INACTIVE ]; then
		call POST "/projects/$ref/restore" >/dev/null || die "could not restore the paused $NAME"
		printf 'supabase-project: restoring the paused %s\n' "$NAME" >&2
	fi

	until healthy "$ref"; do
		tries=$((tries + 1))
		[ "$tries" -lt 90 ] || die "$NAME ($ref) is not healthy after 15 minutes"
		[ "$tries" -gt 1 ] || printf 'supabase-project: waiting for %s to be healthy\n' "$NAME" >&2
		sleep 10
	done
	show "$ref"
}

case "${1:-}:${2:-}" in
show:?* | ensure:?*)
	FILE=$2
	[ -f "$FILE" ] || die "no environment file $FILE"
	ORG=$(field .supabase.organization)
	NAME=$(field .supabase.name)
	;;
secret-key:?*) ;;
*)
	echo "usage: supabase-project show|ensure <environment-file> | secret-key <ref>" >&2
	exit 2
	;;
esac

case $1 in
show)
	ref=$(find_ref)
	[ -n "$ref" ] || { printf 'supabase-project: %s has no project named %s\n' "$ORG" "$NAME" >&2; exit 3; }
	show "$ref"
	;;
ensure) ensure ;;
secret-key)
	call GET "/projects/$2/api-keys?reveal=true" |
		jq -er 'map(select(.type == "secret")) + map(select(.name == "service_role")) | first | .api_key' 2>/dev/null ||
		die "could not read the secret API key of $2"
	;;
esac
