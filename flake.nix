{
  description = "Development environment for EAE website";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    flake-utils.url = "github:numtide/flake-utils";
    workmux.url = "github:raine/workmux";
  };

  outputs = { self, nixpkgs, flake-utils, workmux }:
    flake-utils.lib.eachDefaultSystem (system:
      let
        pkgs = nixpkgs.legacyPackages.${system};
      in
      let
        postgresql = pkgs.postgresql_17.withPackages (ps: [
          ps.pgjwt
        ]);

        # Dev-only JWT signing keypair, shared by every service that needs one:
        # admin's mock auth (dev-server.js signs with ea-private.jwk), Paver and
        # Departer (verify with ea-public.pem via -pubkey), and PostgREST (verifies
        # with ea.jwk, the public JWK form). Baked into the flake so every checkout
        # and worktree gets the exact same matching triplet — no local generation
        # step, no possibility of drift between them.
        dev-jwk-private = pkgs.writeText "ea-private.jwk" ''
          {
            "kty": "RSA",
            "n": "wjsNP2immAGmo-7MV5dXrIGuB3x7jHyNiiEaqZvIvPmNYSI-kOnIQAFhZEKAlDQHyVBlAadQNr4rjgetTBY8yO6crwuGsGf8bKbCF8lnoe1jXh6w8boS4kLriWGvq6YmI0NpamhZ5D7MPozPN0RUeYEoOZq-L_n1LbuM3Yi4XunQxIB5uXszmuJAOMZmvhWREckPRKANIivS-As7ea8OzS00xPvrz7Bd-tom4bkdqCzuzty1dYxkv67uA_i1AMMFc4x0mioJ6O9FBdIZyOJdg-OydoNjVrCM3HQr-eRhpZGkBoXVj8xIVZXhhNHubbRT2wu8yx3G8yDbqlxZG1lBkQ",
            "e": "AQAB",
            "d": "JHmI8xmwwVZ8CAiR_Lf52bYvq427uOXyAZjWZDgSYjSeEXnoFHgmqChqNPUNJue_d5V-pmkYdfNQBBfaejGp4BT5PSEVvd6FR5UoWWWz7bOCB9yNH5PxNGbbSx0aa4pj2pbv_rDSgrutSOjSCB-vmnLADlNKOIHBAoHYQgkJEJ-VsCMgOlJwk4-rbPIy_GRCQIZqAaWiHc_z23vOLQehdIMnHmQ_sR35kNRG9BjqfSd_Kui_xCUHSQDrbXjsgL744wNPykhbreleLbIkC2Zs_Fb1hhBIlTkTjVTwYRCrHTUX685-v_nIuzoK6rrhHHyrn0KaMhbLzXNAyf1fozhibQ",
            "p": "7VrmaRxCyWyhDdFdYwHICW_EjN1AHFfM0gyy1HekgJy45mjXwKSZliIGJEkTn3JD6cQ4L0Sn7O2y0V-NEKJvlwritp_E2a-ch8dpUePybp2X_UCmCr9Vqk1FLiS7VueZldabbnM_FD21vJXSP2NrE2FYCL9mHoBR_5yiTOpVSYU",
            "q": "0Xzwop2csoE-mi6B1iTE_vSme_GjvtwE5Cc42s8lVN1ZD0E2V29igIEmrUTedD2ItJ4Qg0f1pU49MD53_OHsHyHeaJLPReHdj8GlHRU4ulCisGOtVbsiWm5EPYTuTAMfNyFcr6TzpzxOvSXVcii_iHU0T18SRgT38kzX3jhI750",
            "dp": "uyed3uulzeWV6KtZk6Pn82jp9pjO4IpquoXAzL-6Op9ZPHUXCpO_dx5E8X-dtXAIFN_f3YWpU6zp_yX0uVUb4GF4-r9oHK3YI0gdx7CRjJ8_JTZAtuC_z5U2I3hbL99Wv0uFK8Y7yt4N2zHXopvl5lYvcFZbU1mjToZXg4aS0XE",
            "dq": "rJw16sfThYHZA1GuybQiXbFYPGguc-T2YseuoRxtti9sYpVpIUI194xzQfGtGjpZmfljwchZL4v3_vh6BXRiCoTtrVzKTNp-pST516zUwTAP3SdEe49mDv0sXURa1Wb9IX_rzw4rdXDLsC6sYRQSPW3VXFEJzYfqhUur0v6tmkE",
            "qi": "3tv5ZrjQc50x4lfyIqQpehtrO1IWQtIryZbv80Gb1eRb11zz_gr8zvi6sgwUeCD7648jEl4ke3CJ7Pjm5YCGbjLQsi041g2OQ_4JsFlTYj7tqxnO2fTmzD7MNN7w97afHPnatEc0bhynj9jW373aJCT5lXpPXMdUC1ge2wiogPg",
            "alg": "RS256"
          }
        '';

        dev-jwk-public = pkgs.writeText "ea.jwk" ''
          {"kty":"RSA","n":"wjsNP2immAGmo-7MV5dXrIGuB3x7jHyNiiEaqZvIvPmNYSI-kOnIQAFhZEKAlDQHyVBlAadQNr4rjgetTBY8yO6crwuGsGf8bKbCF8lnoe1jXh6w8boS4kLriWGvq6YmI0NpamhZ5D7MPozPN0RUeYEoOZq-L_n1LbuM3Yi4XunQxIB5uXszmuJAOMZmvhWREckPRKANIivS-As7ea8OzS00xPvrz7Bd-tom4bkdqCzuzty1dYxkv67uA_i1AMMFc4x0mioJ6O9FBdIZyOJdg-OydoNjVrCM3HQr-eRhpZGkBoXVj8xIVZXhhNHubbRT2wu8yx3G8yDbqlxZG1lBkQ","e":"AQAB"}
        '';

        dev-pubkey-pem = pkgs.writeText "ea-public.pem" ''
          -----BEGIN PUBLIC KEY-----
          MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEAwjsNP2immAGmo+7MV5dX
          rIGuB3x7jHyNiiEaqZvIvPmNYSI+kOnIQAFhZEKAlDQHyVBlAadQNr4rjgetTBY8
          yO6crwuGsGf8bKbCF8lnoe1jXh6w8boS4kLriWGvq6YmI0NpamhZ5D7MPozPN0RU
          eYEoOZq+L/n1LbuM3Yi4XunQxIB5uXszmuJAOMZmvhWREckPRKANIivS+As7ea8O
          zS00xPvrz7Bd+tom4bkdqCzuzty1dYxkv67uA/i1AMMFc4x0mioJ6O9FBdIZyOJd
          g+OydoNjVrCM3HQr+eRhpZGkBoXVj8xIVZXhhNHubbRT2wu8yx3G8yDbqlxZG1lB
          kQIDAQAB
          -----END PUBLIC KEY-----
        '';

        # Self-hosted production's schema: database/sql/ at the last revision
        # that described it.
        legacy-schema = pkgs.writeShellScript "legacy-schema" ''
          set -eu
          rev=23e0714
          ${pkgs.git}/bin/git -C database show "$rev:split/schema-header.sql"
          ${pkgs.git}/bin/git -C database show "$rev:sql/include.txt" | while read -r file; do
            ${pkgs.git}/bin/git -C database show "$rev:''${file#./}"
            printf '\n\n'
          done
        '';

        run-postgres = pkgs.writeShellScriptBin "run-postgres" ''
          echo "Starting PostgreSQL..."

          export PGDATA=$PWD/data/postgres
          export PGHOST=/tmp/eae-postgres
          export PGDATABASE=eae
          mkdir -p "$PGHOST"

          # Initialize PostgreSQL if it doesn't exist
          if [ ! -d "$PGDATA" ]; then
            echo "First-time setup: Initializing PostgreSQL database..."
            ${postgresql}/bin/initdb \
              -D "$PGDATA" \
              --auth-local=trust \
              --auth-host=trust
          fi

          # Start PostgreSQL if not already running
          if ${postgresql}/bin/pg_ctl -D "$PGDATA" status > /dev/null 2>&1; then
            echo "PostgreSQL is already running"
            POSTGRES_PID=$(${postgresql}/bin/pg_ctl -D "$PGDATA" status | \
              grep -o 'PID: [0-9]*' | cut -d' ' -f2)
          else
            echo "Starting PostgreSQL..."
            ${postgresql}/bin/pg_ctl \
              -D "$PGDATA" \
              -o "-k $PGHOST -p 5432 -h '*'" \
              -l "$PGDATA/postgresql.log" \
              start
            sleep 3
            POSTGRES_PID=$(${postgresql}/bin/pg_ctl -D "$PGDATA" status | \
              grep -o 'PID: [0-9]*' | cut -d' ' -f2)
            
            # Start PostgreSQL log tailer
            echo "Starting PostgreSQL log monitor..."
            tail -f "$PGDATA/postgresql.log" 2>/dev/null &
            LOG_TAILER_PID=$!
          fi
          
          # Idempotent database setup - only run if eae database doesn't exist
          if ! ${postgresql}/bin/psql \
               --host="$PGHOST" \
               -d postgres \
               -lqt | cut -d \| -f 1 | grep -qw eae; then
            
            echo "Creating eae database..."
            ${postgresql}/bin/createdb eae --host="$PGHOST"
            
            echo "Creating database roles..."
            ${postgresql}/bin/psql \
              --host="$PGHOST" \
              -d eae \
              -c "DO \$\$ BEGIN IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'guest') THEN CREATE ROLE guest; END IF; END \$\$;"
            
            echo "Installing pgjwt extension..."
            ${postgresql}/bin/psql \
              --host="$PGHOST" \
              -d eae \
              -c "CREATE EXTENSION IF NOT EXISTS pgjwt CASCADE;"
            
            TABLE_COUNT=$(${postgresql}/bin/psql \
              --host="$PGHOST" \
              -d eae \
              -tAc "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = 'public';")

            if [ "$TABLE_COUNT" = "0" ]; then
              echo "Loading the self-hosted schema..."
              ${legacy-schema} | ${postgresql}/bin/psql \
                --host="$PGHOST" -d eae --quiet -v ON_ERROR_STOP=1 > /dev/null
            else
              echo "Schema already loaded (found $TABLE_COUNT tables)"
            fi
            
            echo "Database setup completed"
          else
            echo "eae database already exists"
          fi
          
          echo "PostgreSQL service started successfully"
          echo "Database: eae"
          echo "Socket: $PGHOST/.s.PGSQL.5432"
          echo "Connection: postgres://maca@/eae?host=$PGHOST"
          echo "PostgreSQL PID: $POSTGRES_PID"
          
          # Trap to cleanup PostgreSQL on exit
          cleanup() {
            echo "Stopping PostgreSQL..."
            if [ -n "$LOG_TAILER_PID" ] && kill -0 "$LOG_TAILER_PID" 2>/dev/null; then
              kill "$LOG_TAILER_PID" 2>/dev/null
            fi
            if [ -d "$PGDATA" ] && \
               ${postgresql}/bin/pg_ctl -D "$PGDATA" status > /dev/null 2>&1; then
              ${postgresql}/bin/pg_ctl -D "$PGDATA" stop
            fi
            exit
          }
          
          trap cleanup INT TERM
          
          # Keep the script running
          if [ -n "$LOG_TAILER_PID" ]; then
            wait $LOG_TAILER_PID
          else
            while kill -0 "$POSTGRES_PID" 2>/dev/null; do
              sleep 1
            done
          fi
        '';

        run-postgrest = pkgs.writeShellScriptBin "run-postgrest" ''
          echo "Starting PostgREST..."
          ${pkgs.postgrest}/bin/postgrest pgrest-conf &
          POSTGREST_PID=$!
          
          cleanup() {
            echo "Stopping PostgREST..."
            if kill -0 "$POSTGREST_PID" 2>/dev/null; then
              kill "$POSTGREST_PID" 2>/dev/null
            fi
            rm -f /tmp/eae-pgrest.sock
            exit
          }
          
          trap cleanup INT TERM
          
          echo "PostgREST started with PID: $POSTGREST_PID"
          wait $POSTGREST_PID
        '';

        run-dev-server = pkgs.writeShellScriptBin "run-dev-server" ''
          echo "Starting development server on port 80..."

          # Run from the repo root (where dev-server.js lives), as with the other services.
          # Start custom dev server with live reload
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
          wait $DEV_SERVER_PID
        '';

        run-paver = pkgs.writeShellScriptBin "run-paver" ''
          echo "Starting Paver..."
          echo "(first launch is slow: macOS validates GDAL's dylib signatures)"

          # REPO is the repo root (run from there, as with the other services).
          REPO="$PWD"

          # Worktrees get their own socket (named after the worktree) so they
          # don't steal the main checkout's paver-server.sock out from under it.
          if [ -f .worktree ]; then
            SOCKET="/tmp/paver-server-$(cat .worktree).sock"
          else
            SOCKET="/tmp/paver-server.sock"
          fi

          rm -f "$SOCKET"
          mkdir -p "$REPO/data/paver"

          # The local stack's bucket set when run-supabase has written one, so
          # paver writes into local Storage, never the real buckets.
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
            # $PAVER_PID (from run's `{ run-paver | sed; } | sed &` wrapper)
            # is actually the color-sed's PID, not paver's — this catches
            # the real orphaned process by socket instead of relying on it.
            pkill -f -- "-socket $SOCKET" 2>/dev/null || true
            rm -f "$SOCKET"
            exit
          }

          trap cleanup INT TERM

          echo "Paver started with PID: $PAVER_PID (socket: $SOCKET)"
          wait $PAVER_PID
        '';

        run-departer = pkgs.writeShellScriptBin "run-departer" ''
          echo "Starting Departer..."

          # REPO is the repo root (run from there, as with the other services).
          REPO="$PWD"

          # Exported so the spawned departer.sh (the offroad build) can locate things
          # without any absolute paths baked in. Mirrors the prod departer.sh-tmpl vars.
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
            # Same PID-mismatch issue as Paver's cleanup — catch the real
            # orphaned process by socket instead of relying on $DEPARTER_PID.
            pkill -f -- "-socket /tmp/departer-server.sock" 2>/dev/null || true
            rm -f /tmp/departer-server.sock
            exit
          }

          trap cleanup INT TERM

          echo "Departer started with PID: $DEPARTER_PID"
          wait $DEPARTER_PID
        '';

        # Renders a Markdown report with embedded ```mermaid blocks to a
        # single self-contained HTML file. Defaults to
        # eae-infrastructure-report.md; pass another path as $1 to render a
        # different report (e.g. eae-stack-overview.md). Turning the result
        # into a PDF (e.g. printing from a browser) is left to the caller.
        #
        # Diagrams are rendered to SVG and inlined directly into the HTML
        # body (not referenced via <img>), so the page's own <style> block
        # can cascade into them if needed. An <img>-embedded SVG is an
        # opaque black box to the parent document's CSS; an inlined <svg>
        # is not.
        #
        # nixpkgs has no aarch64-darwin build of chromium, so mermaid-cli's
        # diagram rendering goes through a puppeteer-managed
        # chrome-headless-shell instead (downloaded once per machine into
        # ~/.cache/puppeteer, then reused).
        build-infra-html = pkgs.writeShellScriptBin "build-infra-html" ''
          set -euo pipefail

          REPORT="''${1:-eae-infrastructure-report.md}"
          OUT="''${REPORT%.md}.html"

          if [ ! -f "$REPORT" ]; then
            echo "Run this from the repo root ($REPORT not found here)." >&2
            exit 1
          fi

          RENDER_DIR="$(mktemp -d)"
          trap 'rm -rf "$RENDER_DIR"' EXIT

          echo "Ensuring a headless Chrome is available for diagram rendering..."
          npx --yes puppeteer browsers install chrome-headless-shell >/dev/null
          CHROME="$(find "$HOME/.cache/puppeteer/chrome-headless-shell" -type f -name 'chrome-headless-shell' 2>/dev/null | sort -V | tail -n1)"
          if [ -z "$CHROME" ]; then
            echo "Could not locate chrome-headless-shell after install." >&2
            exit 1
          fi

          echo "Extracting Mermaid diagrams from $REPORT..."
          awk -v dir="$RENDER_DIR" '
            /```mermaid/ { n++; skip=1; fname=dir "/diagram" n ".mmd"; next }
            skip && /```/ { skip=0; print "<!--MERMAID_DIAGRAM_" n "-->"; next }
            skip { print > fname; next }
            { print }
          ' "$REPORT" > "$RENDER_DIR/final.md"

          echo "Rendering diagrams to SVG..."
          export PUPPETEER_EXECUTABLE_PATH="$CHROME"
          for f in "$RENDER_DIR"/diagram*.mmd; do
            [ -e "$f" ] || continue
            mmdc -i "$f" -o "''${f%.mmd}.svg" -b white
            sed -i.bak '/<?xml/d; /<!DOCTYPE/d' "''${f%.mmd}.svg" && rm -f "''${f%.mmd}.svg.bak"
          done

          echo "Building HTML..."
          cat > "$RENDER_DIR/style.css" <<'CSS'
body { font-family: -apple-system, Helvetica, Arial, sans-serif; max-width: 760px; margin: 40px auto; line-height: 1.5; color: #222; }
h1, h2, h3 { border-bottom: 1px solid #ddd; padding-bottom: 4px; }
table { border-collapse: collapse; width: 100%; margin: 1em 0; }
th, td { border: 1px solid #ccc; padding: 6px 10px; text-align: left; font-size: 0.85em; }
th { background: #f4f4f4; }
img, svg { max-width: 100%; height: auto; display: block; margin: 1em auto; }
code { background: #f4f4f4; padding: 1px 4px; border-radius: 3px; font-size: 0.9em; }
hr { border: none; border-top: 1px solid #ddd; margin: 2em 0; }
CSS
          pandoc "$RENDER_DIR/final.md" -o "$RENDER_DIR/pre.html" \
            --standalone --embed-resources -c "$RENDER_DIR/style.css"

          echo "Inlining rendered diagrams..."
          awk -v dir="$RENDER_DIR" '
            /<!--MERMAID_DIAGRAM_[0-9]+-->/ {
              line = $0
              sub(/.*MERMAID_DIAGRAM_/, "", line)
              sub(/-->.*/, "", line)
              svg = dir "/diagram" line ".svg"
              while ((getline svgline < svg) > 0) print svgline
              close(svg)
              next
            }
            { print }
          ' "$RENDER_DIR/pre.html" > "$PWD/$OUT"

          echo "Wrote $OUT"
        '';

        run = pkgs.writeShellScriptBin "run" ''
          if [ -f .worktree ]; then
            echo "Error: this is a worktree (.worktree marker present)."
            echo "The full stack runs only in the main checkout — use 'run-worktree' here."
            exit 1
          fi

          echo "Starting all services..."

          # Initialize service PIDs
          PIDS=""

          # Start PostgreSQL in background
          echo "Starting PostgreSQL service..."
          { ${run-postgres}/bin/run-postgres 2>&1 1>&3 | sed 's/.*/\x1b[31mPOSTGRES: &\x1b[0m/' >&2; } 3>&1 | sed 's/.*/\x1b[34mPOSTGRES: &\x1b[0m/' &
          POSTGRES_PID=$!
          PIDS="$PIDS $POSTGRES_PID"

          # Start Paver first: its first-launch GDAL dylib validation on macOS can take
          # a minute or more, so kick it off now and let it warm up while everything else
          # boots. (A readiness gate below waits for its socket before reporting ready.)
          echo "Starting Paver service..."
          { ${run-paver}/bin/run-paver 2>&1 1>&3 | sed 's/.*/\x1b[31mPAVER: &\x1b[0m/' >&2; } 3>&1 | sed 's/.*/\x1b[36mPAVER: &\x1b[0m/' &
          PAVER_PID=$!
          PIDS="$PIDS $PAVER_PID"

          # Give PostgreSQL time to start
          sleep 5

          # Start PostgREST in background
          echo "Starting PostgREST service..."
          { ${run-postgrest}/bin/run-postgrest 2>&1 1>&3 | sed 's/.*/\x1b[31mPGREST: &\x1b[0m/' >&2; } 3>&1 | sed 's/.*/\x1b[33mPGREST: &\x1b[0m/' &
          POSTGREST_PID=$!
          PIDS="$PIDS $POSTGREST_PID"
          sleep 2

          # Start development server in background (handles file watching and building)
          echo "Starting development server service..."
          { ${run-dev-server}/bin/run-dev-server 2>&1 1>&3 | sed 's/.*/\x1b[31mDEV-SERVER: &\x1b[0m/' >&2; } 3>&1 | sed 's/.*/\x1b[35mDEV-SERVER: &\x1b[0m/' &
          DEV_SERVER_PID=$!
          PIDS="$PIDS $DEV_SERVER_PID"
          sleep 2

          # Start Departer in background
          echo "Starting Departer service..."
          { ${run-departer}/bin/run-departer 2>&1 1>&3 | sed 's/.*/\x1b[31mDEPARTER: &\x1b[0m/' >&2; } 3>&1 | sed 's/.*/\x1b[32mDEPARTER: &\x1b[0m/' &
          DEPARTER_PID=$!
          PIDS="$PIDS $DEPARTER_PID"
          sleep 2

          # Trap to cleanup all services on exit
          cleanup() {
            echo ""
            echo "Stopping all services..."
            for pid in $PIDS; do
              if kill -0 "$pid" 2>/dev/null; then
                echo "Stopping process $pid"
                kill "$pid" 2>/dev/null
              fi
            done
            
            # Wait a moment for graceful shutdown
            sleep 2
            
            # Force kill any remaining processes
            for pid in $PIDS; do
              if kill -0 "$pid" 2>/dev/null; then
                echo "Force stopping process $pid"
                kill -9 "$pid" 2>/dev/null
              fi
            done
            
            exit
          }
          
          trap cleanup INT TERM

          # Readiness gate: wait for each service's socket before reporting ready, so we
          # never advertise the stack while Paver is still validating GDAL dylibs.
          echo ""
          echo "Waiting for services to become ready..."
          wait_for_socket() {
            name=$1; sock=$2; timeout=$3; i=0
            while [ ! -S "$sock" ]; do
              i=$((i+1))
              if [ "$i" -gt "$timeout" ]; then
                echo "  ! $name not ready after ''${timeout}s ($sock) — continuing anyway"
                return 1
              fi
              if [ $((i % 10)) -eq 0 ]; then echo "  ... still waiting for $name (''${i}s)"; fi
              sleep 1
            done
            echo "  ✓ $name ready ($sock)"
          }
          wait_for_socket "PostgREST" /tmp/eae-pgrest.sock 30
          wait_for_socket "Departer"  /tmp/departer-server.sock 30
          wait_for_socket "Paver"     /tmp/paver-server.sock 180

          echo ""
          echo "All services started successfully!"
          echo "- PostgreSQL: Database server running"
          echo "- PostgREST: API server running"
          echo "- Paver: Geoprocessing service (/tmp/paver-server.sock)"
          echo "- Departer: Offline-build service (/tmp/departer-server.sock)"
          echo "- Dev Server: http://eae.localhost:80"
          echo "  * Live CSS reload enabled"
          echo "  * Auto-rebuild on file changes (tool/src, tool/stylesheets, tool/views, admin/src)"
          echo "  * Routes: / → website, /tool/ → tool, /admin/ → admin, /api/ → PostgREST"
          echo "  *         /paver/ → Paver, /departer/ → Departer"
          echo ""
          echo "Services running with PIDs: $PIDS"
          echo "Press Ctrl+C to stop all services."
          
          # Wait for all background processes
          wait
        '';

        stop = pkgs.writeShellScriptBin "stop" ''
          echo "Stopping all services..."
          
          export PGDATA=$PWD/data/postgres
          
          # Stop PostgreSQL
          if [ -d "$PGDATA" ] && \
             ${postgresql}/bin/pg_ctl -D "$PGDATA" status > /dev/null 2>&1; then
            echo "Stopping PostgreSQL..."
            ${postgresql}/bin/pg_ctl -D "$PGDATA" stop \
              2>&1 | sed 's/.*/\x1b[34m&\x1b[0m/'
            echo "PostgreSQL stopped successfully"
          else
            echo "PostgreSQL is not running"
          fi
          
          # Stop dev server if running
          if pgrep -f "node.*dev-server" > /dev/null; then
            echo "Stopping development server..." | sed 's/.*/\x1b[35m&\x1b[0m/'
            pkill -f "node.*dev-server"
            echo "Development server stopped successfully" | sed 's/.*/\x1b[35m&\x1b[0m/'
          else
            echo "Development server is not running" | sed 's/.*/\x1b[35m&\x1b[0m/'
          fi

          # Stop PostgREST if running
          if pgrep -f "postgrest.*pgrest-conf" > /dev/null; then
            echo "Stopping PostgREST..." | sed 's/.*/\x1b[33m&\x1b[0m/'
            pkill -f "postgrest.*pgrest-conf"
            rm -f /tmp/eae-pgrest.sock
            echo "PostgREST stopped successfully" | sed 's/.*/\x1b[33m&\x1b[0m/'
          else
            echo "PostgREST is not running" | sed 's/.*/\x1b[33m&\x1b[0m/'
          fi

          # Stop Paver if running (only this checkout's own instance — each
          # worktree runs its own Paver on a socket named after it; a blind
          # pattern match here would kill every worktree's Paver at once).
          if [ -f .worktree ]; then
            PAVER_SOCK="/tmp/paver-server-$(cat .worktree).sock"
          else
            PAVER_SOCK="/tmp/paver-server.sock"
          fi
          if pgrep -f -- "-socket $PAVER_SOCK" > /dev/null; then
            echo "Stopping Paver..." | sed 's/.*/\x1b[36m&\x1b[0m/'
            pkill -f -- "-socket $PAVER_SOCK"
            rm -f "$PAVER_SOCK"
            echo "Paver stopped successfully" | sed 's/.*/\x1b[36m&\x1b[0m/'
          else
            echo "Paver is not running" | sed 's/.*/\x1b[36m&\x1b[0m/'
          fi

          # Stop Departer if running
          if pgrep -f "/departer/departer -script" > /dev/null; then
            echo "Stopping Departer..." | sed 's/.*/\x1b[32m&\x1b[0m/'
            pkill -f "/departer/departer -script"
            rm -f /tmp/departer-server.sock
            echo "Departer stopped successfully" | sed 's/.*/\x1b[32m&\x1b[0m/'
          else
            echo "Departer is not running" | sed 's/.*/\x1b[32m&\x1b[0m/'
          fi

          echo "All services stopped"
        '';

        database = pkgs.writeShellScriptBin "database" ''
          export PGDATA=$PWD/data/postgres
          export PGHOST=/tmp/eae-postgres
          export PGDATABASE=eae

          echo "Connecting to database: eae"
          exec ${postgresql}/bin/psql --host="$PGHOST" -d eae
        '';

        # The database submodule packages db in its own flake; a flake cannot
        # read submodule contents, so this resolves it at run time.
        db = pkgs.writeShellScriptBin "db" ''
          export DB_PLATFORM=${supabase-platform}/bin/supabase-platform
          dir=$PWD
          until [ -f "$dir/database/flake.nix" ] || [ -f "$dir/nix/db.sh" ] || [ "$dir" = / ]; do
            dir=$(dirname "$dir")
          done
          if [ -f "$dir/nix/db.sh" ]; then
            flake=$dir
          elif [ -f "$dir/database/flake.nix" ]; then
            flake=$dir/database
          else
            echo "db: no EAE checkout at or above $PWD" >&2
            exit 1
          fi
          exec nix --extra-experimental-features 'nix-command flakes' run "$flake#db" -- "$@"
        '';

        prod-database = pkgs.writeShellScriptBin "prod-database" ''
          echo "Connecting to production database via eae-prod..."
          exec ssh -t eae-prod psql
        '';

        prod-pull = pkgs.writeShellScriptBin "prod-pull" ''
          set -e

          export PGDATA=$PWD/data/postgres
          export PGHOST=/tmp/eae-postgres
          LOCAL_DB="postgres://maca@/eae?host=$PGHOST"

          echo "Rebuilding the local self-hosted schema..."
          ${postgresql}/bin/dropdb --force --if-exists eae
          ${postgresql}/bin/createdb eae
          ${postgresql}/bin/psql "$LOCAL_DB" -c "DO \$\$ BEGIN IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'guest') THEN CREATE ROLE guest; END IF; END \$\$;"
          ${legacy-schema} | ${postgresql}/bin/psql "$LOCAL_DB" --quiet -v ON_ERROR_STOP=1 > /dev/null

          echo "Streaming production data via SSH tunnel..."
          PROD_URI=$(ssh eae-prod "awk -F'\"' '/^db-uri/{print \$2}' /etc/postgrest/ea.conf")
          TUNNEL_URI=$(echo "$PROD_URI" | sed 's|@[^/]*/|@localhost:15432/|')

          ssh -f -N -L 15432:70.34.195.147:5432 eae-prod
          trap 'pkill -f "ssh.*-L 15432"' EXIT

          (
            echo "SET session_replication_role = replica;"
            ${postgresql}/bin/pg_dump "$TUNNEL_URI" --no-owner --data-only --enable-row-security \
              --exclude-table=users \
              --exclude-table=access \
              --exclude-table=datasets_permissions \
              --exclude-table=follows \
              --exclude-table=snapshots \
              --exclude-table=events_queue
          ) | ${postgresql}/bin/psql "$LOCAL_DB"

          pkill -f "ssh.*-L 15432" || true

          echo "Reloading PostgREST..."
          ${postgresql}/bin/psql "$LOCAL_DB" --quiet --command "NOTIFY pgrst, 'reload schema';"

          echo "Done. Local database loaded with production data."
        '';

        update-submodules = pkgs.writeShellScriptBin "update-submodules" ''
          set -eu

          # Submodules live at the repo root, one per entry in .gitmodules,
          # and in worktrees they are separate worktrees of those repos on the
          # worktree's branch. 'main' would already be checked out in the main
          # checkout, so this only makes sense there.
          if [ -f .worktree ]; then
            echo "Error: this is a worktree (.worktree marker present)."
            echo "Its submodules are on the worktree's branch, and 'main' is checked"
            echo "out in the main checkout — run this there instead."
            exit 1
          fi

          echo "Fetching and fast-forwarding submodules to their upstream..."
          echo ""
          echo "(each submodule's checked-out branch -> its @{u}; in practice"
          echo " origin/main for most, origin/trunk and origin/master for the rest)"
          echo ""

          # Names are git config identifiers (no spaces), so the word-split loop
          # is safe; paths are then read back verbatim per name.
          NAMES=$(${pkgs.git}/bin/git config --file .gitmodules --name-only --get-regexp '\.path$' \
            | ${pkgs.gnused}/bin/sed 's/^submodule\.//; s/\.path$//')

          FAILED=""
          for name in $NAMES; do
            sub=$(${pkgs.git}/bin/git config --file .gitmodules "submodule.$name.path")

            if [ ! -e "$sub/.git" ]; then
              printf '  skip   %-10s (not initialized)\n' "$sub"
              continue
            fi

            if ! ${pkgs.git}/bin/git -C "$sub" fetch --all --quiet; then
              printf '  FAIL   %-10s (fetch failed)\n' "$sub"
              FAILED="$FAILED $sub"
              continue
            fi

            branch=$(${pkgs.git}/bin/git -C "$sub" rev-parse --abbrev-ref HEAD)
            if [ "$branch" = "HEAD" ]; then
              printf '  skip   %-10s (detached HEAD)\n' "$sub"
              continue
            fi

            # Submodules here are not all on 'main' (database and departer use
            # 'trunk', offroad uses 'master'), so track the checked-out branch's
            # upstream rather than hardcoding one branch name.
            upstream=$(${pkgs.git}/bin/git -C "$sub" rev-parse --abbrev-ref --symbolic-full-name '@{u}' 2>/dev/null) \
              || upstream="origin/$branch"
            if ! ${pkgs.git}/bin/git -C "$sub" rev-parse --verify --quiet "$upstream" >/dev/null; then
              printf '  skip   %-10s (no upstream for %s)\n' "$sub" "$branch"
              continue
            fi

            before=$(${pkgs.git}/bin/git -C "$sub" rev-parse --short HEAD)
            if ${pkgs.git}/bin/git -C "$sub" merge --ff-only "$upstream" >/dev/null 2>&1; then
              after=$(${pkgs.git}/bin/git -C "$sub" rev-parse --short HEAD)
              if [ "$before" = "$after" ]; then
                printf '  ok     %-10s (already at %s, %s)\n' "$sub" "$upstream" "$after"
              else
                printf '  ok     %-10s (%s -> %s, %s)\n' "$sub" "$before" "$after" "$upstream"
              fi
            else
              printf '  FAIL   %-10s (cannot fast-forward %s to %s)\n' "$sub" "$branch" "$upstream"
              FAILED="$FAILED $sub"
            fi
          done

          echo ""
          if [ -n "$FAILED" ]; then
            echo "Some submodules could not be updated:$FAILED"
            echo "(dirty tree or diverged branch — resolve manually in each)"
            exit 1
          fi

          echo "All submodules up to date with their upstream."
          echo "Note: the recorded submodule pointers in this repo are now stale"
          echo "— 'git status' will show them; commit the new ones if you want to pin them."
        '';

        push-submodules = pkgs.writeShellScriptBin "push-submodules" ''
          set -eu

          # Pushes each submodule's currently checked-out branch to origin,
          # setting its upstream on the first push (`git push -u origin HEAD`).
          # Unlike update-submodules this is safe in a worktree too: there the
          # submodules are worktrees on the worktree's branch, and pushing them
          # is exactly how the branch gets shared — but note this pushes only
          # committed work, and never the superproject itself.
          echo "Pushing submodules' checked-out branches (git push -u origin HEAD)..."
          echo ""

          # Names are git config identifiers (no spaces), so the word-split loop
          # is safe; paths are then read back verbatim per name.
          NAMES=$(${pkgs.git}/bin/git config --file .gitmodules --name-only --get-regexp '\.path$' \
            | ${pkgs.gnused}/bin/sed 's/^submodule\.//; s/\.path$//')

          FAILED=""
          for name in $NAMES; do
            sub=$(${pkgs.git}/bin/git config --file .gitmodules "submodule.$name.path")

            if [ ! -e "$sub/.git" ]; then
              printf '  skip   %-10s (not initialized)\n' "$sub"
              continue
            fi

            branch=$(${pkgs.git}/bin/git -C "$sub" rev-parse --abbrev-ref HEAD)
            if [ "$branch" = "HEAD" ]; then
              printf '  skip   %-10s (detached HEAD)\n' "$sub"
              continue
            fi

            # How many commits are not on the upstream yet — also tells us when
            # there is nothing to do. No upstream yet (a brand-new branch) is
            # precisely the case -u exists for.
            if upstream=$(${pkgs.git}/bin/git -C "$sub" rev-parse --abbrev-ref --symbolic-full-name '@{u}' 2>/dev/null); then
              pending=$(${pkgs.git}/bin/git -C "$sub" rev-list --count "$upstream..HEAD")
            else
              upstream="origin/$branch"
              pending="new"
            fi

            if [ "$pending" = "0" ]; then
              printf '  ok     %-10s (already up to date with %s)\n' "$sub" "$upstream"
              continue
            fi

            if out=$(${pkgs.git}/bin/git -C "$sub" push -u origin HEAD 2>&1); then
              case "$pending" in
                new) printf '  ok     %-10s (new branch %s -> %s)\n' "$sub" "$branch" "$upstream" ;;
                *)   printf '  ok     %-10s (%s -> %s, %s new commit(s))\n' "$sub" "$upstream" "$branch" "$pending" ;;
              esac
            else
              printf '  FAIL   %-10s (push failed)\n' "$sub"
              printf '%s\n' "$out" | ${pkgs.gnused}/bin/sed '/^$/!s/^/         /'
              FAILED="$FAILED $sub"
            fi
          done

          echo ""
          if [ -n "$FAILED" ]; then
            echo "Some submodules could not be pushed:$FAILED"
            echo "(no access, non-fast-forward, or no commits on the branch — resolve manually)"
            exit 1
          fi

          echo "All submodules pushed."
        '';

        # libreoffice-bin's stock .app crashes headless on Darwin (its
        # NSApplicationLoad-calling spellchecker aborts without a
        # WindowServer session) -- tools/libreoffice-headless patches that.
        # On Linux the from-source `libreoffice` package already exposes a
        # working headless `bin/soffice`.
        soffice = pkgs.writeShellScriptBin "soffice" (
          if pkgs.stdenv.isDarwin
          then ''exec ${pkgs.callPackage ./tools/libreoffice-headless { }}/bin/soffice "$@"''
          else ''exec ${pkgs.libreoffice}/bin/soffice "$@"''
        );

        # Replaces the Supabase test project's data with production's, users
        # included (prod-pull leaves those out of local databases).
        #
        # Production's role (eae) neither owns users nor bypasses RLS, so users
        # is read with user.role set to 'root', which its "superusers" policy
        # admits; PostgREST sets the same GUC through private.user_credentials().
        #
        # export SUPABASE_DB_PASSWORD="$(pass show supabase/eae-db/dbpassword)"
        supabase-pull = pkgs.writeShellScriptBin "supabase-pull" ''
          set -e

          : "''${SUPABASE_DB_PASSWORD:?SUPABASE_DB_PASSWORD not set — export it from your password manager first}"

          SUPABASE_HOST="aws-0-eu-central-1.pooler.supabase.com"
          SUPABASE_USER="postgres.fjuzeptiewrqfxunivnu"
          TABLES="categories geographies datasets access datasets_permissions follows snapshots"

          WORK="$(mktemp -d)"
          trap 'pkill -f "ssh.*-L 15450" 2>/dev/null || true; rm -rf "$WORK"' EXIT

          echo "Tunneling to production Postgres via eae-prod..."
          ssh -f -N -L 15450:70.34.195.147:5432 eae-prod

          PROD_URI=$(ssh eae-prod "awk -F'\"' '/^db-uri/{print \$2}' /etc/postgrest/ea.conf")
          TUNNEL_URI=$(echo "$PROD_URI" | sed 's|@[^/]*/|@localhost:15450/|')

          echo "Dumping standard tables from production..."
          ${postgresql}/bin/pg_dump "$TUNNEL_URI" --data-only --no-owner --enable-row-security \
            $(for t in $TABLES; do echo "--table=$t"; done) \
            > "$WORK/standard.sql"

          echo "Extracting users (RLS-protected, unlocked via root-role GUC)..."
          ${postgresql}/bin/psql "$TUNNEL_URI" --quiet \
            -c "select set_config('user.role', 'root', false);" \
            -c "\copy (select email, about, id, rwid, disabled, role from public.users order by email) to '$WORK/users.copy' with (format text)"

          {
            echo "COPY public.users (email, about, id, rwid, disabled, role) FROM stdin;"
            cat "$WORK/users.copy"
            echo '\.'
          } > "$WORK/users.sql"

          pkill -f "ssh.*-L 15450" 2>/dev/null || true

          echo "Loading into Supabase (truncate + reload)..."
          PGPASSWORD="$SUPABASE_DB_PASSWORD" ${postgresql}/bin/psql \
            -h "$SUPABASE_HOST" -p 5432 -U "$SUPABASE_USER" -d postgres \
            --quiet -v ON_ERROR_STOP=1 \
            -c "SET session_replication_role = replica;" \
            -c "TRUNCATE public.categories, public.geographies, public.datasets, public.access, public.datasets_permissions, public.follows, public.snapshots, public.users CASCADE;" \
            -f "$WORK/standard.sql" \
            -f "$WORK/users.sql"

          # The truncate dropped the public.users rows of accounts created
          # through Supabase Auth, and handle_new_user() does not refire.
          echo "Repairing any auth.users accounts orphaned by the reload..."
          PGPASSWORD="$SUPABASE_DB_PASSWORD" ${postgresql}/bin/psql \
            -h "$SUPABASE_HOST" -p 5432 -U "$SUPABASE_USER" -d postgres \
            --quiet -v ON_ERROR_STOP=1 \
            -c "insert into public.users (id, email)
                select id, email from auth.users
                where id not in (select id from public.users)
                on conflict (id) do nothing;"

          echo "Done. Supabase now mirrors production."
        '';

        worktree-setup = pkgs.writeShellScriptBin "worktree-setup" ''
          # workmux post_create hook: via `nix run` (not `nix develop --command`, which
          # would npm-install before node_modules is COW-copied). Env: WM_HANDLE, WM_WORKTREE_PATH, WM_PROJECT_ROOT
          set -eu

          : "''${WM_HANDLE:?WM_HANDLE not set — run via workmux}"
          MAIN="''${WM_PROJECT_ROOT:?WM_PROJECT_ROOT not set — run via workmux}"
          WT="''${WM_WORKTREE_PATH:-$PWD}"

          cd "$WT"

          # Socket/subdomain-safe name
          NAME=$(printf '%s' "$WM_HANDLE" | tr -c 'A-Za-z0-9_-' '-')

          echo "[worktree-setup] Linking submodules from main checkout (tool, admin, website, database, paver, departer, offroad)..."
          for sub in tool admin website database paver departer offroad; do
            [ -e "$sub/.git" ] && continue
            rmdir "$sub" 2>/dev/null || true
            git -C "$MAIN/$sub" worktree add -b "$WM_HANDLE" "$WT/$sub" \
              || git -C "$MAIN/$sub" worktree add "$WT/$sub" "$WM_HANDLE"
          done

          # COW-copy (--reflink=auto, instant on APFS/btrfs) a path from the main checkout if present there and absent here.
          cow() {
            src="$MAIN/$1"
            dst="$WT/$1"
            [ -e "$src" ] || return 0
            [ -e "$dst" ] && return 0
            mkdir -p "$(dirname "$dst")"
            ${pkgs.coreutils}/bin/cp -R --reflink=auto "$src" "$dst"
            echo "[worktree-setup] COW-copied $1"
          }

          cow node_modules
          cow tool/node_modules
          cow admin/node_modules
          cow tool/dist
          cow admin/dist
          cow website/dist
          cow tool/.env
          cow admin/.env
          cow website/.env
          cow cache
          cow ea-private.jwk
          cow ea-public.pem
          cow ea.jwk
          cow paver/paver-buckets.json

          TICKET=$(printf '%s' "$WM_HANDLE" | grep -oiE '^eae-[0-9]+' | tr '[:lower:]' '[:upper:]')
          [ -n "$TICKET" ] && cow "jira-attachments/$TICKET"

          printf '%s\n' "$NAME" > .worktree

          cat > WORKTREE.md <<'EOF'
# Worktree: __NAME__

Your test URL: **http://__NAME__.eae.localhost**

Branch "__NAME__" is checked out in every submodule. Postgres, PostgREST and
Departer run shared from the main checkout; Paver runs its own dedicated
instance for this worktree (its own socket, named after the worktree).

Use the `run-eae` skill (`.claude/skills/run-eae/SKILL.md`) for how to
start the dev-server(s) and open this URL in a real browser (Claude:
claude-in-chrome; Kimi: kimi-webbridge) — same steps for every worktree,
just with __NAME__ as your subdomain. See AGENTS.md for the generic
overview and gotchas.

No pane runs this worktree's dev-server: you start and restart it yourself —
see "Worktree dev-server: you own it" in AGENTS.md before browsing your URL.
EOF
          sed -i.bak "s/__NAME__/$NAME/g" WORKTREE.md && rm -f WORKTREE.md.bak

          echo ""
          echo "[worktree-setup] Worktree '$NAME' ready."
          echo "[worktree-setup]   URL: http://$NAME.eae.localhost"
        '';

        worktree-teardown = pkgs.writeShellScriptBin "worktree-teardown" ''
          set -eu
          MAIN="''${WM_PROJECT_ROOT:?WM_PROJECT_ROOT not set — run via workmux}"
          WT="''${WM_WORKTREE_PATH:-$PWD}"
          HANDLE="''${WM_HANDLE:-}"

          SUBMODULES="tool admin website database paver departer offroad"
          BASE_BRANCH="main"

          if [ -z "$HANDLE" ]; then
            echo "[worktree-teardown] WM_HANDLE not set, skipping submodule merge/cleanup."
            exit 0
          fi

          STATE_DIR=$(mktemp -d)
          trap 'rm -rf "$STATE_DIR"' EXIT

          # Phase 1: classify each submodule (best-effort — never blocks removal).
          # Only tries to auto-squash-merge a genuinely open+mergeable PR; everything
          # else (no PR, closed PR, merged PR, GitHub lookup failure) just skips to
          # Phase 2, where `git branch -d` (not -D) is the actual safety net: it
          # refuses to delete a branch with commits unmerged anywhere reachable.
          for sub in $SUBMODULES; do
            if ! git -C "$MAIN/$sub" show-ref --verify --quiet "refs/heads/$HANDLE"; then
              echo "skip" > "$STATE_DIR/$sub"
              continue
            fi

            repo="energyaccessexplorer/$sub"
            pr_json=$(gh pr list --repo "$repo" --head "$HANDLE" --base "$BASE_BRANCH" --state open --json number,mergeable --limit 1 2>/dev/null || echo '[]')
            pr_count=$(echo "$pr_json" | jq 'length' 2>/dev/null || echo 0)

            if [ "$pr_count" -eq 0 ]; then
              echo "skip" > "$STATE_DIR/$sub"
              continue
            fi

            pr_number=$(echo "$pr_json" | jq -r '.[0].number')
            pr_mergeable=$(echo "$pr_json" | jq -r '.[0].mergeable')

            # mergeable is often UNKNOWN briefly; poll instead of trusting the first read.
            tries=0
            while [ "$pr_mergeable" = "UNKNOWN" ] && [ "$tries" -lt 5 ]; do
              sleep 2
              pr_mergeable=$(gh pr view "$pr_number" --repo "$repo" --json mergeable -q .mergeable 2>/dev/null || echo UNKNOWN)
              tries=$((tries + 1))
            done

            if [ "$pr_mergeable" = "MERGEABLE" ]; then
              echo "to-merge $pr_number" > "$STATE_DIR/$sub"
            else
              echo "skip" > "$STATE_DIR/$sub"
            fi
          done

          # Phase 2: execute.
          for sub in $SUBMODULES; do
            state=$(cat "$STATE_DIR/$sub")
            base="$BASE_BRANCH"
            repo="energyaccessexplorer/$sub"

            case "$state" in
              to-merge*)
                pr_number=$(echo "$state" | cut -d' ' -f2)
                if gh pr merge "$pr_number" --repo "$repo" --squash --delete-branch=false; then
                  echo "[worktree-teardown] Squash-merged $sub PR #$pr_number"
                  git -C "$MAIN/$sub" fetch origin
                  git -C "$MAIN/$sub" checkout "$base"
                  git -C "$MAIN/$sub" merge --ff-only "origin/$base"
                else
                  echo "[worktree-teardown] Could not squash-merge $sub PR #$pr_number, leaving branch '$HANDLE' in place." >&2
                fi
                ;;
            esac

            git -C "$MAIN/$sub" worktree remove --force "$WT/$sub" 2>/dev/null || true

            if git -C "$MAIN/$sub" show-ref --verify --quiet "refs/heads/$HANDLE"; then
              if git -C "$MAIN/$sub" branch -d "$HANDLE" 2>/dev/null; then
                echo "[worktree-teardown] Deleted merged branch '$HANDLE' in $sub"
              else
                echo "[worktree-teardown] Keeping branch '$HANDLE' in $sub (has commits not merged anywhere)"
              fi
            fi
          done

          # Phase 3: bump submodule pointers in the superproject and push.
          # Best-effort: a dirty or diverged main checkout must never block
          # removal. Sync via fetch + merge --ff-only — `git pull` honours
          # this repo's pull.rebase=true and aborts on a dirty tree even for
          # a no-op --ff-only pull.
          cd "$MAIN"
          if git fetch origin && git checkout main && git merge --ff-only origin/main; then
            git add tool admin website database paver departer offroad
            if git diff --cached --quiet; then
              echo "[worktree-teardown] No submodule pointers changed, nothing to push."
            else
              git commit -m "Update submodule pointers after merging $HANDLE"
              git push origin main
              echo "[worktree-teardown] Pushed submodule pointer update to main."
            fi
          else
            echo "[worktree-teardown] Skipped submodule pointer bump (could not fast-forward main)." >&2
          fi

          # Phase 4: remove the ticket's staging deploy, if any.
          TICKET=$(printf '%s' "$HANDLE" | grep -oiE '^eae-[0-9]+' | tr '[:lower:]' '[:upper:]')
          if [ -n "$TICKET" ]; then
            if ssh eae-test "if [ -d /var/www/html/pr/$TICKET ]; then rm -rf /var/www/html/pr/$TICKET; echo removed; else echo absent; fi" | grep -q removed; then
              echo "[worktree-teardown] Removed staging deploy for $TICKET from eae-test"
            fi

            # Paver has no removal API; kill the process (if any) then clean both dirs.
            if ssh eae-paver "
              pkill -TERM -f '^/var/www/paver-tickets/$TICKET/paver ' || true
              sleep 2
              pkill -KILL -f '^/var/www/paver-tickets/$TICKET/paver ' || true
              had=0
              [ -d /tmp/paver-staging-orchestrator/$TICKET ] && had=1
              [ -d /var/www/paver-tickets/$TICKET ] && had=1
              rm -rf /tmp/paver-staging-orchestrator/$TICKET /var/www/paver-tickets/$TICKET
              [ \"\$had\" = 1 ] && echo removed || echo absent
            " | grep -q removed; then
              echo "[worktree-teardown] Removed staging paver instance for $TICKET from eae-paver"
            fi

            if [ -d "$MAIN/jira-attachments/$TICKET" ]; then
              rm -rf "$MAIN/jira-attachments/$TICKET"
              echo "[worktree-teardown] Removed attachments for $TICKET"
            fi
          fi
        '';

        jira-list = pkgs.writeShellScriptBin "jira-list" ''
          set -eu

          : "''${JIRA_API_TOKEN:=$(${pkgs.pass}/bin/pass show eae.atlassian.com/jira-token)}"
          export JIRA_API_TOKEN

          exec ${pkgs.jira-cli-go}/bin/jira issue list \
            --plain \
            -p EAE \
            -q "assignee = currentUser()" \
            --order-by updated
        '';

        jira-view = pkgs.writeShellScriptBin "jira-view" ''
          set -eu

          KEY="''${1:?Usage: jira-view <TICKET-KEY>}"
          KEY_UPPER=$(printf '%s' "$KEY" | tr '[:lower:]' '[:upper:]')

          : "''${JIRA_API_TOKEN:=$(${pkgs.pass}/bin/pass show eae.atlassian.com/jira-token)}"
          : "''${JIRA_LOGIN_EMAIL:=$(${pkgs.pass}/bin/pass show eae.atlassian.com/login-email)}"
          export JIRA_API_TOKEN

          ${pkgs.jira-cli-go}/bin/jira issue view "$KEY_UPPER" --plain --comments 5

          # jira-cli-go's --plain view only prints the standard description
          # field, but ticket content (e.g. "Acceptance Criteria") often
          # lives in custom fields instead. Pull the full issue once and
          # surface every other populated rich-text custom field by name,
          # plus attachments, from the same response.
          ISSUE_JSON=$(${pkgs.curl}/bin/curl -s -u "$JIRA_LOGIN_EMAIL:$JIRA_API_TOKEN" \
            "https://gfw.atlassian.net/rest/api/3/issue/$KEY_UPPER?fields=*all&expand=names")

          EXTRA_FIELDS=$(printf '%s' "$ISSUE_JSON" | ${pkgs.jq}/bin/jq -r '
            .names as $names
            | .fields
            | to_entries[]
            | select(.key | startswith("customfield_"))
            | select(.value != null and (.value | type) == "object" and .value.type == "doc")
            | ($names[.key] // .key) as $label
            | ([.value | .. | .text? // empty] | join(" ")) as $text
            | select($text != "")
            | "\($label):\n\($text)\n"
          ')

          if [ -n "$EXTRA_FIELDS" ]; then
            echo ""
            echo "$EXTRA_FIELDS"
          fi

          # jira-cli-go has no attachment download command, so pull them
          # straight from the REST API with the same Basic Auth credentials.
          # -L is required: the content endpoint 303-redirects to the file.
          ATTACHMENTS=$(printf '%s' "$ISSUE_JSON" | ${pkgs.jq}/bin/jq -r '.fields.attachment // [] | .[].content')

          if [ -n "$ATTACHMENTS" ]; then
            DEST="$PWD/jira-attachments/$KEY_UPPER"
            mkdir -p "$DEST"
            echo ""
            echo "Downloading attachments to $DEST/ ..."
            printf '%s\n' "$ATTACHMENTS" | while IFS= read -r url; do
              (cd "$DEST" && ${pkgs.curl}/bin/curl -s -L -u "$JIRA_LOGIN_EMAIL:$JIRA_API_TOKEN" -O -J "$url")
            done
            echo ""
            echo "Saved attachments:"
            find "$DEST" -type f
          fi
        '';

        jira-figma = pkgs.writeShellScriptBin "jira-figma" ''
          set -eu

          KEY="''${1:?Usage: jira-figma <TICKET-KEY>}"
          KEY_UPPER=$(printf '%s' "$KEY" | tr '[:lower:]' '[:upper:]')

          : "''${JIRA_API_TOKEN:=$(${pkgs.pass}/bin/pass show eae.atlassian.com/jira-token)}"
          : "''${JIRA_LOGIN_EMAIL:=$(${pkgs.pass}/bin/pass show eae.atlassian.com/login-email)}"
          : "''${FIGMA_API_TOKEN:=$(${pkgs.pass}/bin/pass show figma.com/eae@macario.fastmail.com/token)}"

          LINKS=$(${pkgs.curl}/bin/curl -s -u "$JIRA_LOGIN_EMAIL:$JIRA_API_TOKEN" \
            "https://gfw.atlassian.net/rest/api/3/issue/$KEY_UPPER/remotelink" \
            | ${pkgs.jq}/bin/jq -r '.[] | .object.url' \
            | grep -i 'figma\.com' || true)

          if [ -z "$LINKS" ]; then
            echo "No Figma links found on $KEY_UPPER."
            exit 0
          fi

          echo "Figma links on $KEY_UPPER:"
          printf '%s\n' "$LINKS"
          echo ""

          DEST="$PWD/jira-attachments/$KEY_UPPER/figma"
          mkdir -p "$DEST"

          printf '%s\n' "$LINKS" | sort -u | while IFS= read -r url; do
            FILE_KEY=$(printf '%s' "$url" | ${pkgs.gnused}/bin/sed -nE 's#.*figma\.com/(file|design)/([^/?]+).*#\2#p')
            NODE_ID_DASH=$(printf '%s' "$url" | ${pkgs.gnused}/bin/sed -nE 's/.*[?&]node-id=([^&]+).*/\1/p')

            if [ -z "$FILE_KEY" ] || [ -z "$NODE_ID_DASH" ]; then
              echo "Skipping unparseable Figma URL: $url"
              continue
            fi

            NODE_ID=$(printf '%s' "$NODE_ID_DASH" | ${pkgs.gnused}/bin/sed -E 's/-/:/')
            SLUG=$(printf '%s' "$NODE_ID" | tr ':' '-')

            echo "Fetching node $NODE_ID from file $FILE_KEY ..."

            ${pkgs.curl}/bin/curl -s -H "X-Figma-Token: $FIGMA_API_TOKEN" \
              "https://api.figma.com/v1/files/$FILE_KEY/nodes?ids=$NODE_ID" \
              -o "$DEST/$SLUG.json"

            IMAGE_URL=$(${pkgs.curl}/bin/curl -s -H "X-Figma-Token: $FIGMA_API_TOKEN" \
              "https://api.figma.com/v1/images/$FILE_KEY?ids=$NODE_ID&format=png&scale=2" \
              | ${pkgs.jq}/bin/jq -r --arg id "$NODE_ID" '.images[$id] // empty')

            if [ -n "$IMAGE_URL" ]; then
              ${pkgs.curl}/bin/curl -s -L "$IMAGE_URL" -o "$DEST/$SLUG.png"
            else
              echo "No rendered image returned for node $NODE_ID (check token scope/permissions)."
            fi
          done

          echo ""
          echo "Saved Figma assets:"
          find "$DEST" -type f
        '';

        jira-work = pkgs.writeShellScriptBin "jira-work" ''
          set -eu

          KEY="''${1:?Usage: jira-work <TICKET-KEY>}"
          KEY_UPPER=$(printf '%s' "$KEY" | tr '[:lower:]' '[:upper:]')
          KEY_LOWER=$(printf '%s' "$KEY" | tr '[:upper:]' '[:lower:]')

          : "''${JIRA_API_TOKEN:=$(${pkgs.pass}/bin/pass show eae.atlassian.com/jira-token)}"
          : "''${JIRA_LOGIN_EMAIL:=$(${pkgs.pass}/bin/pass show eae.atlassian.com/login-email)}"
          export JIRA_API_TOKEN

          TICKET=$(${pkgs.jira-cli-go}/bin/jira issue view "$KEY_UPPER" --plain --comments 0)

          # Ticket content (e.g. "Acceptance Criteria") often lives in custom
          # fields rather than the standard description, so append every
          # other populated rich-text custom field to the agent's prompt.
          EXTRA_FIELDS=$(${pkgs.curl}/bin/curl -s -u "$JIRA_LOGIN_EMAIL:$JIRA_API_TOKEN" \
            "https://gfw.atlassian.net/rest/api/3/issue/$KEY_UPPER?fields=*all&expand=names" \
            | ${pkgs.jq}/bin/jq -r '
                .names as $names
                | .fields
                | to_entries[]
                | select(.key | startswith("customfield_"))
                | select(.value != null and (.value | type) == "object" and .value.type == "doc")
                | ($names[.key] // .key) as $label
                | ([.value | .. | .text? // empty] | join(" ")) as $text
                | select($text != "")
                | "\($label): \($text)"
              ')

          if [ -n "$EXTRA_FIELDS" ]; then
            TICKET="$TICKET

$EXTRA_FIELDS"
          fi

          exec ${workmux.packages.${system}.default}/bin/workmux add "$KEY_LOWER" \
            --prompt "Implement Jira ticket $KEY_UPPER: $TICKET"
        '';

        run-worktree = pkgs.writeShellScriptBin "run-worktree" ''
          set -eu

          # Worktree mode: the dev-server and a dedicated Paver instance run
          # here, each on their own unix socket (named after the worktree).
          # Postgres, PostgREST and Departer remain shared with the main
          # checkout via their fixed /tmp sockets. The main dev-server routes
          # http://<name>.eae.localhost to this instance.
          if [ ! -f .worktree ]; then
            echo "Error: no .worktree marker found."
            echo "This is the main checkout — use 'run' instead."
            echo "(Worktrees are created with 'workmux add <name>'.)"
            exit 1
          fi

          NAME=$(cat .worktree)
          export DEV_SOCKET="/tmp/eae-dev-''${NAME}.sock"
          export PAVER_SOCKET="/tmp/paver-server-''${NAME}.sock"
          PIDFILE="/tmp/eae-dev-''${NAME}.pid"

          rm -f "$DEV_SOCKET"

          # Killing this pid runs the TERM trap below — it is how the agent
          # restarts the dev server now that no pane runs it.
          echo $$ > "$PIDFILE"

          # Start Paver first: its first-launch GDAL dylib validation on macOS
          # can take a minute or more, so let it warm up while the dev server
          # boots.
          echo "Starting worktree Paver: $NAME"
          { ${run-paver}/bin/run-paver 2>&1 1>&3 | sed 's/.*/\x1b[31mPAVER: &\x1b[0m/' >&2; } 3>&1 | sed 's/.*/\x1b[36mPAVER: &\x1b[0m/' &
          PAVER_PID=$!

          echo "Starting worktree dev server: $NAME"
          echo "  Dev socket:   $DEV_SOCKET"
          echo "  Paver socket: $PAVER_SOCKET"
          echo "  URL:          http://''${NAME}.eae.localhost"

          node "$PWD/dev-server.js" &
          DEV_SERVER_PID=$!

          cleanup() {
            echo "Stopping worktree dev server and Paver..."
            for pid in "$DEV_SERVER_PID" "$PAVER_PID"; do
              if kill -0 "$pid" 2>/dev/null; then
                kill "$pid" 2>/dev/null
              fi
            done
            rm -f "$DEV_SOCKET" "$PAVER_SOCKET" "$PIDFILE"
            exit
          }

          trap cleanup INT TERM

          wait
        '';

        supabase-storage = pkgs.callPackage ./nix/supabase/storage.nix { };

        # sign-jwt.js <private-jwk> <role> [kid]: a ten-year RS256 API key.
        sign-jwt = pkgs.writeText "sign-jwt.js" ''
          const fs = require('fs');
          const crypto = require('crypto');
          const jwk = JSON.parse(fs.readFileSync(process.argv[2], 'utf8'));
          const role = process.argv[3];
          const kid = process.argv[4] || 'eae-dev';
          const key = crypto.createPrivateKey({ key: jwk, format: 'jwk' });
          const b64u = (b) => Buffer.from(b).toString('base64url');
          const now = Math.floor(Date.now() / 1000);
          const input = b64u(JSON.stringify({ alg: 'RS256', kid, typ: 'JWT' })) + '.' +
            b64u(JSON.stringify({ role, iss: 'supabase-local', iat: now, exp: now + 10 * 365 * 86400 }));
          process.stdout.write(input + '.' + b64u(crypto.sign('RSA-SHA256', Buffer.from(input), key)));
        '';

        # What Supabase Cloud provides before any user migration: roles, the
        # auth and storage schemas from their own migrations, public buckets.
        # Idempotent; <postgres-url> names a superuser.
        supabase-platform = pkgs.writeShellScriptBin "supabase-platform" ''
          set -eu
          url="''${1:?usage: supabase-platform <postgres-url>}"
          dir=$PWD
          until [ -f "$dir/database/supabase/platform.sql" ]; do
            dir=$(dirname "$dir")
            if [ "$dir" = / ]; then
              echo "supabase-platform: no database checkout at or above $PWD" >&2
              exit 1
            fi
          done
          platform="$dir/database/supabase/platform.sql"

          psql() { ${postgresql}/bin/psql "$url" -X -q -v ON_ERROR_STOP=1 "$@"; }

          psql -f "$platform"

          auth_url=$(printf '%s' "$url" | ${pkgs.gnused}/bin/sed 's#://[^@/]*@#://supabase_auth_admin@#')
          GOTRUE_DB_DRIVER=postgres \
          GOTRUE_DB_DATABASE_URL="$auth_url" \
          API_EXTERNAL_URL=http://127.0.0.1:54331 \
          GOTRUE_SITE_URL=http://eae.localhost \
          GOTRUE_URI_ALLOW_LIST=http://*.eae.localhost,https://*.eae.localhost \
          GOTRUE_JWT_SECRET=supabase-local \
            ${pkgs.gotrue-supabase}/bin/auth migrate

          storage_url=$(printf '%s' "$url" | ${pkgs.gnused}/bin/sed 's#://[^@/]*@#://supabase_storage_admin@#')
          DATABASE_URL="$storage_url" \
          AUTH_JWT_SECRET=supabase-local \
          UPLOAD_FILE_SIZE_LIMIT=1610612736 \
            ${supabase-storage}/bin/supabase-storage-migrate

          psql -c "insert into storage.buckets (id, name, public)
                   values ('wri-public-data', 'wri-public-data', true),
                          ('energyaccess-storage', 'energyaccess-storage', true),
                          ('geotiff-test', 'geotiff-test', true)
                   on conflict (id) do nothing;"
        '';

        # The shared local cluster: run-supabase's database and the legacy copy.
        localDb = {
          host = "localhost:5432";
          name = "eae_supabase";
          legacy = "eae";
        };

        # Auth's email subjects and templates in every locale, checked by
        # rendering each one; see nix/supabase/mail-templates.go.
        mail-templates = pkgs.runCommand "mail-templates" { nativeBuildInputs = [ pkgs.go ]; } ''
          export HOME=$TMPDIR GOCACHE=$TMPDIR/go-cache GOTOOLCHAIN=local
          go run ${./nix/supabase/mail-templates.go} ${./nix/supabase/mail-templates} $out
        '';

        # Compares or pushes them to a hosted project: mail-templates diff|push <ref>.
        mail-templates-cli = pkgs.writeShellApplication {
          name = "mail-templates";
          runtimeInputs = [ pkgs.curl pkgs.jq pkgs.diffutils pkgs.coreutils ];
          text = "MAIL_TEMPLATES=${mail-templates}\n" + builtins.readFile ./nix/supabase/mail-templates.sh;
        };

        # Auth (GoTrue) on :54331, Storage on :54332, PostgREST on :54333.
        run-supabase = pkgs.writeShellScriptBin "run-supabase" ''
          set -eu

          REPO="$PWD"
          DB_LOCAL="''${DB_LOCAL:-${localDb.host}}"
          DB_NAME="''${DB_NAME:-${localDb.name}}"
          DB_URL="postgresql://postgres@$DB_LOCAL/$DB_NAME"
          SUPABASE_URL="''${SUPABASE_URL:-http://eae.localhost}"
          KID=eae-dev
          AUTH_PORT=54331
          STORAGE_PORT=54332
          PGREST_PORT=54333
          MAIL_SMTP_PORT=54334
          MAIL_TEMPLATES_PORT=54335

          jq() { ${pkgs.jq}/bin/jq "$@"; }
          node() { ${pkgs.nodejs}/bin/node "$@"; }

          mkdir -p "$REPO/data/supabase/storage"

          [ -f "$REPO/ea-private.jwk" ] || cp -f ${dev-jwk-private} "$REPO/ea-private.jwk"
          [ -f "$REPO/ea.jwk" ]          || cp -f ${dev-jwk-public}  "$REPO/ea.jwk"
          [ -f "$REPO/ea-public.pem" ]   || cp -f ${dev-pubkey-pem} "$REPO/ea-public.pem"
          chmod 600 "$REPO/ea-private.jwk"

          # The shared ea.* stay kid-less (the legacy mock-auth path verifies
          # without kid); Supabase services sign and verify with kid eae-dev.
          PRIVATE_JWK=$(jq -c --arg kid "$KID" '. + {kid: $kid, use: "sig", key_ops: ["sign"]}' "$REPO/ea-private.jwk")
          # Storage signs its own signed upload/download URLs with an HMAC key;
          # it has to be in keys[] as well, or Storage cannot verify them.
          URL_SIGNING_JWK=$(node -e 'const c = require("node:crypto"); process.stdout.write(JSON.stringify({kty: "oct", k: c.randomBytes(64).toString("base64url"), alg: "HS512", kid: "storage-url-signing"}))')
          JWKS=$(jq -cn --arg kid "$KID" \
            --argjson key "$(jq -c . "$REPO/ea.jwk")" \
            --argjson signing "$URL_SIGNING_JWK" \
            '{keys: [($key + {kid: $kid, alg: "RS256"}), $signing], urlSigningKey: $signing}')

          # Kept across restarts: paver-buckets.json and served pages hold these.
          KEYS="$REPO/data/supabase/keys.env"
          if [ ! -f "$KEYS" ]; then
            {
              printf 'SUPABASE_URL=%s\n' "$SUPABASE_URL"
              printf 'SUPABASE_ANON_KEY=%s\n' "$(node ${sign-jwt} "$REPO/ea-private.jwk" anon)"
              printf 'SUPABASE_SERVICE_ROLE_KEY=%s\n' "$(node ${sign-jwt} "$REPO/ea-private.jwk" service_role)"
              printf 'SUPABASE_S3_ACCESS_KEY_ID=%s\n' "$(${pkgs.openssl}/bin/openssl rand -hex 16)"
              printf 'SUPABASE_S3_SECRET_ACCESS_KEY=%s\n' "$(${pkgs.openssl}/bin/openssl rand -hex 32)"
              printf 'SUPABASE_S3_REGION=local\n'
            } > "$KEYS"
            chmod 600 "$KEYS"
          fi
          key() { ${pkgs.gnused}/bin/sed -n "s/^$1=//p" "$KEYS"; }
          ANON_KEY=$(key SUPABASE_ANON_KEY)
          SERVICE_KEY=$(key SUPABASE_SERVICE_ROLE_KEY)
          S3_ACCESS_KEY_ID=$(key SUPABASE_S3_ACCESS_KEY_ID)
          S3_SECRET_ACCESS_KEY=$(key SUPABASE_S3_SECRET_ACCESS_KEY)

          # Paver's bucket set for this stack: every platform it writes to is a
          # public bucket here, and only "local" is disposable.
          PUBLIC_BASE="''${SUPABASE_URL%/}/storage/v1/object/public"
          ${pkgs.jq}/bin/jq -n \
            --arg key "$S3_ACCESS_KEY_ID" \
            --arg secret "$S3_SECRET_ACCESS_KEY" \
            --arg region "$(key SUPABASE_S3_REGION)" \
            --arg public "$PUBLIC_BASE" \
            '[{name: "world", provider: "supabase", bucket: "wri-public-data", directory: "EnergyAccess/paver-outputs"},
              {name: "india", provider: "supabase", bucket: "energyaccess-storage", directory: "paver-outputs"},
              {name: "local", provider: "supabase", bucket: "geotiff-test", directory: "repave", scratch: true}]
             | map(. + {endpoint: "http://127.0.0.1:54332/s3", public: $public, region: $region, key: $key, secret: $secret})' \
            > "$REPO/data/supabase/paver-buckets.json"
          chmod 600 "$REPO/data/supabase/paver-buckets.json"

          # Create, bootstrap and migrate eae_supabase when it is missing.
          DB_EXISTS=$(${postgresql}/bin/psql "postgresql://$DB_LOCAL/postgres" -X -Atc "select 1 from pg_database where datname = '$DB_NAME'")
          if [ -z "$DB_EXISTS" ]; then
            ${postgresql}/bin/psql "postgresql://$DB_LOCAL/postgres" -X -q -v ON_ERROR_STOP=1 \
              -c "do \$\$ begin if not exists (select from pg_roles where rolname = 'postgres') then create role postgres superuser login; end if; end \$\$" \
              -c "create database \"$DB_NAME\" owner postgres"
            ${supabase-platform}/bin/supabase-platform "$DB_URL"
          fi
          export DB_LOCAL DB_NAME
          ${db}/bin/db migration up

          PIDS=""
          AUTH_LOG="$REPO/data/supabase/auth.log"
          STORAGE_LOG="$REPO/data/supabase/storage.log"
          PGREST_LOG="$REPO/data/supabase/postgrest.log"
          MAIL_LOG="$REPO/data/supabase/mail.log"

          (
            export GOTRUE_DB_DRIVER=postgres
            export GOTRUE_DB_DATABASE_URL="postgresql://supabase_auth_admin@$DB_LOCAL/$DB_NAME"
            export GOTRUE_API_HOST=127.0.0.1
            export GOTRUE_API_PORT="$AUTH_PORT"
            export API_EXTERNAL_URL="$SUPABASE_URL/auth/v1"
            export GOTRUE_SITE_URL="$SUPABASE_URL"
            export GOTRUE_URI_ALLOW_LIST="http://*.eae.localhost/**,https://*.eae.localhost/**,$SUPABASE_URL/**"
            export GOTRUE_JWT_SECRET=supabase-local
            export GOTRUE_JWT_KEYS="[$PRIVATE_JWK]"
            export GOTRUE_JWT_AUD=authenticated
            export GOTRUE_JWT_DEFAULT_GROUP_NAME=authenticated
            export GOTRUE_JWT_ADMIN_ROLES=service_role
            export GOTRUE_JWT_EXP=3600
            export GOTRUE_JWT_ISSUER="$SUPABASE_URL/auth/v1"
            export GOTRUE_SMTP_HOST=127.0.0.1
            export GOTRUE_SMTP_PORT="$MAIL_SMTP_PORT"
            export GOTRUE_SMTP_ADMIN_EMAIL=dev@eae.localhost
            export GOTRUE_MAILER_URLPATHS_CONFIRMATION=/auth/v1/verify
            export GOTRUE_MAILER_URLPATHS_RECOVERY=/auth/v1/verify
            export GOTRUE_MAILER_URLPATHS_EMAIL_CHANGE=/auth/v1/verify
            export GOTRUE_MAILER_AUTOCONFIRM="''${GOTRUE_MAILER_AUTOCONFIRM:-true}"
            for email in $(jq -r 'keys[] | select(startswith("mailer_subjects_")) | ltrimstr("mailer_subjects_")' ${mail-templates}/auth.json); do
              EMAIL=$(printf %s "$email" | ${pkgs.coreutils}/bin/tr a-z A-Z)
              export "GOTRUE_MAILER_SUBJECTS_$EMAIL=$(jq -r --arg k "mailer_subjects_$email" '.[$k]' ${mail-templates}/auth.json)"
              export "GOTRUE_MAILER_TEMPLATES_$EMAIL=http://127.0.0.1:$MAIL_TEMPLATES_PORT/$email.html"
            done
            export GOTRUE_DISABLE_SIGNUP=false
            export GOTRUE_EXTERNAL_EMAIL_ENABLED=true
            export GOTRUE_EXTERNAL_PHONE_ENABLED=false
            export GOTRUE_LOG_LEVEL=info
            exec ${pkgs.gotrue-supabase}/bin/auth serve
          ) >>"$AUTH_LOG" 2>&1 &
          PIDS="$PIDS $!"

          (
            export SERVER_HOST=127.0.0.1
            export SERVER_PORT="$STORAGE_PORT"
            export DATABASE_URL="postgresql://supabase_storage_admin@$DB_LOCAL/$DB_NAME"
            export STORAGE_BACKEND=file
            export STORAGE_FILE_BACKEND_PATH="$REPO/data/supabase/storage"
            export TENANT_ID=local
            export SERVER_REGION=local
            export AUTH_JWT_SECRET=supabase-local
            export AUTH_JWT_ALGORITHM=RS256
            export JWT_JWKS="$JWKS"
            export ANON_KEY="$ANON_KEY"
            export SERVICE_KEY="$SERVICE_KEY"
            export UPLOAD_FILE_SIZE_LIMIT=1610612736
            export UPLOAD_FILE_SIZE_LIMIT_STANDARD=1610612736
            export S3_PROTOCOL_ENABLED=true
            export S3_PROTOCOL_ACCESS_KEY_ID="$S3_ACCESS_KEY_ID"
            export S3_PROTOCOL_ACCESS_KEY_SECRET="$S3_SECRET_ACCESS_KEY"
            export STORAGE_S3_REGION=local
            export OTEL_METRICS_ENABLED=false
            export PROMETHEUS_METRICS_ENABLED=false
            export LOG_LEVEL=info
            exec ${supabase-storage}/bin/supabase-storage
          ) >>"$STORAGE_LOG" 2>&1 &
          PIDS="$PIDS $!"

          (
            export PGRST_DB_URI="postgresql://authenticator@$DB_LOCAL/$DB_NAME"
            export PGRST_DB_SCHEMAS=public
            export PGRST_DB_ANON_ROLE=anon
            export PGRST_JWT_SECRET="$JWKS"
            export PGRST_JWT_ROLE_CLAIM_KEY=.role
            export PGRST_SERVER_HOST=127.0.0.1
            export PGRST_SERVER_PORT="$PGREST_PORT"
            exec ${pkgs.postgrest}/bin/postgrest
          ) >>"$PGREST_LOG" 2>&1 &
          PIDS="$PIDS $!"

          (
            exec node ${./nix/supabase/mail-sink.js} "$REPO/data/supabase/mailbox.mbox" "$MAIL_SMTP_PORT" \
              ${mail-templates}/templates "$MAIL_TEMPLATES_PORT"
          ) >>"$MAIL_LOG" 2>&1 &
          PIDS="$PIDS $!"

          tail -f "$AUTH_LOG" 2>/dev/null | sed 's/.*/\x1b[31mAUTH: &\x1b[0m/' &
          PIDS="$PIDS $!"
          tail -f "$STORAGE_LOG" 2>/dev/null | sed 's/.*/\x1b[32mSTORAGE: &\x1b[0m/' &
          PIDS="$PIDS $!"
          tail -f "$PGREST_LOG" 2>/dev/null | sed 's/.*/\x1b[33mPGREST: &\x1b[0m/' &
          PIDS="$PIDS $!"
          tail -f "$MAIL_LOG" 2>/dev/null | sed 's/.*/\x1b[35mMAIL: &\x1b[0m/' &
          PIDS="$PIDS $!"

          cleanup() {
            echo ""
            echo "Stopping Supabase services..."
            for pid in $PIDS; do
              kill "$pid" 2>/dev/null || true
            done
            wait 2>/dev/null || true
            exit
          }
          trap cleanup INT TERM

          echo "Supabase stack:"
          echo "  Auth:      http://127.0.0.1:$AUTH_PORT"
          echo "  Storage:   http://127.0.0.1:$STORAGE_PORT"
          echo "  PostgREST: http://127.0.0.1:$PGREST_PORT"
          echo "  Mailbox:   $REPO/data/supabase/mailbox.mbox"
          echo "  keys:      $REPO/data/supabase/keys.env"
          echo "Press Ctrl+C to stop."
          wait
        '';

        # Replaces eae_supabase's public data with the legacy eae database's,
        # consolidates case-variant duplicate users, and gives every
        # public.users row an Auth account: same id and email, password
        # eae-local-dev, app_metadata.role from public.users.role.
        # ssh comes from the caller's PATH: the sandbox's is a gate shim.
        # pg_dump must be at least production's major version.
        supabase-load = pkgs.writeShellApplication {
          name = "supabase-load";
          runtimeInputs = [ pkgs.postgresql_18 pkgs.jq pkgs.curl pkgs.coreutils pkgs.gawk pkgs.gnused pkgs.diffutils pkgs.gnugrep ];
          text = builtins.readFile ./nix/supabase/load.sh;
        };

        # paver is the checkout's build: a submodule is not in the flake's source.
        supabase-repave = pkgs.writeShellApplication {
          name = "supabase-repave";
          runtimeInputs = [ pkgs.postgresql_18 pkgs.jq pkgs.curl pkgs.coreutils pkgs.findutils pkgs.gawk pkgs.gdal ];
          text = builtins.readFile ./nix/supabase/repave.sh;
        };

        # Reruns the routine a dataset publishes with until its output
        # reproduces the published file: paver is the checkout's build.
        supabase-params = pkgs.writeShellApplication {
          name = "supabase-params";
          runtimeInputs = [ pkgs.postgresql_18 pkgs.jq pkgs.curl pkgs.coreutils pkgs.findutils pkgs.gawk pkgs.gdal ];
          text = builtins.readFile ./nix/supabase/params.sh;
        };

        # Every value migrate-infra and its steps run with, per target; the
        # environment overrides any of them for one run. Lists become
        # comma-separated, attribute sets <key>=<value>,… (see migrate-infra.sh
        # for the variables).
        migrate-targets =
          let
            india = "7d10f6b0-32b1-4803-b202-4c4325cc4d83";
            env = builtins.mapAttrs (_: v:
              if builtins.isList v then builtins.concatStringsSep "," v
              else if builtins.isAttrs v then builtins.concatStringsSep "," (pkgs.lib.mapAttrsToList (k: x: "${k}=${x}") v)
              else if builtins.isBool v then (if v then "1" else "")
              else toString v);
          in
          pkgs.writeText "migrate-targets.json" (builtins.toJSON (builtins.mapAttrs (_: env) {
            defaults = {
              SOURCE_NAME = "production";
              SOURCE_SSH = "eae-prod";
              SOURCE_TUNNEL_PORT = 15450;
              MIGRATE_DIR_ROOT = "data/repave";
              MIGRATE_PAVER = "paver/paver";
              MIGRATE_CONFIRM = false;
              PARAMS_JOBS = 2;
              REPAVE_BUCKET = "paver-outputs";
              REPAVE_BUCKETS_FILE = "paver/paver-buckets.json";
              REPAVE_COUNTRY_BUCKETS = { };
              REPAVE_EXTERNAL_BUCKETS = [ ];
              REPAVE_SKIP_COUNTRIES = [ ];
              REPAVE_FORCE = false;
              REPAVE_JOBS = 4;
              REPAVE_LINK_HOSTS = "amazonaws\\.com";
              # What the tool (STORAGE_URL) and the website (WEBSITE_S3BUCKET)
              # load by path rather than through a dataset.
              REPAVE_ASSETS = [
                "https://wri-public-data.s3.amazonaws.com/EnergyAccess/presets.csv"
                "https://wri-public-data.s3.amazonaws.com/EnergyAccess/website/"
                "https://wri-public-data.s3.amazonaws.com/EnergyAccess/Documents/EAE 2 pager [Revised].pdf"
                "https://wri-public-data.s3.amazonaws.com/EnergyAccess/TZA/FINAL PURE INVESTMENT PROSPECTUS FOR TANZANIA 24112025.pdf"
              ];

              # Above the most rows any list in tool or admin asks for.
              CONFIG_API_MAX_ROWS = 10000;
              # Rasters far exceed Storage's 50MB default; 1.5GB leaves room
              # above the largest file the migration copies (967MB).
              CONFIG_STORAGE_MAX_FILE_SIZE = 1610612736;
              CONFIG_API_SCHEMAS = [ "public" "graphql_public" ];
              # A 6.3GB upload that was never paved: leave it at its source
              # instead of downloading it on every originals run.
              REPAVE_SKIP_URLS = [
                "https://wri-public-data.s3.amazonaws.com/EnergyAccess/NGA/HREA+Nigeria/NGA_HREA_Consumption.tif"
              ];
              CONFIG_SITE_URL = "";
              CONFIG_REDIRECT_URLS = [ ];
            };

            # The stack run-supabase serves, loaded from the local legacy copy.
            local = {
              TARGET_KEYS_FILE = "data/supabase/keys.env";
              TARGET_DB_URL = "postgresql://postgres@${localDb.host}/${localDb.name}";
              SOURCE_DB_URL = "postgresql://postgres@${localDb.host}/${localDb.legacy}";
              SOURCE_NAME = "the local ${localDb.legacy}";
              LOAD_PASSWORD = "eae-local-dev";
              LOAD_FIXUP_SQL = "database/scripts/geotiff-endpoints-local.sql";
            };

            # India's files stay where production keeps them.
            staging = {
              TARGET_PROJECT = "texrrclsprnkdcpgyxlm";
              TARGET_POOLER = "aws-0-eu-west-1.pooler.supabase.com";
              REPAVE_SKIP_COUNTRIES = [ india ];
              # Recovery links name the page that asked for them; every
              # per-ticket deploy on the test server is accepted.
              CONFIG_SITE_URL = "https://test.energyaccessexplorer.org";
              CONFIG_REDIRECT_URLS = [
                "https://test.energyaccessexplorer.org/**"
                "http://localhost:8099/**"
                "http://localhost:3000/**"
                "http://eae.localhost/**"
              ];
            };

            # India's files stay in India: its bucket is the AWS one in
            # REPAVE_BUCKETS_FILE, never a Supabase bucket.
            production = {
              TARGET_PROJECT = "fjuzeptiewrqfxunivnu";
              TARGET_POOLER = "aws-0-eu-central-1.pooler.supabase.com";
              MIGRATE_CONFIRM = true;
              REPAVE_COUNTRY_BUCKETS = { ${india} = "india"; };
              REPAVE_EXTERNAL_BUCKETS = [ "india" ];
              CONFIG_SITE_URL = "https://www.energyaccessexplorer.org";
              CONFIG_REDIRECT_URLS = [ "https://www.energyaccessexplorer.org/**" ];
              CONFIG_SMTP_HOST = "smtp.resend.com";
              CONFIG_SMTP_PORT = 465;
              CONFIG_SMTP_ADMIN_EMAIL = "no-reply@energyaccessexplorer.org";
              CONFIG_SMTP_SENDER_NAME = "Energy Access Explorer";
            };
          }));

        supabase-config = pkgs.writeShellApplication {
          name = "supabase-config";
          runtimeInputs = [ pkgs.jq pkgs.curl pkgs.coreutils ];
          text = builtins.readFile ./nix/supabase/config.sh;
        };

        supabase-api-docs = pkgs.writeShellApplication {
          name = "supabase-api-docs";
          runtimeInputs = [ pkgs.jq pkgs.curl pkgs.coreutils pkgs.diffutils pkgs.gnugrep ];
          text = builtins.readFile ./nix/supabase/api-docs.sh;
        };

        migrate-infra = pkgs.writeShellApplication {
          name = "migrate-infra";
          runtimeInputs = [ supabase-api-docs supabase-config supabase-load supabase-params supabase-repave pkgs.postgresql_18 pkgs.coreutils pkgs.findutils pkgs.gnused pkgs.jq ];
          text = ''
            export MIGRATE_TARGETS=''${MIGRATE_TARGETS:-${migrate-targets}}
          '' + builtins.readFile ./nix/supabase/migrate-infra.sh;
        };

        web = import ./shared/web/nix/default.nix { inherit pkgs; };

        deploy = import ./deploy/nix/default.nix {
          inherit pkgs;
          web-assets = web.packages.web-assets;
        };

      in
      {
        # Run without entering the devShell (avoids the shellHook's npm
        # install racing the COW copy): `nix run .#worktree-setup`
        apps.worktree-setup = {
          type = "app";
          program = "${worktree-setup}/bin/worktree-setup";
        };

        apps.worktree-teardown = {
          type = "app";
          program = "${worktree-teardown}/bin/worktree-teardown";
        };

        apps.supabase-platform = {
          type = "app";
          program = "${supabase-platform}/bin/supabase-platform";
        };

        apps.run-supabase = {
          type = "app";
          program = "${run-supabase}/bin/run-supabase";
        };

        apps.mail-templates = {
          type = "app";
          program = "${mail-templates-cli}/bin/mail-templates";
        };

        apps.migrate-infra = {
          type = "app";
          program = "${migrate-infra}/bin/migrate-infra";
        };

        apps.deploy = {
          type = "app";
          program = "${deploy.packages.eae-deploy}/bin/eae-deploy";
        };

        packages = {
          # The service launchers are packaged as well as put on the devShell's
          # PATH: the devShell pulls the whole toolchain (and its LibreOffice
          # download), which a restart of one service should not need.
          inherit supabase-storage supabase-platform run-supabase migrate-infra migrate-targets run-paver run-worktree supabase-params mail-templates mail-templates-cli;
        } // web.packages // deploy.packages;

        checks = web.checks // deploy.checks;

        devShells.default = pkgs.mkShell {
          SANDBOX_ALLOW_SOCKETS = "/tmp/eae-postgres/.s.PGSQL.5432";

          buildInputs = with pkgs; [
            go
            bmake
            curl
            rsync
            postgresql
            postgrest
            nodejs
            eslint
            jq
            patch
            gnused
            diffutils
            zsh
            pkg-config
            gdal
            typescript
            zip
            jira-cli-go
            pandoc
            mermaid-cli
            supabase-cli
            run
            run-postgres
            run-postgrest
            run-dev-server
            run-paver
            run-departer
            run-worktree
            worktree-setup
            worktree-teardown
            # NOTE: the real `workmux` is deliberately NOT in the devShell.
            # The sandbox prepends devShell entries to PATH, so a workmux here
            # would shadow the workmux-bridge shim (nix/sandbox/workmux-ctl.nix
            # in ~/nix) and hand sandboxed agents the real CLI — which cannot
            # reach tmux, and must not: tmux access is a host-shell escape.
            # Inside the sandbox `workmux` is the bridge shim; on the host it is
            # the home-manager-installed binary (`workmux` in home/darwin.nix),
            # and `jira-work` below still runs it straight from the flake input.
            jira-list
            jira-view
            jira-figma
            jira-work
            stop
            database
            prod-database
            prod-pull
            db
            supabase-platform
            run-supabase
            migrate-infra
            mail-templates-cli
            gotrue-supabase
            update-submodules
            push-submodules
            soffice
            supabase-pull
            build-infra-html
          ];

          shellHook = ''
            export SHELL=${pkgs.zsh}/bin/zsh
            export PGDATA=$PWD/data/postgres
            export PGHOST=/tmp/eae-postgres
            export PGDATABASE=eae
            export EAE_WEB_SRC=$PWD/shared/web
            
            # Ensure pgjwt extension is available
            export LD_LIBRARY_PATH="${postgresql}/lib:$LD_LIBRARY_PATH"
            export PGLIB="${postgresql}/lib"
            export PG_CONFIG="${postgresql}/bin/pg_config"

            # Dev-only JWT keypair (see dev-jwk-* above), rewritten every shell
            # entry so admin, PostgREST, Paver and Departer can never drift out
            # of sync with each other.
            cp -f ${dev-jwk-private} ea-private.jwk && chmod 600 ea-private.jwk
            cp -f ${dev-jwk-public} ea.jwk && chmod 644 ea.jwk
            cp -f ${dev-pubkey-pem} ea-public.pem && chmod 644 ea-public.pem

            # The apps' builds require these; CI supplies its project's values.
            export SUPABASE_URL="''${SUPABASE_URL:-http://eae.localhost}"
            export SUPABASE_ANON_KEY="''${SUPABASE_ANON_KEY:-$(node ${sign-jwt} ea-private.jwk anon)}"

            # Install root dev server dependencies if needed
            if [ ! -d "node_modules" ]; then
              echo "Installing dev server dependencies..."
              npm install 2>&1 | sed 's/.*/\x1b[36m&\x1b[0m/'
            fi

            # Install tool dependencies if needed
            if [ ! -d "tool/node_modules" ]; then
              echo "Installing tool dependencies..."
              cd tool && npm install && cd .. 2>&1 | sed 's/.*/\x1b[36m&\x1b[0m/'
            fi

            # Install admin dependencies if needed
            if [ ! -d "admin/node_modules" ]; then
              echo "Installing admin dependencies..."
              cd admin && npm install && cd .. 2>&1 | sed 's/.*/\x1b[36m&\x1b[0m/'
            fi
            
            echo "Development environment loaded"
            echo "Go version: $(go version)"
            echo "bmake available: $(which bmake)"
            echo "PostgreSQL with pgjwt extension available"
            echo "PostgreSQL data dir: $PGDATA"
            echo ""
            echo "Available commands:"
            echo "  run             - Start all services (PostgreSQL + PostgREST + dev server)"
            echo "  run-postgres    - Start PostgreSQL service only"
            echo "  run-postgrest   - Start PostgREST service only"
            echo "  run-dev-server  - Start development server only"
            echo "  run-paver       - Start Paver service only"
            echo "  run-departer    - Start Departer service only"
            echo "  run-worktree    - Start dev server for a workmux worktree (unix socket)"
            echo "  stop            - Stop all services"
            echo "  database        - Open database shell (psql)"
            echo "  prod-database   - Open production database shell via eae-prod (SSH)"
            echo "  update-submodules - Fetch and fast-forward every submodule to its upstream (origin/main for most)"
            echo "  push-submodules - Push every submodule's current branch to origin (git push -u origin HEAD)"
            echo "  workmux add <n> - Create a worktree + tmux window for parallel agents"
            echo "  jira-list       - List EAE tickets assigned to you"
            echo "  jira-view <KEY> - View a ticket and download its attachments to jira-attachments/<KEY>"
            echo "  jira-figma <KEY> - Download Figma design renders/metadata linked on a ticket"
            echo "  jira-work <KEY> - Pull a Jira ticket and hand it to workmux as an agent prompt"
            
            # Launch zsh if not already in the Nix zsh environment and in interactive mode
            if [ -z "$NIX_ZSH_LAUNCHED" ] && [ -t 0 ] && [[ $- == *i* ]]; then
              export NIX_ZSH_LAUNCHED=1
              exec ${pkgs.zsh}/bin/zsh
            fi
          '';
        };
      });
}
