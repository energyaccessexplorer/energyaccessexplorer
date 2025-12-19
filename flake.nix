{
  description = "Development environment for EAE website";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    flake-utils.url = "github:numtide/flake-utils";
  };

  outputs = { self, nixpkgs, flake-utils }:
    flake-utils.lib.eachDefaultSystem (system:
      let
        pkgs = nixpkgs.legacyPackages.${system};
      in
      let
        postgresql = pkgs.postgresql_17.withPackages (ps: [
          ps.pgjwt
        ]);

        run-postgres = pkgs.writeShellScriptBin "run-postgres" ''
          echo "Starting PostgreSQL..."
          
          # Set up PostgreSQL environment variables
          export PGDATA=$PWD/data/postgres
          export PGHOST=$PWD/data/postgres
          export PGDATABASE=eae
          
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
            
            # echo "Creating database roles..."
            # ${postgresql}/bin/psql \
            #   --host="$PGHOST" \
            #   -d eae \
            #   -c "DO \$\$ BEGIN IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'guest') THEN CREATE ROLE guest; END IF; END \$\$;"
            
            # ${postgresql}/bin/psql \
            #   --host="$PGHOST" \
            #   -d eae \
            #   -c "DO \$\$ BEGIN IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'admin') THEN CREATE ROLE admin; END IF; END \$\$;"
            
            echo "Installing pgjwt extension..."
            ${postgresql}/bin/psql \
              --host="$PGHOST" \
              -d eae \
              -c "CREATE EXTENSION IF NOT EXISTS pgjwt CASCADE;"
            
            # Run schema build if schema file exists and no tables exist yet
            if [ -f "./database/tmp/schema-join-2025-10-13--22:29:28.sql" ]; then
              TABLE_COUNT=$(${postgresql}/bin/psql \
                --host="$PGHOST" \
                -d eae \
                -tAc "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = 'public';")
              
              if [ "$TABLE_COUNT" = "0" ]; then
                echo "Loading schema from ./database/tmp/schema-join-2025-10-13--22:29:28.sql"
                cd database && \
                ${pkgs.bmake}/bin/bmake build schema=./tmp/schema-join-2025-10-13--22:29:28.sql && \
                cd ..
              else
                echo "Schema already loaded (found $TABLE_COUNT tables)"
              fi
            else
              echo "Schema file not found, skipping schema load"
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

          cd /Users/maca/Code/eae

          # Start custom dev server with live reload
          node dev-server.js &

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

        run = pkgs.writeShellScriptBin "run" ''
          echo "Starting all services..."
          
          # Initialize service PIDs
          PIDS=""
          
          # Start PostgreSQL in background
          echo "Starting PostgreSQL service..."
          { run-postgres 2>&1 1>&3 | sed 's/.*/\x1b[31mPOSTGRES: &\x1b[0m/' >&2; } 3>&1 | sed 's/.*/\x1b[34mPOSTGRES: &\x1b[0m/' &
          POSTGRES_PID=$!
          PIDS="$PIDS $POSTGRES_PID"
          
          # Give PostgreSQL time to start
          sleep 5
          
          # Start PostgREST in background
          echo "Starting PostgREST service..."
          { run-postgrest 2>&1 1>&3 | sed 's/.*/\x1b[31mPGREST: &\x1b[0m/' >&2; } 3>&1 | sed 's/.*/\x1b[33mPGREST: &\x1b[0m/' &
          POSTGREST_PID=$!
          PIDS="$PIDS $POSTGREST_PID"
          sleep 2
          
          # Start development server in background (handles file watching and building)
          echo "Starting development server service..."
          { run-dev-server 2>&1 1>&3 | sed 's/.*/\x1b[31mDEV-SERVER: &\x1b[0m/' >&2; } 3>&1 | sed 's/.*/\x1b[35mDEV-SERVER: &\x1b[0m/' &
          DEV_SERVER_PID=$!
          PIDS="$PIDS $DEV_SERVER_PID"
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
          
          echo ""
          echo "All services started successfully!"
          echo "- PostgreSQL: Database server running"
          echo "- PostgREST: API server running"
          echo "- Dev Server: http://eae.localhost:80"
          echo "  * Live CSS reload enabled"
          echo "  * Auto-rebuild on file changes (tool/src, tool/stylesheets, tool/views, admin/src)"
          echo "  * Routes: / → website, /tool/ → tool, /admin/ → admin, /api/ → PostgREST"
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

          echo "All services stopped"
        '';

        database = pkgs.writeShellScriptBin "database" ''
          export PGDATA=$PWD/data/postgres
          export PGHOST=$PWD/data/postgres
          export PGDATABASE=eae
          
          echo "Connecting to database: eae"
          exec ${postgresql}/bin/psql --host="$PGHOST" -d eae
        '';
      in
      {
        devShells.default = pkgs.mkShell {
          buildInputs = with pkgs; [
            go
            bmake
            curl
            postgresql
            postgrest
            nodejs
            eslint
            jq
            patch
            gnused
            diffutils
            zsh
            run
            run-postgres
            run-postgrest
            run-dev-server
            stop
            database
          ];

          shellHook = ''
            export SHELL=${pkgs.zsh}/bin/zsh
            export PGDATA=$PWD/data/postgres
            export PGHOST=$PWD/data/postgres
            export PGDATABASE=eae
            
            # Ensure pgjwt extension is available
            export LD_LIBRARY_PATH="${postgresql}/lib:$LD_LIBRARY_PATH"
            export PGLIB="${postgresql}/lib"
            export PG_CONFIG="${postgresql}/bin/pg_config"
            
            # Install root dev server dependencies if needed
            if [ ! -d "node_modules" ]; then
              echo "Installing dev server dependencies..."
              npm install http-proxy chokidar 2>&1 | sed 's/.*/\x1b[36m&\x1b[0m/'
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
            echo "  stop            - Stop all services"
            echo "  database        - Open database shell (psql)"
            
            # Launch zsh if not already in the Nix zsh environment and in interactive mode
            if [ -z "$NIX_ZSH_LAUNCHED" ] && [ -t 0 ]; then
              export NIX_ZSH_LAUNCHED=1
              exec ${pkgs.zsh}/bin/zsh
            fi
          '';
        };
      });
}
