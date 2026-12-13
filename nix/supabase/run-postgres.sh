echo "Starting PostgreSQL..."

export PGDATA=$PWD/data/postgres
export PGHOST=/tmp/eae-postgres
mkdir -p "$PGHOST"

LOG_TAILER_PID=""

if [ ! -d "$PGDATA" ]; then
  echo "First-time setup: Initializing PostgreSQL database..."
  initdb \
    -D "$PGDATA" \
    --auth-local=trust \
    --auth-host=trust
fi

if pg_ctl -D "$PGDATA" status > /dev/null 2>&1; then
  echo "PostgreSQL is already running"
  POSTGRES_PID=$(pg_ctl -D "$PGDATA" status | \
    grep -o 'PID: [0-9]*' | cut -d' ' -f2)
else
  echo "Starting PostgreSQL..."
  pg_ctl \
    -D "$PGDATA" \
    -o "-k $PGHOST -p 5432 -h '*'" \
    -l "$PGDATA/postgresql.log" \
    start
  sleep 3
  POSTGRES_PID=$(pg_ctl -D "$PGDATA" status | \
    grep -o 'PID: [0-9]*' | cut -d' ' -f2)

  echo "Starting PostgreSQL log monitor..."
  tail -f "$PGDATA/postgresql.log" 2>/dev/null &
  LOG_TAILER_PID=$!
fi

until pg_isready --host="$PGHOST" --port=5432 > /dev/null 2>&1; do
  sleep 1
done

echo "PostgreSQL service started successfully"
echo "Socket: $PGHOST/.s.PGSQL.5432"
echo "PostgreSQL PID: $POSTGRES_PID"

cleanup() {
  echo "Stopping PostgreSQL..."
  if [ -n "$LOG_TAILER_PID" ] && kill -0 "$LOG_TAILER_PID" 2>/dev/null; then
    kill "$LOG_TAILER_PID" 2>/dev/null
  fi
  if [ -d "$PGDATA" ] && \
     pg_ctl -D "$PGDATA" status > /dev/null 2>&1; then
    pg_ctl -D "$PGDATA" stop
  fi
  exit
}

trap cleanup INT TERM

if [ -n "$LOG_TAILER_PID" ]; then
  wait "$LOG_TAILER_PID"
else
  while kill -0 "$POSTGRES_PID" 2>/dev/null; do
    sleep 1
  done
fi
