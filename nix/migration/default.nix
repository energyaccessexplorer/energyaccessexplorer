# Temporary infrastructure migration, file repaving and provisioning commands.
{ pkgs, local, supabase-project, eae-deploy }:

let
  # Fails unless a database has exactly the committed migrations; the load
  # and every step after it run it before writing.
  supabase-schema-guard = pkgs.writeShellApplication {
    name = "supabase-schema-guard";
    runtimeInputs = [ pkgs.postgresql_18 pkgs.coreutils pkgs.findutils pkgs.gnused pkgs.gnugrep ];
    text = builtins.readFile ../../database/scripts/schema-guard.sh;
  };

  # Incrementally syncs a legacy database, consolidates case-variant users,
  # protects target edits and repoints, and maintains matching Auth accounts.
  # ssh comes from the caller's PATH: the sandbox's is a gate shim.
  # pg_dump must be at least production's major version.
  supabase-load = pkgs.writeShellApplication {
    name = "supabase-load";
    runtimeInputs = [ pkgs.postgresql_18 pkgs.jq pkgs.curl pkgs.coreutils pkgs.gawk pkgs.gnused pkgs.diffutils pkgs.gnugrep supabase-schema-guard ];
    text = builtins.readFile ../supabase/load.sh;
  };

  # Runs the paver invocations on a temporary Fly Machine when MIGRATE_RUNNER=fly.
  migrate-fly = pkgs.writeShellApplication {
    name = "migrate-fly";
    runtimeInputs = [ pkgs.flyctl pkgs.jq pkgs.curl pkgs.coreutils pkgs.findutils pkgs.gawk pkgs.gnused pkgs.gnugrep ];
    text = builtins.readFile ../supabase/fly.sh;
  };

  # migrate-data passes the paver it built as MIGRATE_PAVER.
  supabase-repave = pkgs.writeShellApplication {
    name = "supabase-repave";
    runtimeInputs = [ migrate-fly pkgs.postgresql_18 pkgs.jq pkgs.curl pkgs.coreutils pkgs.findutils pkgs.gawk pkgs.gdal ];
    text = builtins.readFile ../supabase/repave.sh;
  };

  # Reruns each dataset's routine until its output reproduces the published file.
  supabase-params = pkgs.writeShellApplication {
    name = "supabase-params";
    runtimeInputs = [ migrate-fly pkgs.postgresql_18 pkgs.jq pkgs.curl pkgs.coreutils pkgs.findutils pkgs.gawk pkgs.gdal ];
    text = builtins.readFile ../supabase/params.sh;
  };

  # Per-target values; environment variables override them for one run. What an
  # environment file decides -- its paver buckets and the external buckets kept
  # -- migrate-data asks deploy/env-query.sh at run time, the file being a
  # deployment input the flake cannot read.
  migrate-targets =
    let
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
        # Empty builds the flake's paver binary; local or fly.
        MIGRATE_PAVER = "";
        MIGRATE_RUNNER = "local";
        MIGRATE_CONFIRM = false;
        PARAMS_JOBS = 2;
        REPAVE_FLY_APP = "";
        REPAVE_FLY_ORG = "";
        REPAVE_FLY_REGION = "";
        REPAVE_FLY_WORKERS_APP = "";
        REPAVE_FLY_VM_SIZE = "performance-4x";
        REPAVE_FLY_MEMORY = "8192";
        REPAVE_FLY_BUCKET = "repave";
        REPAVE_BUCKET = "paver-outputs";
        REPAVE_SKIP_COUNTRIES = [ ];
        REPAVE_FORCE = false;
        # Crop-rasters with confirmed parameters are rebuilt with the current
        # paver; every other raster is re-encoded, which keeps every cell.
        REPAVE_REBUILD = true;
        REPAVE_JOBS = 4;
        REPAVE_LINK_HOSTS = "amazonaws\\.com";
        REPAVE_ASSETS = [
          "https://wri-public-data.s3.amazonaws.com/EnergyAccess/presets.csv"
          "https://wri-public-data.s3.amazonaws.com/EnergyAccess/website/"
          "https://wri-public-data.s3.amazonaws.com/EnergyAccess/Documents/EAE 2 pager [Revised].pdf"
          "https://wri-public-data.s3.amazonaws.com/EnergyAccess/TZA/FINAL PURE INVESTMENT PROSPECTUS FOR TANZANIA 24112025.pdf"
        ];

        # This 6.3GB upload was never paved; leave it at its source.
        REPAVE_SKIP_URLS = [
          "https://wri-public-data.s3.amazonaws.com/EnergyAccess/NGA/HREA+Nigeria/NGA_HREA_Consumption.tif"
        ];
      };

      local = {
        TARGET_KEYS_FILE = "data/supabase/keys.env";
        TARGET_DB_URL = "postgresql://postgres@${local.localDb.host}/${local.localDb.name}";
      };

      # Staging preserves the files production keeps outside Supabase.
      staging = {
        TARGET_ENVIRONMENT = "environments/staging.json";
        REPAVE_KEEP_PREFIXES_FROM = "production";
      };

      # Paver work runs on Fly; two jobs at once fit the repave Machine's
      # memory where eight concurrent crop-rasters ran it out.
      production = {
        TARGET_ENVIRONMENT = "environments/production.json";
        MIGRATE_CONFIRM = true;
        MIGRATE_RUNNER = "fly";
        REPAVE_JOBS = 2;
      };
    }));

  migrate-data = pkgs.writeShellApplication {
    name = "migrate-data";
    runtimeInputs = [ supabase-project supabase-load supabase-params supabase-repave supabase-schema-guard migrate-fly pkgs.postgresql_18 pkgs.coreutils pkgs.findutils pkgs.gnused pkgs.jq ];
    text = ''
      export MIGRATE_TARGETS=''${MIGRATE_TARGETS:-${migrate-targets}}
    '' + builtins.readFile ../supabase/migrate-data.sh;
  };

  # pass comes from the caller's PATH: it is their store and keyring.
  provision = pkgs.writeShellApplication {
    name = "provision";
    runtimeInputs = [ eae-deploy migrate-data pkgs.jq pkgs.openssh pkgs.coreutils ];
    text = ''
      export MIGRATE_TARGETS=''${MIGRATE_TARGETS:-${migrate-targets}}
    '' + builtins.readFile ./provision.sh;
  };

  # The one command for the migration cutover: migrate-data refresh with the
  # secrets read from pass, and the repave report afterwards.
  refresh = pkgs.writeShellApplication {
    name = "refresh";
    runtimeInputs = [ migrate-data pkgs.python3 pkgs.curl pkgs.jq pkgs.git pkgs.coreutils pkgs.findutils ];
    text = ''
      export MIGRATE_TARGETS=''${MIGRATE_TARGETS:-${migrate-targets}}
      export EAE_REPAVE_REPORT=${../supabase/repave-report.py}
    '' + builtins.readFile ./refresh.sh;
  };
in
{
  packages = { inherit migrate-data migrate-fly migrate-targets supabase-params provision refresh supabase-schema-guard; };
  shell = [ migrate-data refresh ];
}
