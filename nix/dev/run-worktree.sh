set -eu

# The dev-server and Paver use worktree-specific sockets; Postgres and Departer
# stay shared with the main checkout, whose dev-server routes the subdomain.
if [ ! -f .worktree ]; then
  echo "Error: no .worktree marker found."
  echo "This is the main checkout — use 'run' instead."
  echo "(Worktrees are created with 'workmux add <name>'.)"
  exit 1
fi

NAME=$(cat .worktree)
export DEV_SOCKET="/tmp/eae-dev-${NAME}.sock"
export PAVER_SOCKET="/tmp/paver-server-${NAME}.sock"
PIDFILE="/tmp/eae-dev-${NAME}.pid"

rm -f "$DEV_SOCKET"

# Killing this pid runs the TERM trap used to restart the dev server.
echo $$ > "$PIDFILE"

# Let macOS validate GDAL's dylibs while the dev server boots.
echo "Starting worktree Paver: $NAME"
{ "$RUN_PAVER" 2>&1 1>&3 | sed 's/.*/\x1b[31mPAVER: &\x1b[0m/' >&2; } 3>&1 | sed 's/.*/\x1b[36mPAVER: &\x1b[0m/' &
PAVER_PID=$!

echo "Starting worktree dev server: $NAME"
echo "  Dev socket:   $DEV_SOCKET"
echo "  Paver socket: $PAVER_SOCKET"
echo "  URL:          http://${NAME}.eae.localhost"

node "$PWD/dev-server.js" &
DEV_SERVER_PID=$!

cleanup() {
  echo "Stopping worktree dev server and Paver..."
  for pid in "$DEV_SERVER_PID" "$PAVER_PID"; do
    if kill -0 "$pid" 2>/dev/null; then
      kill "$pid" 2>/dev/null || true
    fi
  done
  rm -f "$DEV_SOCKET" "$PAVER_SOCKET" "$PIDFILE"
  exit
}

trap cleanup INT TERM

wait
