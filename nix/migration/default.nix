# Temporary infrastructure migration, file repaving and provisioning commands.
{ pkgs, local, supabase-project, eae-deploy }:

let
  # Replaces eae_supabase's public data with a legacy database's, consolidates
  # case-variant users, and creates matching Auth accounts.
  # ssh comes from the caller's PATH: the sandbox's is a gate shim.
  # pg_dump must be at least production's major version.
  supabase-load = pkgs.writeShellApplication {
    name = "supabase-load";
    runtimeInputs = [ pkgs.postgresql_18 pkgs.jq pkgs.curl pkgs.coreutils pkgs.gawk pkgs.gnused pkgs.diffutils pkgs.gnugrep ];
    text = builtins.readFile ../supabase/load.sh;
  };

  # migrate-infra passes the paver it built as MIGRATE_PAVER.
  supabase-repave = pkgs.writeShellApplication {
    name = "supabase-repave";
    runtimeInputs = [ pkgs.postgresql_18 pkgs.jq pkgs.curl pkgs.coreutils pkgs.findutils pkgs.gawk pkgs.gdal ];
    text = builtins.readFile ../supabase/repave.sh;
  };

  # Reruns each dataset's routine until its output reproduces the published file.
  supabase-params = pkgs.writeShellApplication {
    name = "supabase-params";
    runtimeInputs = [ pkgs.postgresql_18 pkgs.jq pkgs.curl pkgs.coreutils pkgs.findutils pkgs.gawk pkgs.gdal ];
    text = builtins.readFile ../supabase/params.sh;
  };

  # Per-target values; environment variables override them for one run.
  migrate-targets =
    let
      readEnvironment = name: builtins.fromJSON (builtins.readFile ../../environments/${name}.json);
      # Every host style AWS serves an external bucket's files under.
      keepPrefixes = e: builtins.concatMap (b:
        let rest = pkgs.lib.removePrefix "s3." b.provider; in [
          "https://${b.bucket}.${b.provider}/"
          "https://${b.provider}/${b.bucket}/"
        ] ++ pkgs.lib.optionals (b ? region && rest != b.provider) [
          "https://${b.bucket}.s3.${b.region}.${rest}/"
          "https://s3.${b.region}.${rest}/${b.bucket}/"
        ]) (e.workers.external_buckets or [ ]);
      fromEnvironment = name:
        let e = readEnvironment name; in {
        TARGET_ENVIRONMENT = "environments/${name}.json";
        REPAVE_COUNTRY_BUCKETS = builtins.listToAttrs (
          map (b: { name = b.geography; value = b.bucket; })
            (builtins.filter (b: b ? geography) e.workers.paver_buckets));
        REPAVE_KEEP_PREFIXES = keepPrefixes e;
      };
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
        # Empty builds the flake's paver binary.
        MIGRATE_PAVER = "";
        MIGRATE_CONFIRM = false;
        PARAMS_JOBS = 2;
        REPAVE_BUCKET = "paver-outputs";
        REPAVE_COUNTRY_BUCKETS = { };
        REPAVE_KEEP_PREFIXES = [ ];
        REPAVE_SKIP_COUNTRIES = [ ];
        REPAVE_FORCE = false;
        # Re-encoding keeps every cell; rebuilding is new paver output.
        REPAVE_REBUILD = false;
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
      staging = (fromEnvironment "staging") // {
        REPAVE_KEEP_PREFIXES = keepPrefixes (readEnvironment "production");
      };

      production = (fromEnvironment "production") // {
        MIGRATE_CONFIRM = true;
      };
    }));

  migrate-infra = pkgs.writeShellApplication {
    name = "migrate-infra";
    runtimeInputs = [ supabase-project supabase-load supabase-params supabase-repave pkgs.postgresql_18 pkgs.coreutils pkgs.findutils pkgs.gnused pkgs.jq ];
    text = ''
      export MIGRATE_TARGETS=''${MIGRATE_TARGETS:-${migrate-targets}}
    '' + builtins.readFile ../supabase/migrate-infra.sh;
  };

  # pass comes from the caller's PATH: it is their store and keyring.
  provision = pkgs.writeShellApplication {
    name = "provision";
    runtimeInputs = [ eae-deploy migrate-infra pkgs.jq pkgs.openssh pkgs.coreutils ];
    text = ''
      export MIGRATE_TARGETS=''${MIGRATE_TARGETS:-${migrate-targets}}
    '' + builtins.readFile ./provision.sh;
  };
in
{
  packages = { inherit migrate-infra migrate-targets supabase-params provision; };
  shell = [ migrate-infra ];
}
