# supabase-api-docs — publish the REST API's description, the OpenAPI (Swagger
# 2.0) document PostgREST generates from the schema and its comments, as a
# public object hosted readers open by URL; the docs step of migrate-infra.
# Supabase serves the document to secret keys only, so this copies it out,
# pointed at /rest/v1 and with the keys a request carries.
#
#   TARGET_URL, TARGET_SECRET_KEY   the project and a secret API key
#   DOCS_BUCKET                     the public bucket it goes to (docs)

set -euo pipefail

: "${TARGET_URL:?}" "${TARGET_SECRET_KEY:?}"
BUCKET=${DOCS_BUCKET:-docs}
OBJECT=rest-api.json
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

step() {
	printf '[%4ss] %s\n' "$SECONDS" "$*"
}

# Prints the HTTP status; the body is in $WORK/out.
api() {
	curl -sS -o "$WORK/out" -w '%{http_code}' -H "apikey: $TARGET_SECRET_KEY" \
		-H "Authorization: Bearer $TARGET_SECRET_KEY" "$@"
}

fail() {
	echo "$1: HTTP $2 $(head -c 300 "$WORK/out")" >&2
	exit 1
}

status=$(api "$TARGET_URL/rest/v1/")
[ "$status" = 200 ] || fail "the REST API's description" "$status"

jq --arg host "${TARGET_URL#*://}" --arg scheme "${TARGET_URL%%://*}" '
	.host = $host | .schemes = [$scheme] | .basePath = "/rest/v1"
	# rls_auto_enable is Supabase'"'"'s ensure_rls event trigger, not callable.
	| del(.paths["/"], .paths["/rpc/rls_auto_enable"])
	| .info.title = "Energy Access Explorer API"
	| .info.description = "The REST API of the Energy Access Explorer database, served by PostgREST (https://postgrest.org/en/stable/references/api.html). Every request carries the project'"'"'s publishable (anon) key as `apikey`; without a user it sees what the public sees. To act as a user, also send their access token as `Authorization: Bearer <token>`. Row-level security decides what each request can read and write."
	| .securityDefinitions = {
		apikey: {type: "apiKey", in: "header", name: "apikey",
			description: "The project'"'"'s publishable (anon) key."},
		user: {type: "apiKey", in: "header", name: "Authorization",
			description: "`Bearer <access token>` of a logged-in user."}
	}
	| .security = [{apikey: []}, {apikey: [], user: []}]
' "$WORK/out" >"$WORK/$OBJECT"
step "Read the description: $(jq '.paths | length' "$WORK/$OBJECT") paths, $(jq '.definitions | length' "$WORK/$OBJECT") definitions."

status=$(api -X POST -H "Content-Type: application/json" \
	-d "{\"id\": \"$BUCKET\", \"name\": \"$BUCKET\", \"public\": true}" "$TARGET_URL/storage/v1/bucket")
case $status in
	200) step "Created the public bucket $BUCKET." ;;
	400 | 409) grep -qi 'exists\|duplicate' "$WORK/out" || fail "bucket $BUCKET" "$status" ;;
	*) fail "bucket $BUCKET" "$status" ;;
esac
status=$(api "$TARGET_URL/storage/v1/bucket/$BUCKET")
[ "$status" = 200 ] || fail "bucket $BUCKET" "$status"
[ "$(jq -r .public "$WORK/out")" = true ] || { echo "bucket $BUCKET is not public" >&2; exit 1; }

status=$(api -X POST -H "Content-Type: application/json" -H "x-upsert: true" -H "Cache-Control: max-age=60" \
	--data-binary "@$WORK/$OBJECT" "$TARGET_URL/storage/v1/object/$BUCKET/$OBJECT")
[ "$status" = 200 ] || fail "upload $OBJECT" "$status"

# The public URL serves a replaced object for up to its max-age.
status=$(api "$TARGET_URL/storage/v1/object/authenticated/$BUCKET/$OBJECT")
if [ "$status" != 200 ] || ! cmp -s "$WORK/out" "$WORK/$OBJECT"; then
	fail "reading back $BUCKET/$OBJECT" "$status"
fi
url=$TARGET_URL/storage/v1/object/public/$BUCKET/$OBJECT
step "Published $url"
printf '  Swagger UI  https://petstore.swagger.io/?url=%s\n  Redoc       https://redocly.github.io/redoc/?url=%s\n' "$url" "$url"
