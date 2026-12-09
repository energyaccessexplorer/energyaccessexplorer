# Compares or replaces a hosted project's email subjects and templates with
# the built ones ($MAIL_TEMPLATES/auth.json) through the Management API. Only
# the fields auth.json names are sent; every other Auth setting is left alone.
#
#   mail-templates diff <project-ref>
#   mail-templates push <project-ref>
#
# SUPABASE_ACCESS_TOKEN needs Auth config and Project settings, read and write.

case "$#:${1:-}" in
2:diff | 2:push) ;;
*)
	echo "usage: mail-templates diff|push <project-ref>" >&2
	exit 2
	;;
esac
cmd=$1
ref=$2
: "${SUPABASE_ACCESS_TOKEN:?is not set}"

API="https://api.supabase.com/v1/projects/$ref/config/auth"
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

api() {
	curl -sS --fail-with-body -H "Authorization: Bearer $SUPABASE_ACCESS_TOKEN" "$@" "$API"
}

# One file per field, so the diff reads as templates rather than JSON strings.
# The full config holds secrets (SMTP password, ...): only built fields are kept.
fetch() {
	rm -rf "${WORK:?}/$ref"
	mkdir -p "$WORK/$ref"
	api > "$WORK/config.json"
	jq -r 'keys[]' "$MAIL_TEMPLATES/auth.json" | while read -r k; do
		jq -j --arg k "$k" '.[$k] // ""' "$WORK/config.json" > "$WORK/$ref/$k"
	done
	rm -f "$WORK/config.json"
}

mkdir -p "$WORK/built"
jq -r 'keys[]' "$MAIL_TEMPLATES/auth.json" | while read -r k; do
	jq -j --arg k "$k" '.[$k]' "$MAIL_TEMPLATES/auth.json" > "$WORK/built/$k"
done

fetch
if (cd "$WORK" && diff -ru "$ref" built); then
	echo "$ref: email templates are up to date"
	exit 0
fi
[ "$cmd" = diff ] && exit 1

api -X PATCH -H 'Content-Type: application/json' --data-binary @"$MAIL_TEMPLATES/auth.json" > /dev/null
fetch
(cd "$WORK" && diff -rq "$ref" built) || {
	echo "$ref: the project does not hold the pushed templates" >&2
	exit 1
}
echo "$ref: email templates pushed"
