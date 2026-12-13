echo "Starting Departer..."

REPO="$PWD"

# The spawned offroad build locates its workspace through these variables.
export OFFROAD_WORKSPACE="$REPO/offroad"
export DEPARTER_TMPDIR="$REPO/data/departer-builds"
export DEPARTER_STATIC="/departer/builds"

rm -f /tmp/departer-server.sock
mkdir -p "$DEPARTER_TMPDIR"

"$REPO/departer/departer" \
  -script "$REPO/departer/departer.local.sh" \
  -tmpdir "$DEPARTER_TMPDIR" \
  -role master -role root -role leader \
  -pubkey "$REPO/ea-public.pem" \
  -socket /tmp/departer-server.sock &

DEPARTER_PID=$!

cleanup() {
  echo "Stopping Departer..."
  if kill -0 "$DEPARTER_PID" 2>/dev/null; then
    kill "$DEPARTER_PID" 2>/dev/null
  fi
  # run's color pipeline leaves DEPARTER_PID pointing at sed, not departer.
  pkill -f -- "-socket /tmp/departer-server.sock" 2>/dev/null || true
  rm -f /tmp/departer-server.sock
  exit
}

trap cleanup INT TERM

echo "Departer started with PID: $DEPARTER_PID"
wait "$DEPARTER_PID"
