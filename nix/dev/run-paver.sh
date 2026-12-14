# run-paver — local Paver, on the checkout's socket.
#
# The bucket list names where objects go; the credentials it names come from
# the environment at run time, so no local bucket file holds a secret.
#
#   PAVER_BUCKETS_FILE  the list to use instead of the checkout's own
#
# A credential the list names is resolved, in order, from the environment, from
# the Supabase stack's data/supabase/keys.env, and from pass as eae/s3/<bucket>-
# key, -secret and -service-key. Worktrees read the main checkout's stack: the
# services are shared, and its Storage bucket set is the one they write to.

echo "Starting Paver..."
echo "(first launch is slow: macOS validates GDAL's dylib signatures)"

REPO="$PWD"

# A worktree's Paver is fed by the main checkout's run-supabase; the services
# are shared. Everything but the socket is the same in both.
MAIN="$REPO"
COMMON=$(git -C "$REPO" rev-parse --git-common-dir 2>/dev/null || true)
if [ -n "$COMMON" ] && [ -d "$COMMON" ]; then
  MAIN=$(cd "$(dirname "$COMMON")" && pwd)
fi
KEYS="$MAIN/data/supabase/keys.env"

# Several checkouts share the machine, so each names its own socket.
if [ -n "${PAVER_SOCKET:-}" ]; then
  SOCKET="$PAVER_SOCKET"
elif [ "$MAIN" = "$REPO" ]; then
  SOCKET="/tmp/paver-server.sock"
else
  SOCKET="/tmp/paver-server-$(basename "$REPO").sock"
fi

BUCKETS="${PAVER_BUCKETS_FILE:-}"
if [ -z "$BUCKETS" ]; then
  BUCKETS="$REPO/paver/paver-buckets.json"
  if [ -f "$MAIN/data/supabase/paver-buckets.json" ]; then
    BUCKETS="$MAIN/data/supabase/paver-buckets.json"
  fi
fi

rm -f "$SOCKET"
mkdir -p "$REPO/data/paver"

# Every credential the list holds in plaintext: "<bucket> <field>".
plaintext() {
  jq -r '.[] as $b
    | [["key", $b.key], ["secret", $b.secret], ["service_key", $b.service_key]][]
    | select((.[1] // "") != "" and ((.[1] | startswith("$")) | not))
    | "\($b.name) \(.[0])"' "$BUCKETS"
}

# Every credential the list names: "<bucket>\t<field>\t<variable>".
named() {
  jq -r '.[] as $b
    | [["key", $b.key], ["secret", $b.secret], ["service_key", $b.service_key]][]
    | select((.[1] // "") | startswith("$"))
    | [$b.name, .[0], (.[1] | sub("^\\$"; "") | sub("^\\{"; "") | sub("\\}$"; ""))] | @tsv' "$BUCKETS"
}

# A plaintext credential has to move out of the file first; its value is never
# printed, only the fields that hold one.
if [ -f "$BUCKETS" ]; then
  if ! held=$(plaintext); then
    echo "run-paver: $BUCKETS is not a JSON list of buckets" >&2
    exit 1
  fi
  if [ -n "$held" ]; then
    {
      echo "run-paver: $BUCKETS holds credentials in plaintext:"
      printf '%s\n' "$held" | sed 's/^/  /'
      echo
      cat <<'EOF'
Paver reads a credential from the environment instead, e.g.
  "key": "$PAVER_BUCKET_INDIA_KEY", "secret": "$PAVER_BUCKET_INDIA_SECRET"
run-paver takes those from pass (eae/s3/<bucket>-key, -secret) when they are
not already set. Move them out of the file with:

  nix run .#paver-buckets-migrate    # stores them in pass, rewrites the file

data/supabase/paver-buckets.json is run-supabase's: restart it to rewrite
that one. See paver/README.md (Buckets).
EOF
    } >&2
    exit 1
  fi
fi

# Resolve one named credential, exporting it for paver. A name that cannot be
# resolved is an error naming the variable, never a credential echoed.
export_credential() {
  local name=$1 field=$2 var=$3 value="" entry=""
  case $var in
    '' | [0-9]* | *[!A-Za-z0-9_]*)
      echo "run-paver: bucket '$name': $field names no variable ('$var')" >&2
      return 1
      ;;
  esac
  [ -z "${!var:-}" ] || return 0
  if [ -f "$KEYS" ]; then
    value=$(sed -n "s/^$var=//p" "$KEYS" | head -n 1)
  fi
  case $var in
    PAVER_BUCKET_*)
      entry="eae/s3/$(printf '%s' "$name" | tr '[:upper:]' '[:lower:]')-$(printf '%s' "$field" | tr '_' '-')"
      if [ -z "$value" ] && command -v pass >/dev/null 2>&1; then
        value=$(pass show "$entry" 2>/dev/null | head -n 1) || value=""
      fi
      ;;
  esac
  if [ -z "$value" ]; then
    if [ -n "$entry" ]; then
      echo "run-paver: bucket '$name' needs \$$var: set it, or store $entry in pass" >&2
    else
      echo "run-paver: bucket '$name' needs \$$var: set it (run-supabase writes keys.env for the local stack)" >&2
    fi
    return 1
  fi
  printf -v "$var" '%s' "$value"
  export "${var?}"
}

if [ -f "$BUCKETS" ]; then
  while IFS=$'\t' read -r name field var; do
    [ -n "$name" ] || continue
    export_credential "$name" "$field" "$var" || exit 1
  done < <(named)
else
  echo "run-paver: no bucket list at $BUCKETS: uploads fail until run-supabase has written one" >&2
fi

"$REPO/paver/paver" \
  -pubkey "$REPO/ea-public.pem" \
  -socket "$SOCKET" \
  -tmpdir "$REPO/data/paver" \
  -buckets "$BUCKETS" \
  -log "$REPO/data/paver/paver.log" &

PAVER_PID=$!

cleanup() {
  echo "Stopping Paver..."
  if kill -0 "$PAVER_PID" 2>/dev/null; then
    kill "$PAVER_PID" 2>/dev/null
  fi
  # run's color pipeline leaves PAVER_PID pointing at sed, not paver.
  pkill -f -- "-socket $SOCKET" 2>/dev/null || true
  rm -f "$SOCKET"
  exit
}

trap cleanup INT TERM

echo "Paver started with PID: $PAVER_PID (socket: $SOCKET)"
wait "$PAVER_PID"
