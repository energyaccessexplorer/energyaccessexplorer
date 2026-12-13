echo "Starting development server on port 80..."

node "$PWD/dev-server.js" &
DEV_SERVER_PID=$!

cleanup() {
  echo "Stopping development server..."
  if kill -0 "$DEV_SERVER_PID" 2>/dev/null; then
    kill "$DEV_SERVER_PID" 2>/dev/null
  fi
  pkill -f "node.*dev-server" 2>/dev/null || true
  exit
}

trap cleanup INT TERM

echo "Development server started with PID: $DEV_SERVER_PID"
wait "$DEV_SERVER_PID"
