if [ -f .worktree ]; then
  echo "Error: this is a worktree (.worktree marker present)."
  echo "The full stack runs only in the main checkout — use 'run-worktree' here."
  exit 1
fi

echo "Starting all services..."

PIDS=""

echo "Starting PostgreSQL service..."
{ "$RUN_POSTGRES" 2>&1 1>&3 | sed 's/.*/\x1b[31mPOSTGRES: &\x1b[0m/' >&2; } 3>&1 | sed 's/.*/\x1b[34mPOSTGRES: &\x1b[0m/' &
POSTGRES_PID=$!
PIDS="$PIDS $POSTGRES_PID"

# Paver starts first so macOS can validate GDAL's dylibs while the other
# services boot; the readiness gate below waits for its socket.
echo "Starting Paver service..."
{ "$RUN_PAVER" 2>&1 1>&3 | sed 's/.*/\x1b[31mPAVER: &\x1b[0m/' >&2; } 3>&1 | sed 's/.*/\x1b[36mPAVER: &\x1b[0m/' &
PAVER_PID=$!
PIDS="$PIDS $PAVER_PID"

sleep 5

echo "Starting development server service..."
{ "$RUN_DEV_SERVER" 2>&1 1>&3 | sed 's/.*/\x1b[31mDEV-SERVER: &\x1b[0m/' >&2; } 3>&1 | sed 's/.*/\x1b[35mDEV-SERVER: &\x1b[0m/' &
DEV_SERVER_PID=$!
PIDS="$PIDS $DEV_SERVER_PID"
sleep 2

echo "Starting Departer service..."
{ "$RUN_DEPARTER" 2>&1 1>&3 | sed 's/.*/\x1b[31mDEPARTER: &\x1b[0m/' >&2; } 3>&1 | sed 's/.*/\x1b[32mDEPARTER: &\x1b[0m/' &
DEPARTER_PID=$!
PIDS="$PIDS $DEPARTER_PID"
sleep 2

cleanup() {
  echo ""
  echo "Stopping all services..."
  for pid in $PIDS; do
    if kill -0 "$pid" 2>/dev/null; then
      echo "Stopping process $pid"
      kill "$pid" 2>/dev/null || true
    fi
  done

  sleep 2

  for pid in $PIDS; do
    if kill -0 "$pid" 2>/dev/null; then
      echo "Force stopping process $pid"
      kill -9 "$pid" 2>/dev/null || true
    fi
  done

  exit
}

trap cleanup INT TERM

echo ""
echo "Waiting for services to become ready..."
wait_for_socket() {
  local name=$1
  local sock=$2
  local timeout=$3
  local i=0
  while [ ! -S "$sock" ]; do
    i=$((i+1))
    if [ "$i" -gt "$timeout" ]; then
      echo "  ! $name not ready after ${timeout}s ($sock) — continuing anyway"
      return 1
    fi
    if [ $((i % 10)) -eq 0 ]; then echo "  ... still waiting for $name (${i}s)"; fi
    sleep 1
  done
  echo "  ✓ $name ready ($sock)"
}
wait_for_socket "Departer" /tmp/departer-server.sock 30 || true
wait_for_socket "Paver" /tmp/paver-server.sock 180 || true

echo ""
echo "All services started successfully!"
echo "- PostgreSQL: Database server running"
echo "- Paver: Geoprocessing service (/tmp/paver-server.sock)"
echo "- Departer: Offline-build service (/tmp/departer-server.sock)"
echo "- Dev Server: http://eae.localhost:80"
echo "  * Live CSS reload enabled"
echo "  * Auto-rebuild on file changes (tool/src, tool/stylesheets, tool/views, admin/src)"
echo "  * Routes: / → website, /tool/ → tool, /admin/ → admin, /api/ → Supabase"
echo "  *         /paver/ → Paver, /departer/ → Departer"
echo ""
echo "Services running with PIDs: $PIDS"
echo "Press Ctrl+C to stop all services."

wait
