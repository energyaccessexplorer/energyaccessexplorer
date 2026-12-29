# shellcheck shell=bash
#
# migrate-fly — run migrate-data's paver invocations on a temporary Fly
# Machine when MIGRATE_RUNNER=fly. The local side lists jobs and finishes the
# database work; the Machine runs workers/repave-run.sh from the image the
# environment's workers app currently runs.
#
#   migrate-fly pull-manifests <params|repave|originals>
#   migrate-fly push-manifests <params|repave|originals>
#   migrate-fly run-repave <step> <list> <manifest> <bucket> <jobs>
#   migrate-fly run-infer <list> <manifest> <jobs> [<repoints>]
#
# Inputs and canonical manifests live in the project's private Storage bucket
# REPAVE_FLY_BUCKET under <step>/<run-id>/ and manifests/<file>.jsonl. The
# Storage key and PAVER_BUCKETS_JSON are Fly secrets on the repave app, never
# machine arguments or files; the database password never leaves this host.

set -euo pipefail

die() {
	printf 'migrate-fly: %s\n' "$*" >&2
	exit 1
}

usage() {
	cat >&2 <<'EOF'
usage: migrate-fly <pull-manifests|push-manifests> <step>
       migrate-fly run-repave <step> <list> <manifest> <bucket> <jobs>
       migrate-fly run-infer <list> <manifest> <jobs> [<repoints>]
EOF
	exit 2
}

: "${TARGET_URL:?}" "${TARGET_SECRET_KEY:?}" "${MIGRATE_DIR:?}"
BUCKET=${REPAVE_FLY_BUCKET:-repave}
DIR=$MIGRATE_DIR
WORK=$(mktemp -d "${TMPDIR:-/tmp}/migrate-fly.XXXXXX")
# flyctl writes requests, secret values included, under $FLY_CONFIG_DIR/logs;
# a plain file there suppresses them while a symlinked config keeps the login.
FLY_TMP="$WORK/fly"
mkdir -p "$FLY_TMP"
: >"$FLY_TMP/logs"
if [ -z "${FLY_API_TOKEN:-}" ]; then
	real_fly=${FLY_CONFIG_DIR:-${HOME:-}/.fly}
	if [ -d "$real_fly" ]; then
		for entry in "$real_fly"/*; do
			[ -e "$entry" ] || continue
			name=${entry##*/}
			[ "$name" = logs ] && continue
			ln -s "$entry" "$FLY_TMP/$name" 2>/dev/null || true
		done
	fi
fi
export FLY_CONFIG_DIR="$FLY_TMP"
machine_id=""
machine_live=0
logs_pid=""

cleanup() {
	local status=$?
	trap - EXIT INT TERM
	if [ -n "$logs_pid" ]; then
		kill "$logs_pid" 2>/dev/null || true
		wait "$logs_pid" 2>/dev/null || true
	fi
	if [ "$machine_live" = 1 ] && [ -n "$machine_id" ]; then
		printf 'migrate-fly: destroying machine %s (its manifest uploads make the run resumable)\n' \
			"$machine_id" >&2
		flyctl machine destroy -a "$REPAVE_FLY_APP" -f "$machine_id" >/dev/null 2>&1 || true
	fi
	rm -rf "$WORK"
	exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

storage_message() {
	jq -r 'if type == "object" then (.message // .error // empty)
		elif type == "string" then . else empty end' "$WORK/storage.body" 2>/dev/null |
		tr '\n' ' ' | cut -c1-200
}

storage_headers() {
	printf 'apikey: %s\nAuthorization: Bearer %s\n' "$TARGET_SECRET_KEY" "$TARGET_SECRET_KEY"
}

storage_put() {
	local file=$1 key=$2 status
	status=$(curl -sS -o "$WORK/storage.body" -w '%{http_code}' -X POST \
		-H @<(storage_headers) \
		-H 'x-upsert: true' \
		-H 'Content-Type: application/octet-stream' \
		--data-binary @"$file" \
		"$TARGET_URL/storage/v1/object/$BUCKET/$key") || status=000
	case $status in
		200 | 201) return 0 ;;
	esac
	die "Supabase Storage POST $BUCKET/$key: HTTP $status $(storage_message)"
}

storage_get() {
	local key=$1 dest=$2 status message
	status=$(curl -sS -o "$dest.tmp" -w '%{http_code}' \
		-H @<(storage_headers) \
		"$TARGET_URL/storage/v1/object/authenticated/$BUCKET/$key") || status=000
	case $status in
		200) mv "$dest.tmp" "$dest"; return 0 ;;
		404) rm -f "$dest.tmp"; return 3 ;;
		400)
			if jq -e '(.error == "not_found") or (.statusCode == "404")' "$dest.tmp" >/dev/null 2>&1; then
				rm -f "$dest.tmp"
				return 3
			fi
			;;
	esac
	message=$(jq -r '.message // .error // empty' "$dest.tmp" 2>/dev/null || true)
	rm -f "$dest.tmp"
	die "Supabase Storage GET $BUCKET/$key: HTTP $status $message"
}

ensure_private_bucket() {
	local status
	status=$(curl -sS -o "$WORK/storage.body" -w '%{http_code}' -X POST \
		-H @<(storage_headers) -H 'Content-Type: application/json' \
		--data-binary "$(jq -cn --arg b "$BUCKET" '{id: $b, name: $b, public: false}')" \
		"$TARGET_URL/storage/v1/bucket") || status=000
	case $status in
		200) ;;
		400 | 409)
			grep -q 'already exists' "$WORK/storage.body" ||
				die "bucket $BUCKET: HTTP $status $(storage_message)"
			;;
		*) die "bucket $BUCKET: HTTP $status $(storage_message)" ;;
	esac
	status=$(curl -sS -o "$WORK/storage.body" -w '%{http_code}' \
		-H @<(storage_headers) "$TARGET_URL/storage/v1/bucket/$BUCKET") || status=000
	[ "$status" = 200 ] || die "bucket $BUCKET: HTTP $status $(storage_message)"
	jq -e '.public == false' "$WORK/storage.body" >/dev/null ||
		die "bucket $BUCKET is public; repave inputs must stay private"
}

# repoints.jsonl travels with every step: rollback and the db step's sync
# read it, and infer maps endpoints through it.
manifest_files() {
	case $1 in
		params) printf '%s\n' params.jsonl repoints.jsonl ;;
		repave | originals) printf '%s\n' manifest.jsonl copies.jsonl repoints.jsonl ;;
		*) die "unknown step $1" ;;
	esac
}

pull_manifests() {
	local step=$1 file status
	mkdir -p "$DIR/tmp"
	ensure_private_bucket
	while read -r file; do
		status=0
		storage_get "manifests/$file" "$WORK/pulled" || status=$?
		[ "$status" = 3 ] || [ "$status" = 0 ] || exit "$status"
		[ "$status" = 0 ] || continue
		# Append-only logs: a run that stopped before its push left lines only here.
		if [ -s "$DIR/$file" ]; then
			awk '!seen[$0]++' "$WORK/pulled" "$DIR/$file" >"$WORK/merged"
			mv "$WORK/merged" "$DIR/$file"
		else
			mv "$WORK/pulled" "$DIR/$file"
		fi
	done < <(manifest_files "$step")
}

push_manifests() {
	local step=$1 file
	ensure_private_bucket
	while read -r file; do
		[ -f "$DIR/$file" ] || continue
		storage_put "$DIR/$file" "manifests/$file"
	done < <(manifest_files "$step")
}

build_buckets_json() {
	local countries homes public
	public="$TARGET_URL/storage/v1/object/public"
	countries=$(jq -nc --arg s "${REPAVE_COUNTRY_BUCKETS:-}" \
		'$s | split(",") | map(select(. != "") | split("=") | {key: .[0], value: .[1]}) | from_entries')
	homes=$(jq -nc --arg default "${REPAVE_BUCKET:-paver-outputs}" --argjson countries "$countries" \
		--arg public "$public" '
		[$default, ($countries | .[])] | unique
		| map({key: ., value: ["\($public)/\(.)/"]}) | from_entries')
	PAVER_BUCKETS_JSON=$(TARGET_SECRET_KEY=$TARGET_SECRET_KEY jq -nc --argjson homes "$homes" \
		--arg public "$public" --arg storage "$TARGET_URL/storage/v1" \
		'$homes | keys | map({name: ., provider: "supabase", bucket: .,
			public: $public, storage: $storage, service_key: $ENV.TARGET_SECRET_KEY})')
	export PAVER_BUCKETS_JSON
}

secret_line() {
	case $2 in '' | ' '* | *$'\n'* | *$'\r'*) return 1 ;; esac
	printf '%s=%s\n' "$1" "$2"
}

refuse_feature_branch() {
	local app=${REPAVE_FLY_APP:-}
	if [[ $app =~ ^eae-[0-9]+$ ]] || [[ $app =~ ^eae-[0-9]+- ]]; then
		die "refusing to run Fly repave machines for preview app ${app}"
	fi
}

fly_app_exists() {
	local apps
	apps=$(flyctl apps list --org "$REPAVE_FLY_ORG" --json) ||
		die "Fly: could not list the apps of ${REPAVE_FLY_ORG}"
	jq -e --arg app "$REPAVE_FLY_APP" 'any(.[]?; ((.Name // .name // "") == $app))' <<<"$apps" >/dev/null
}

ensure_fly_app() {
	if fly_app_exists; then
		return
	fi
	flyctl apps create "$REPAVE_FLY_APP" --org "$REPAVE_FLY_ORG" >/dev/null ||
		die "could not create Fly app ${REPAVE_FLY_APP}"
	printf 'migrate-fly: created Fly app %s\n' "$REPAVE_FLY_APP" >&2
}

workers_image() {
	local workers_app=$1 machines image
	machines=$(flyctl machine list -a "$workers_app" --json) ||
		die "Fly: could not list the Machines of ${workers_app}"
	image=$(jq -r '
		. as $all
		| [$all[]? | {state: (.state // ""),
			image: (.config.image // (.config.containers[0].image? // empty))}
			| select(.image != "")]
		| (map(select(.state == "started")) as $started
			| if ($started | length) > 0 then $started else . end)
		| map(.image) | unique
		| if length == 0 then "" elif length == 1 then .[0]
			else error("several images") end' <<<"$machines" 2>/dev/null) ||
		die "${workers_app} has Machines running several images; cannot choose one"
	[ -n "$image" ] || die "${workers_app} has no Machine image to run"
	printf '%s' "$image"
}

machine_running() {
	local id=$1 machines
	if ! machines=$(flyctl machine list -a "$REPAVE_FLY_APP" --json 2>/dev/null); then
		status_failures=$((status_failures + 1))
		[ "$status_failures" -lt 5 ] || die "could not read the Machines of ${REPAVE_FLY_APP}"
		return 0
	fi
	status_failures=0
	jq -e --arg id "$id" '
		any(.[]?; (((.id // "") == $id) or ((.instance_id // "") == $id))
			and ((.state // "") | IN("started", "starting", "created", "stopping", "suspended")))' \
		<<<"$machines" >/dev/null
}

summarize_metrics() {
	local manifest=$1
	[ -s "$manifest" ] || return 0
	jq -rs '
		def p95: sort as $s | $s[((($s | length) * 95 + 99) / 100 | floor) - 1];
		map(select((.routine // "") != ""))
		| group_by(.routine)[]
		| .[0].routine as $routine
		| (map(.peak_rss_bytes // .proc_peak_rss_bytes // empty | select(type == "number"))) as $rss
		| (map(.wall_s // empty | select(type == "number"))) as $wall
		| ([
			(if ($rss | length) > 0 then
				" peak_rss_bytes max=\($rss | max) p95=\($rss | p95)" else empty end),
			(if ($wall | length) > 0 then
				" wall_s max=\($wall | max) p95=\($wall | p95)" else empty end)
		] | add) as $parts
		| if ($parts | length) > 0 then "         metrics \($routine):\($parts)" else empty end
	' "$manifest" 2>/dev/null || true
}

stream_machine() {
	local id=$1 manifest=$2 manifest_base=$3 prefix=$4
	local fifo="$WORK/logs.fifo" line logged_exit="" finished=0 done_at=0 next_status=0
	local exit_file="$WORK/machine-exit" rc="" get_status status
	status_failures=0
	mkfifo "$fifo"
	exec 3<>"$fifo"
	start_logs() {
		flyctl logs -a "$REPAVE_FLY_APP" --machine "$id" >"$fifo" 2>/dev/null &
		logs_pid=$!
	}
	start_logs
	while :; do
		if IFS= read -r -t 1 -u 3 line; then
			if [[ $line =~ ^[^[:space:]]+[[:space:]]+[^[:space:]]+[[:space:]]+[^[:space:]]+[[:space:]]+\[[^]]+\][[:space:]]?(.*)$ ]]; then
				line=${BASH_REMATCH[1]}
			fi
			if [[ $line =~ ^repave-run:\ exit\ ([0-9]+)$ ]]; then
				logged_exit=${BASH_REMATCH[1]}
			fi
			printf '%s\n' "$line"
			continue
		fi
		if [ "$finished" = 0 ] && ! kill -0 "$logs_pid" 2>/dev/null; then
			wait "$logs_pid" 2>/dev/null || true
			start_logs
		fi
		if [ "$finished" = 0 ] && [ "$SECONDS" -ge "$next_status" ]; then
			next_status=$((SECONDS + 2))
			if machine_running "$id"; then
				:
			else
				finished=1
				done_at=$SECONDS
				machine_live=0
			fi
		fi
		if [ "$finished" = 1 ]; then
			[ -z "$logged_exit" ] || break
			[ $((SECONDS - done_at)) -lt 3 ] || break
		fi
	done
	kill "$logs_pid" 2>/dev/null || true
	wait "$logs_pid" 2>/dev/null || true
	logs_pid=""
	exec 3>&-
	rm -f "$fifo"

	status=0
	storage_get "$prefix/exit" "$exit_file" || status=$?
	if [ "$status" = 0 ]; then
		rc=$(head -n 1 "$exit_file" | tr -d ' \r\n')
	fi
	[ -n "$rc" ] || rc=${logged_exit:-1}
	case $rc in '' | *[!0-9]*) rc=1 ;; esac
	if [ "$rc" = 0 ]; then
		printf '         machine %s exited with code 0\n' "$id" >&2
	else
		printf 'migrate-fly: machine %s exited with code %s\n' "$id" "$rc" >&2
	fi

	get_status=0
	storage_get "manifests/$manifest_base" "$manifest" || get_status=$?
	if [ "$get_status" = 0 ]; then
		summarize_metrics "$manifest"
	elif [ "$rc" = 0 ]; then
		die "machine finished but its manifest is missing from $BUCKET/manifests/$manifest_base"
	fi
	[ "$rc" = 0 ] || exit "$rc"
}

run_job() {
	local step=$1 mode=$2 list=$3 manifest=$4 bucket=$5 jobs=$6 repoints=${7:-}
	local manifest_base run_id run_prefix repoints_flag=0 image machine_name run_status=0 run_out
	local secret_input workers_app
	[ -f "$list" ] || die "no job list at $list"
	[ -f "$manifest" ] || : >"$manifest"
	manifest_base=$(basename "$manifest")
	: "${REPAVE_FLY_APP:?}" "${REPAVE_FLY_ORG:?}" "${REPAVE_FLY_REGION:?}"
	: "${REPAVE_FLY_VM_SIZE:?}" "${REPAVE_FLY_MEMORY:?}" "${REPAVE_FLY_WORKERS_APP:?}"
	refuse_feature_branch
	ensure_private_bucket
	run_id="$(date -u +%Y%m%dT%H%M%SZ)-$$-$RANDOM"
	run_prefix="$step/$run_id"

	storage_put "$list" "$run_prefix/list.jsonl"
	storage_put "$manifest" "$run_prefix/$manifest_base"
	storage_put "$manifest" "manifests/$manifest_base"
	if [ -n "$repoints" ] && [ -s "$repoints" ]; then
		storage_put "$repoints" "$run_prefix/repoints.jsonl"
		repoints_flag=1
	fi

	if [ -z "${PAVER_BUCKETS_JSON:-}" ]; then
		build_buckets_json
	fi
	ensure_fly_app
	workers_app=$REPAVE_FLY_WORKERS_APP
	image=$(workers_image "$workers_app")

	secret_input=$(secret_line PAVER_BUCKETS_JSON "$PAVER_BUCKETS_JSON" &&
		secret_line SUPABASE_SECRET_KEY "$TARGET_SECRET_KEY") ||
		die "a repave secret has a form Fly's import would alter"
	printf '%s\n' "$secret_input" | flyctl secrets import --app "$REPAVE_FLY_APP" --stage >/dev/null 2>&1 ||
		die "Fly refused the repave app's secrets"
	secret_input=""

	machine_name="repave-$run_id"
	run_out="$WORK/fly-run.out"
	flyctl machine run "$image" \
		--app "$REPAVE_FLY_APP" \
		--region "$REPAVE_FLY_REGION" \
		--vm-size "$REPAVE_FLY_VM_SIZE" \
		--vm-memory "$REPAVE_FLY_MEMORY" \
		--restart no --rm \
		--name "$machine_name" \
		--entrypoint /usr/local/bin/repave-run \
		--env "SUPABASE_URL=$TARGET_URL" \
		--env "REPAVE_RUN_BUCKET=$BUCKET" \
		--env "REPAVE_RUN_PREFIX=$run_prefix" \
		--env "REPAVE_MODE=$mode" \
		--env "REPAVE_MANIFEST=$manifest_base" \
		--env "REPAVE_JOBS=$jobs" \
		--env "REPAVE_BUCKET=$bucket" \
		--env "REPAVE_REPOINTS=$repoints_flag" \
		--detach >"$run_out" 2>&1 || run_status=$?
	machine_id=$(sed -n 's/^ *Machine ID: *//p' "$run_out" | head -n 1)
	if [ -n "$machine_id" ]; then
		machine_live=1
	fi
	if [ "$run_status" != 0 ]; then
		cat "$run_out" >&2
		if [ -z "$machine_id" ]; then
			machine_id=$(flyctl machine list -a "$REPAVE_FLY_APP" --json 2>/dev/null |
				jq -r --arg n "$machine_name" '.[]? | select(.name == $n) | .id' | head -n 1)
			[ -z "$machine_id" ] || machine_live=1
		fi
		die "could not start a repave machine in ${REPAVE_FLY_APP}"
	fi
	if [ -z "$machine_id" ]; then
		machine_id=$(flyctl machine list -a "$REPAVE_FLY_APP" --json 2>/dev/null |
			jq -r --arg n "$machine_name" '.[]? | select(.name == $n) | .id' | head -n 1)
	fi
	[ -n "$machine_id" ] || die "Fly started no machine for ${run_prefix}"
	machine_live=1
	printf '         machine %s in %s (%s)\n' "$machine_id" "$REPAVE_FLY_APP" "$image" >&2

	stream_machine "$machine_id" "$manifest" "$manifest_base" "$run_prefix"
	machine_live=0
}

case "${1:-}" in
pull-manifests)
	[ $# = 2 ] || usage
	pull_manifests "$2"
	;;
push-manifests)
	[ $# = 2 ] || usage
	push_manifests "$2"
	;;
run-repave)
	[ $# = 6 ] || usage
	run_job "$2" repave "$3" "$4" "$5" "$6"
	;;
run-infer)
	[ $# = 4 ] || [ $# = 5 ] || usage
	run_job params infer "$2" "$3" "" "$4" "${5:-}"
	;;
*) usage ;;
esac
