echo "Starting Paver..."
echo "(first launch is slow: macOS validates GDAL's dylib signatures)"

REPO="$PWD"

# Worktrees use a dedicated socket so they do not replace the main checkout's.
if [ -f .worktree ]; then
  SOCKET="/tmp/paver-server-$(cat .worktree).sock"
else
  SOCKET="/tmp/paver-server.sock"
fi

rm -f "$SOCKET"
mkdir -p "$REPO/data/paver"

# Local Storage's bucket set takes precedence when run-supabase has written it.
BUCKETS="$REPO/paver/paver-buckets.json"
if [ -f "$REPO/data/supabase/paver-buckets.json" ]; then
  BUCKETS="$REPO/data/supabase/paver-buckets.json"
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
