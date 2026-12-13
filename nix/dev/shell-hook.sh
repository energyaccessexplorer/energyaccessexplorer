export SHELL="$EAE_ZSH"
export PGDATA=$PWD/data/postgres
export PGHOST=/tmp/eae-postgres
export PGDATABASE=eae_supabase
export EAE_COMMON_SRC=$PWD/common

export LD_LIBRARY_PATH="$EAE_POSTGRESQL/lib:${LD_LIBRARY_PATH:-}"
export PGLIB="$EAE_POSTGRESQL/lib"
export PG_CONFIG="$EAE_POSTGRESQL/bin/pg_config"

# Rewrite the shared development keypair on every shell entry.
cp -f "$EAE_DEV_JWK_PRIVATE" ea-private.jwk && chmod 600 ea-private.jwk
cp -f "$EAE_DEV_JWK_PUBLIC" ea.jwk && chmod 644 ea.jwk
cp -f "$EAE_DEV_PUBKEY_PEM" ea-public.pem && chmod 644 ea-public.pem

# The apps' builds require these; CI supplies its project's values.
export SUPABASE_URL="${SUPABASE_URL:-http://eae.localhost}"
export SUPABASE_ANON_KEY="${SUPABASE_ANON_KEY:-$(node "$EAE_SIGN_JWT" ea-private.jwk anon)}"

if [ ! -d "node_modules" ]; then
  echo "Installing dev server dependencies..."
  npm install 2>&1 | sed 's/.*/\x1b[36m&\x1b[0m/'
fi

if [ ! -d "tool/node_modules" ]; then
  echo "Installing tool dependencies..."
  cd tool && npm install && cd .. 2>&1 | sed 's/.*/\x1b[36m&\x1b[0m/'
fi

if [ ! -d "admin/node_modules" ]; then
  echo "Installing admin dependencies..."
  cd admin && npm install && cd .. 2>&1 | sed 's/.*/\x1b[36m&\x1b[0m/'
fi

echo "Development environment loaded"
echo "Go version: $(go version)"
echo "bmake available: $(command -v bmake)"
echo "PostgreSQL 17 available"
echo "PostgreSQL data dir: $PGDATA"
echo ""
echo "Available commands:"
echo "  run             - Start PostgreSQL, Paver, dev server and Departer"
echo "  run-supabase    - Start Supabase Auth, Storage and PostgREST"
echo "  run-postgres    - Start the local PostgreSQL cluster only"
echo "  run-dev-server  - Start development server only"
echo "  run-paver       - Start Paver service only"
echo "  run-departer    - Start Departer service only"
echo "  run-worktree    - Start dev server for a workmux worktree (unix socket)"
echo "  stop            - Stop all services"
echo "  database        - Open the local Supabase database shell (psql)"
echo "  workmux add <n> - Create a worktree + tmux window for parallel agents"

if [ -z "${NIX_ZSH_LAUNCHED:-}" ] && [ -t 0 ] && [[ $- == *i* ]]; then
  export NIX_ZSH_LAUNCHED=1
  exec "$EAE_ZSH"
fi
