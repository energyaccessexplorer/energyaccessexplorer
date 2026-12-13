echo "Stopping all services..."

export PGDATA=$PWD/data/postgres

if [ -d "$PGDATA" ] && \
   pg_ctl -D "$PGDATA" status > /dev/null 2>&1; then
  echo "Stopping PostgreSQL..."
  pg_ctl -D "$PGDATA" stop \
    2>&1 | sed 's/.*/\x1b[34m&\x1b[0m/'
  echo "PostgreSQL stopped successfully"
else
  echo "PostgreSQL is not running"
fi

if pgrep -f "node.*dev-server" > /dev/null; then
  echo "Stopping development server..." | sed 's/.*/\x1b[35m&\x1b[0m/'
  pkill -f "node.*dev-server" || true
  echo "Development server stopped successfully" | sed 's/.*/\x1b[35m&\x1b[0m/'
else
  echo "Development server is not running" | sed 's/.*/\x1b[35m&\x1b[0m/'
fi

# Match only this checkout's socket so one worktree cannot stop another's Paver.
if [ -f .worktree ]; then
  PAVER_SOCK="/tmp/paver-server-$(cat .worktree).sock"
else
  PAVER_SOCK="/tmp/paver-server.sock"
fi
if pgrep -f -- "-socket $PAVER_SOCK" > /dev/null; then
  echo "Stopping Paver..." | sed 's/.*/\x1b[36m&\x1b[0m/'
  pkill -f -- "-socket $PAVER_SOCK" || true
  rm -f "$PAVER_SOCK"
  echo "Paver stopped successfully" | sed 's/.*/\x1b[36m&\x1b[0m/'
else
  echo "Paver is not running" | sed 's/.*/\x1b[36m&\x1b[0m/'
fi

if pgrep -f "/departer/departer -script" > /dev/null; then
  echo "Stopping Departer..." | sed 's/.*/\x1b[32m&\x1b[0m/'
  pkill -f "/departer/departer -script" || true
  rm -f /tmp/departer-server.sock
  echo "Departer stopped successfully" | sed 's/.*/\x1b[32m&\x1b[0m/'
else
  echo "Departer is not running" | sed 's/.*/\x1b[32m&\x1b[0m/'
fi

echo "All services stopped"
