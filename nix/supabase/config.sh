# supabase-config — the project's API settings, which live outside its
# database; the config step of migrate-infra. Through the Management API,
# which only changes what is given: an empty value leaves the setting alone.
# Rerunning it sets the same values again.
#
#   SUPABASE_ACCESS_TOKEN   a personal access token (sbp_…) of the project's org
#   TARGET_PROJECT          the project ref
#   CONFIG_API_MAX_ROWS     the most rows a request returns
#   CONFIG_API_SCHEMAS      comma-separated schemas the API exposes
#   CONFIG_STORAGE_MAX_FILE_SIZE
#                           the largest object Storage accepts, in bytes
#   CONFIG_SITE_URL        Auth's default URL; recovery and confirmation links
#   CONFIG_REDIRECT_URLS   comma-separated URL patterns Auth accepts in
#                           redirect_to, including the per-ticket deploys
#   CONFIG_MAIL_TEMPLATES  directory of Auth's email bodies (recovery.html,
#                           confirmation.html); see its README

#   CONFIG_SMTP_HOST, CONFIG_SMTP_PORT, CONFIG_SMTP_USER, CONFIG_SMTP_PASS,
#   CONFIG_SMTP_ADMIN_EMAIL, CONFIG_SMTP_SENDER_NAME, CONFIG_SMTP_MAX_FREQUENCY
#                          custom SMTP for Auth emails; all are required when
#                          CONFIG_SMTP_HOST is set

set -euo pipefail

: "${SUPABASE_ACCESS_TOKEN:?a Supabase personal access token (sbp_…)}" "${TARGET_PROJECT:?}"
API=https://api.supabase.com/v1/projects/$TARGET_PROJECT

step() {
	printf '[%4ss] %s\n' "$SECONDS" "$*"
}

# PATCHes $1 with the JSON object $2, minus its null fields.
patch() {
	local body status out
	body=$(jq -c 'with_entries(select(.value != null))' <<<"$2")
	if [ "$body" = '{}' ]; then
		step "Nothing to set for $1."
		return
	fi
	out=$(mktemp)
	status=$(curl -s -o "$out" -w '%{http_code}' -X PATCH "$API/$1" \
		-H "Authorization: Bearer $SUPABASE_ACCESS_TOKEN" -H "Content-Type: application/json" -d "$body")
	[ "$status" = 200 ] || { echo "$1: HTTP $status $(head -c 300 "$out")" >&2; rm -f "$out"; exit 1; }
	rm -f "$out"
	step "Set $1: $(jq -r 'del(.smtp_pass) | keys | join(", ")' <<<"$body")."
}

str() {
	jq -n --arg v "${1:-}" 'if $v == "" then null else $v end'
}
int() {
	jq -n --arg v "${1:-}" 'if $v == "" then null else ($v | tonumber) end'
}
template() {
	if [ -n "${CONFIG_MAIL_TEMPLATES:-}" ]; then str "$(cat "$CONFIG_MAIL_TEMPLATES/$1.html")"; else echo null; fi
}

patch postgrest "$(jq -n \
	--argjson max_rows "$(int "${CONFIG_API_MAX_ROWS:-}")" \
	--argjson db_schema "$(str "${CONFIG_API_SCHEMAS:-}")" \
	'$ARGS.named')"

if [ -n "${CONFIG_SMTP_HOST:-}" ]; then
	: "${CONFIG_SMTP_USER:?custom SMTP needs CONFIG_SMTP_USER}" \
		"${CONFIG_SMTP_PASS:?custom SMTP needs CONFIG_SMTP_PASS}" \
		"${CONFIG_SMTP_ADMIN_EMAIL:?custom SMTP needs CONFIG_SMTP_ADMIN_EMAIL}"
fi

patch config/auth "$(jq -n \
	--argjson site_url "$(str "${CONFIG_SITE_URL:-}")" \
	--argjson uri_allow_list "$(str "${CONFIG_REDIRECT_URLS:-}")" \
	--argjson smtp_host "$(str "${CONFIG_SMTP_HOST:-}")" \
	--argjson smtp_port "$(str "${CONFIG_SMTP_PORT:-}")" \
	--argjson smtp_user "$(str "${CONFIG_SMTP_USER:-}")" \
	--argjson smtp_pass "$(str "${CONFIG_SMTP_PASS:-}")" \
	--argjson smtp_admin_email "$(str "${CONFIG_SMTP_ADMIN_EMAIL:-}")" \
	--argjson smtp_sender_name "$(str "${CONFIG_SMTP_SENDER_NAME:-}")" \
	--argjson smtp_max_frequency "$(int "${CONFIG_SMTP_MAX_FREQUENCY:-}")" \
	--argjson mailer_templates_recovery_content "$(template recovery)" \
	--argjson mailer_templates_confirmation_content "$(template confirmation)" \
	'$ARGS.named')"

patch config/storage "$(jq -n \
	--argjson fileSizeLimit "$(int "${CONFIG_STORAGE_MAX_FILE_SIZE:-}")" \
	'$ARGS.named')"
