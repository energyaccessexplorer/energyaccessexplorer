#!/bin/bash
# repave-run — one migrate-data paver run on a disposable Fly Machine.
#
# Inputs live in the project's private repave bucket under REPAVE_RUN_PREFIX;
# the manifest is uploaded back to repave/manifests every minute and at exit.
# Each job runs in its own process (-isolate), so the manifest records every
# file's own peak memory and CPU. Progress goes to stdout and stderr as paver
# prints it; machine resource
# metrics are printed every 15 seconds and the exit code is written to the run
# prefix so the operator's side can report it even after the Machine is gone.
set -euo pipefail

: "${SUPABASE_URL:?}" "${SUPABASE_SECRET_KEY:?}" "${PAVER_BUCKETS_JSON:?}"
: "${REPAVE_RUN_BUCKET:?}" "${REPAVE_RUN_PREFIX:?}" "${REPAVE_MODE:?}"
: "${REPAVE_MANIFEST:?}" "${REPAVE_JOBS:?}"

WORK=${REPAVE_WORK:-${TMPDIR:-/tmp}/repave}
mkdir -p "$WORK/tmp"
export PAVER_BUCKETS_JSON

storage_headers() {
	printf 'apikey: %s\nAuthorization: Bearer %s\n' \
		"$SUPABASE_SECRET_KEY" "$SUPABASE_SECRET_KEY"
}

storage_get() {
	local key=$1 dest=$2 status message
	status=$(curl -sS -o "$dest.tmp" -w '%{http_code}' \
		-H @<(storage_headers) \
		"$SUPABASE_URL/storage/v1/object/authenticated/$REPAVE_RUN_BUCKET/$key") || status=000
	case $status in
		200) mv "$dest.tmp" "$dest" ;;
		*)
			message=$(jq -r '.message // .error // empty' "$dest.tmp" 2>/dev/null || true)
			rm -f "$dest.tmp"
			printf 'repave-run: GET %s: HTTP %s %s\n' "$key" "$status" "$message" >&2
			return 1
			;;
	esac
}

storage_put() {
	local file=$1 key=$2 status message
	status=$(curl -sS -o "$WORK/storage.out" -w '%{http_code}' \
		-H @<(storage_headers) \
		-H 'x-upsert: true' \
		-H 'Content-Type: application/octet-stream' \
		--data-binary @"$file" -X POST \
		"$SUPABASE_URL/storage/v1/object/$REPAVE_RUN_BUCKET/$key") || status=000
	case $status in
		200 | 201) return 0 ;;
	esac
	message=$(jq -r '.message // .error // empty' "$WORK/storage.out" 2>/dev/null | head -c 200 || true)
	printf 'repave-run: PUT %s: HTTP %s %s\n' "$key" "$status" "$message" >&2
	return 1
}

upload_manifest() {
	local file="$WORK/$REPAVE_MANIFEST" snap="$WORK/manifest.snapshot" last
	[ -f "$file" ] || return 0
	cp "$file" "$snap"
	if [ -s "$snap" ]; then
		last=$(tail -c 1 "$snap" | od -An -t u1 | tr -d ' \n')
		[ "$last" = 10 ] || sed -i '$d' "$snap"
	fi
	storage_put "$snap" "manifests/$REPAVE_MANIFEST"
}

metrics_loop() {
	local prev_total=0 prev_idle=0 total idle cpu mem_total mem_available used available load
	while :; do
		sleep 15
		read -r _ total idle < <(awk '/^cpu / {
			total = 0
			for (i = 2; i <= 8; i++) total += $i
			printf "%s %d %d\n", "cpu", total, $5 + $6
		}' /proc/stat)
		cpu=0
		if [ "$prev_total" != 0 ] && [ "$total" -gt "$prev_total" ]; then
			cpu=$(((total - prev_total - (idle - prev_idle)) * 100 / (total - prev_total)))
		fi
		prev_total=$total
		prev_idle=$idle
		read -r mem_total mem_available < <(awk '
			/^MemTotal:/ { total = $2 }
			/^MemAvailable:/ { available = $2 }
			/^MemFree:/ { free = $2 }
			END { if (available == "") available = free; printf "%d %d\n", total, available }
		' /proc/meminfo)
		used=$(((mem_total - mem_available) / 1024))
		available=$((mem_available / 1024))
		load=$(cut -d' ' -f1 /proc/loadavg)
		printf 'metrics machine cpu=%d mem_used=%d mem_available=%d load=%s\n' \
			"$cpu" "$used" "$available" "$load"
	done
}

upload_loop() {
	while :; do
		sleep 60
		upload_manifest || printf 'repave-run: periodic manifest upload failed\n' >&2
	done
}

metrics_pid=""
upload_pid=""

cleanup() {
	local rc=$?
	trap - EXIT INT TERM
	if [ -n "$metrics_pid" ]; then kill "$metrics_pid" 2>/dev/null || true; fi
	if [ -n "$upload_pid" ]; then kill "$upload_pid" 2>/dev/null || true; fi
	if [ -n "$metrics_pid" ]; then wait "$metrics_pid" 2>/dev/null || true; fi
	if [ -n "$upload_pid" ]; then wait "$upload_pid" 2>/dev/null || true; fi
	if ! upload_manifest; then
		printf 'repave-run: final manifest upload failed\n' >&2
		[ "$rc" -ne 0 ] || rc=1
	fi
	printf '%s\n' "$rc" >"$WORK/exit"
	storage_put "$WORK/exit" "$REPAVE_RUN_PREFIX/exit" >/dev/null ||
		printf 'repave-run: could not store the exit status\n' >&2
	printf 'repave-run: exit %s\n' "$rc" >&2
	exit "$rc"
}

storage_get "$REPAVE_RUN_PREFIX/list.jsonl" "$WORK/list.jsonl" || exit 1
storage_get "$REPAVE_RUN_PREFIX/$REPAVE_MANIFEST" "$WORK/$REPAVE_MANIFEST" || exit 1
if [ "${REPAVE_REPOINTS:-0}" = 1 ]; then
	storage_get "$REPAVE_RUN_PREFIX/repoints.jsonl" "$WORK/repoints.jsonl" || exit 1
fi

trap cleanup EXIT
trap 'exit 130' INT TERM

metrics_loop &
metrics_pid=$!
upload_loop &
upload_pid=$!

if [ "$REPAVE_MODE" = repave ]; then
	args=(repave -isolate -bucket "${REPAVE_BUCKET:?}" -apply -move -j "$REPAVE_JOBS" \
		-tmpdir "$WORK/tmp" -list "$WORK/list.jsonl" -manifest "$WORK/$REPAVE_MANIFEST")
elif [ "$REPAVE_MODE" = infer ]; then
	args=(infer -isolate -j "$REPAVE_JOBS" -tmpdir "$WORK/tmp" -list "$WORK/list.jsonl" -manifest "$WORK/$REPAVE_MANIFEST")
	if [ "${REPAVE_REPOINTS:-0}" = 1 ]; then
		args+=(-repoints "$WORK/repoints.jsonl")
	fi
else
	printf 'repave-run: unknown mode %s\n' "$REPAVE_MODE" >&2
	exit 2
fi

paver "${args[@]}"
