# PostgreSQL, Auth, Storage and PostgREST for the local Supabase stack.
{ pkgs, keys, project, mail }:

let
  postgresql = pkgs.postgresql_17;

  run-postgres = pkgs.writeShellApplication {
    name = "run-postgres";
    runtimeInputs = [ postgresql pkgs.coreutils pkgs.gnugrep ];
    text = builtins.readFile ./run-postgres.sh;
  };

  database = pkgs.writeShellScriptBin "database" ''
    export PGDATA=$PWD/data/postgres
    export PGHOST=/tmp/eae-postgres
    export PGDATABASE=eae_supabase

    echo "Connecting to database: eae_supabase"
    exec ${postgresql}/bin/psql --host="$PGHOST"
  '';

  supabase-storage = pkgs.callPackage ./storage.nix { };

  supabase-platform = pkgs.writeShellApplication {
    name = "supabase-platform";
    runtimeInputs = [ postgresql pkgs.gnused pkgs.gotrue-supabase supabase-storage ];
    text = builtins.readFile ./platform.sh;
  };

  # The cluster is shared with run; run-supabase creates eae_supabase itself.
  localDb = {
    host = "localhost:5432";
    name = "eae_supabase";
  };

  # Auth (GoTrue) on :54331, Storage on :54332, PostgREST on :54333.
  run-supabase = pkgs.writeShellApplication {
    name = "run-supabase";
    excludeShellChecks = [ "SC2018" "SC2019" ];
    runtimeInputs = [
      pkgs.coreutils
      pkgs.gnused
      pkgs.jq
      pkgs.nodejs
      pkgs.openssl
      pkgs.postgrest
      pkgs.gotrue-supabase
      postgresql
      supabase-storage
      supabase-platform
      project.db
    ];
    text = ''
      DB_LOCAL_DEFAULT=${localDb.host}
      DB_NAME_DEFAULT=${localDb.name}
      DEV_JWK_PRIVATE=${keys.devJwkPrivate}
      DEV_JWK_PUBLIC=${keys.devJwkPublic}
      DEV_PUBKEY_PEM=${keys.devPubkeyPem}
      MAIL_TEMPLATES=${mail.packages.mail-templates}
      MAIL_SINK=${./mail-sink.js}
      SIGN_JWT=${keys.signJwt}
    '' + builtins.readFile ./run-supabase.sh;
  };
in
{
  inherit postgresql run-postgres localDb;
  packages = { inherit supabase-storage supabase-platform run-supabase; };
  shell = [ run-postgres database supabase-platform run-supabase pkgs.gotrue-supabase ];
}
