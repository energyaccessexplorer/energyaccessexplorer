# paver-buckets-migrate — move a local bucket list's plaintext credentials into
# pass, and make the file name them instead.
#
#   paver-buckets-migrate [FILE]     (default: paver/paver-buckets.json)
#
# Each key, secret and service_key is stored as eae/s3/<bucket>-key (etc.) when
# pass does not hold that entry already, then replaced by
# "$PAVER_BUCKET_<BUCKET>_<FIELD>". Values never reach a command line or a log;
# the file keeps every other field and is rewritten in place.
#
# run-paver exports those variables for paver, reading them from pass when they
# are not already set. Runs in the repo root.

FILE=${1:-paver/paver-buckets.json}

die() {
	echo "paver-buckets-migrate: $*" >&2
	exit 1
}

[ -f "$FILE" ] || die "no $FILE"
command -v jq >/dev/null || die "jq is not on PATH"
command -v pass >/dev/null ||
	die "pass is not on PATH: store the credentials yourself, see paver/README.md"

# "<bucket>\t<field>" for every credential the file holds in plaintext.
held=$(
	jq -r '.[] as $b
    | [["key", $b.key], ["secret", $b.secret], ["service_key", $b.service_key]][]
    | select((.[1] // "") != "" and ((.[1] | startswith("$")) | not))
    | [$b.name, .[0]] | @tsv' "$FILE"
) || die "$FILE is not a JSON list of buckets"

[ -n "$held" ] || {
	echo "paver-buckets-migrate: $FILE holds no plaintext credentials"
	exit 0
}

stored=0
while IFS=$'\t' read -r name field; do
	[ -n "$name" ] || continue
	entry="eae/s3/$(printf '%s' "$name" | tr '[:upper:]' '[:lower:]')-$(printf '%s' "$field" | tr '_' '-')"
	if pass show "$entry" >/dev/null 2>&1; then
		echo "  $entry already in pass, kept"
		continue
	fi
	# The value goes from jq's output to pass's stdin: no argument, no log.
	if jq -r --arg name "$name" --arg field "$field" \
		'.[] | select(.name == $name) | .[$field]' "$FILE" | pass insert -m "$entry" >/dev/null 2>&1; then
		echo "  stored $entry"
		stored=$((stored + 1))
	else
		die "pass rejected $entry; $FILE is unchanged"
	fi
done < <(printf '%s\n' "$held")

tmp=$(mktemp "$FILE.XXXXXX")
trap 'rm -f "$tmp"' EXIT

jq 'def var($n; $f): "$PAVER_BUCKET_" + ($n | ascii_upcase | gsub("[^A-Za-z0-9]"; "_")) + "_" + ($f | ascii_upcase);
  map(. as $b | reduce (["key", "secret", "service_key"][]) as $f (.;
    if (($b[$f] // "") != "") and ((($b[$f] | startswith("$")) | not))
    then .[$f] = var($b.name; $f) else . end))' "$FILE" >"$tmp" || die "could not rewrite $FILE"

jq -e 'all(.[]; [.key, .secret, .service_key]
    | all(.[]; (. // "") == "" or startswith("$")))' "$tmp" >/dev/null ||
	die "the rewritten list still holds a plaintext credential; $FILE is unchanged"

mv "$tmp" "$FILE"
trap - EXIT

echo "paver-buckets-migrate: $FILE names its credentials now ($stored newly in pass)"
