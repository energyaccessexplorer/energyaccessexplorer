{ pkgs, common, mail-templates, mail-templates-cli, supabase-project }:

let
  inherit (pkgs) lib;

  # wrangler and its dependencies (workerd, esbuild, ...) come from the pinned
  # nixpkgs and the committed deploy/package-lock.json: the same versions on a
  # laptop and in CI. Only the lockfile and its package.json are inputs, so a
  # change to the deploy script does not rebuild this tree, which nothing else
  # can fetch.
  nodeModules = pkgs.importNpmLock.buildNodeModules {
    npmRoot = pkgs.lib.cleanSourceWith {
      src = ../.;
      filter = path: type:
        type == "directory"
        || builtins.elem (baseNameOf path) [ "package.json" "package-lock.json" ];
    };
    nodejs = pkgs.nodejs;
  };

  wrangler = pkgs.writeShellApplication {
    name = "wrangler";
    runtimeInputs = [ pkgs.nodejs ];
    text = ''
      exec node ${nodeModules}/node_modules/wrangler/bin/wrangler.js "$@"
    '';
  };

  # The script every package below runs. The wrappers differ only in their
  # PATH and the two build trees they name, so a plan and a deploy decide the
  # same tags from the same functions.
  script = ''
    API_DOCS_JQ=${../api-docs.jq}
    OFFROAD_SH=${../offroad.sh}
  '' + builtins.readFile ../deploy.sh;

  # Everything a deploy of any app reads. One entry point for a laptop, where
  # fetching the whole closure once beats choosing per app.
  eae-deploy = pkgs.writeShellApplication {
    name = "eae-deploy";
    runtimeInputs = with pkgs; [
      wrangler
      flyctl
      supabase-cli
      supabase-project
      mail-templates-cli
      bmake
      go
      nodejs
      typescript
      jq
      curl
      rsync
      gnutar
      gnused
      gnugrep
      coreutils
      git
      patch
      findutils
      diffutils
    ];
    text = ''
      COMMON=${common}
      MAIL_TEMPLATES=${mail-templates}
    '' + script;
  };

  # A job deploys one app, so it fetches that app's tools and no others: Go and
  # its compiler are not in a Cloudflare job, and the Workers npm tree is not
  # in a Supabase one. Keep in step with deploy.sh - a tool left out fails the
  # job at once rather than silently.
  core = with pkgs; [
    coreutils
    curl
    jq
  ];

  # deploy.sh only reads trees, archives them and hashes files.
  gitBin = [ pkgs.gitMinimal ];

  appInputs = with pkgs; {
    setup = [ ];
    supabase = [ supabase-cli supabase-project ] ++ gitBin ++ [ gnutar findutils gnused gnugrep diffutils ];
    auth = [ mail-templates-cli ] ++ gitBin;
    workers = [ flyctl ] ++ gitBin ++ [ gnutar gnused ];
    common = [ wrangler ] ++ gitBin ++ [ findutils diffutils ];
    login = [ wrangler ] ++ gitBin ++ [ gnutar findutils ];
    website = [ wrangler bmake go ] ++ gitBin ++ [ gnutar findutils rsync ];
    tool = [ wrangler bmake go nodejs typescript ] ++ gitBin ++ [ gnutar findutils gnused ];
    admin = [ wrangler bmake nodejs typescript go patch gnused gnugrep curl jq ] ++ gitBin ++ [ gnutar findutils rsync ];
    router = [ wrangler ] ++ gitBin;
  };

  deployApp = app: pkgs.writeShellApplication {
    name = "eae-deploy-${app}";
    runtimeInputs = core ++ appInputs.${app};
    text = lib.optionalString (app == "common") "COMMON=${common}\n"
      + lib.optionalString (app == "auth") "MAIL_TEMPLATES=${mail-templates}\n"
      + script;
  };

  feature-branch-gc = pkgs.writeShellApplication {
    name = "eae-feature-branch-gc";
    runtimeInputs = with pkgs; [ flyctl jq curl coreutils ];
    text = builtins.readFile ../feature-branch-gc.sh;
  };

  requiredEnvironmentKeys = [
    "cloudflare.account_id"
    "cloudflare.name"
    "cloudflare.workers_subdomain"
    "origin"
    "supabase.organization"
    "supabase.name"
    "supabase.region"
    "supabase.api.max_rows"
    "supabase.api.schemas"
    "supabase.storage.file_size_limit"
    "supabase.buckets"
    "auth.site_url"
    "login.world"
    "tool.env"
    "tool.deployment"
    "tool.domain"
    "tool.title"
    "tool.world"
    "tool.mapbox_token"
    "tool.mapbox_theme"
    "admin.upload"
    "admin.upload_bucket"
    "admin.upload_prefix"
    "workers.fly.org"
    "workers.fly.app"
    "workers.fly.region"
    "workers.fly.vm_size"
    "workers.fly.memory"
    "workers.idle"
    "workers.storage_url"
  ];

  # Every placeholder a template may use, with a value that keeps the rendered
  # JSON valid and its types: a template quotes a string and leaves a boolean,
  # number or array bare, so the dummy must be of the same kind.
  templateVariables = {
    EAE_CLOUDFLARE_ACCOUNT_ID = "0123456789abcdef0123456789abcdef";
    EAE_CLOUDFLARE_NAME = "dummy";
    EAE_CLOUDFLARE_WORKERS_SUBDOMAIN = "dummy";
    EAE_CLOUDFLARE_WORKERS_DEV = "true";
    EAE_CLOUDFLARE_ROUTES = "[]";
    EAE_ORIGIN = "https://dummy.example";
    EAE_SUPABASE_ORGANIZATION = "dummy";
    EAE_SUPABASE_NAME = "dummy";
    EAE_SUPABASE_REF = "dummy";
    EAE_SUPABASE_REGION = "dummy";
    EAE_SUPABASE_API_MAX_ROWS = "1000";
    EAE_SUPABASE_API_SCHEMAS = ''["public"]'';
    EAE_SUPABASE_STORAGE_FILE_SIZE_LIMIT = "1000";
    EAE_SUPABASE_BUCKETS = ''[{"name": "dummy", "public": true}]'';
    EAE_AUTH_SITE_URL = "https://dummy.example";
    EAE_AUTH_REDIRECT_URLS = ''["https://dummy.example/**"]'';
    EAE_AUTH_SMTP = "null";
    EAE_AUTH_RATE_LIMIT_EMAIL_SENT = "null";
    EAE_LOGIN_WORLD = "https://dummy.example";
    EAE_TOOL_ENV = "dummy";
    EAE_TOOL_DEPLOYMENT = "dummy";
    EAE_TOOL_DOMAIN = "dummy.example";
    EAE_TOOL_TITLE = "dummy";
    EAE_TOOL_WORLD = "{supabase_url}/rest/v1";
    EAE_TOOL_MAPBOX_TOKEN = "dummy";
    EAE_TOOL_MAPBOX_THEME = "dummy";
    EAE_TOOL_EMBED_ORIGINS = "";
    EAE_TOOL_FORCE_RELOAD = "";
    EAE_ADMIN_UPLOAD = "dummy";
    EAE_ADMIN_UPLOAD_BUCKET = "dummy";
    EAE_ADMIN_UPLOAD_PREFIX = "dummy";
    EAE_ADMIN_FORCE_RELOAD = "";
    EAE_WORKERS_FLY_ORG = "dummy";
    EAE_WORKERS_FLY_APP = "dummy-workers";
    EAE_WORKERS_FLY_REGION = "dummy";
    EAE_WORKERS_FLY_VM_SIZE = "shared-cpu-1x";
    EAE_WORKERS_FLY_MEMORY = "1gb";
    EAE_WORKERS_IDLE = "5m";
    EAE_WORKERS_ORIGINS = ''["dummy.example"]'';
    EAE_WORKERS_PAVER_BUCKETS =
      ''[{"name": "dummy", "bucket": "dummy", "directory": ""}]'';
    EAE_WORKERS_EXTERNAL_BUCKETS =
      ''[{"name": "dummy-external", "provider": "s3.amazonaws.com", "bucket": "dummy", "region": "dummy", "directory": "dummy"}]'';
    EAE_WORKERS_STORAGE_URL = "{supabase_url}/storage/v1/object/public/dummy/";
  };

  templateEnv = pkgs.lib.concatStringsSep "\n" (pkgs.lib.mapAttrsToList
    (name: value: "export ${name}='${value}'")
    templateVariables);

  packages = {
    inherit wrangler eae-deploy feature-branch-gc;
  } // lib.mapAttrs'
    (app: _: lib.nameValuePair "deploy-${app}" (deployApp app))
    appInputs;
in
{
  inherit packages;

  checks.deploy-admin-buckets = pkgs.runCommand "deploy-admin-buckets-check" {
    nativeBuildInputs = [ pkgs.nodejs ];
  } ''
    cp ${../../admin/src/buckets.js} buckets.js
    cp ${../../admin/src/buckets.test.mjs} buckets.test.mjs
    node buckets.test.mjs
    touch $out
  '';

  checks.deploy-router = pkgs.runCommand "deploy-router-check" {
    nativeBuildInputs = [ pkgs.nodejs pkgs.jq pkgs.coreutils pkgs.findutils pkgs.gnugrep pkgs.diffutils ];
  } ''
    # The router is an ES module, which node only parses as such by extension.
    cp ${../router}/index.js router.mjs
    node --check router.mjs
    cp ${../router}/router.test.mjs router.test.mjs
    node router.test.mjs

    validate() {
      environment=$1
      for key in ${builtins.toString requiredEnvironmentKeys}; do
        jq -e --arg key "$key" \
          'getpath($key | split(".")) | select(. != null and . != "")' \
          "$environment" > /dev/null || {
          echo "$(basename "$environment"): missing or empty $key" >&2
          exit 1
        }
      done

      jq -e '.cloudflare.workers_dev | type == "boolean"' "$environment" > /dev/null || {
        echo "$(basename "$environment"): cloudflare.workers_dev must be a boolean" >&2
        exit 1
      }
      jq -e '.cloudflare.routes | type == "array"' "$environment" > /dev/null || {
        echo "$(basename "$environment"): cloudflare.routes must be an array" >&2
        exit 1
      }

      # The project is looked up at run time; its URL is the only placeholder.
      pinned=$(jq -r '[.. | strings | select(test("[a-z]{20}\\.supabase\\.co") or (test("\\{[a-z_]+\\}") and (test("\\{supabase_url\\}") | not)))] | join(", ")' "$environment")
      [ -z "$pinned" ] || {
        echo "$(basename "$environment"): pinned project URL or unknown placeholder: $pinned" >&2
        exit 1
      }

      # External buckets are declared without credentials, which come from
      # PAVER_BUCKET_<NAME>_KEY/_SECRET; paver bucket names are unique.
      bad=$(jq -r '(.workers.external_buckets // [])[]
        | select((has("key") or has("secret") or has("service_key"))
          or ([.name, .provider, .bucket, .region, .directory] | any(. == null or . == "")))
        | .name // "(unnamed)"' "$environment")
      [ -z "$bad" ] || {
        echo "$(basename "$environment"): external bucket needs name, provider, bucket, region, directory and no credentials: $bad" >&2
        exit 1
      }
      jq -e '[.workers.paver_buckets[].name, (.workers.external_buckets // [])[].name]
        | length == (unique | length)' "$environment" > /dev/null || {
        echo "$(basename "$environment"): paver bucket names repeat" >&2
        exit 1
      }
      jq -e '[.workers.paver_buckets[], (.workers.external_buckets // [])[] | select(.geography) | .geography]
        | length == (unique | length)' "$environment" > /dev/null || {
        echo "$(basename "$environment"): two paver buckets claim the same geography" >&2
        exit 1
      }
      jq -e '[.workers.paver_buckets[] | select(has("geography") | not)] | length == 1' "$environment" > /dev/null || {
        echo "$(basename "$environment"): one paver bucket takes the geographies without one of their own" >&2
        exit 1
      }

      # Every Supabase bucket the apps write to is one the supabase step owns.
      undeclared=$(jq -r '[.supabase.buckets[].name] as $declared
        | [.admin.upload_bucket, (.workers.paver_buckets[].bucket)]
        | unique | map(select(. as $b | $declared | index($b) | not)) | join(", ")' "$environment")
      [ -z "$undeclared" ] || {
        echo "$(basename "$environment"): buckets not in supabase.buckets: $undeclared" >&2
        exit 1
      }
    }

    # A local checkout keeps its rendered environment files, which a flake
    # source does not carry; a template is not one of them.
    shopt -s nullglob
    for environment in ${../../environments}/*.json; do
      case $environment in *.example.json) continue ;; esac
      validate "$environment"
    done

    # Every template, rendered by the script a deploy uses with a dummy for
    # each placeholder: it proves the placeholders are ones this check knows,
    # that the rendering is valid JSON, and that the file still carries every
    # required key.
    mkdir -p tree/deploy tree/environments
    cp ${../env-file.sh} tree/deploy/env-file.sh
    cp ${../../environments}/*.example.json tree/environments/
    ${templateEnv}
    for template in tree/environments/*.example.json; do
      name=$(basename "$template" .example.json)
      bash tree/deploy/env-file.sh "$name"
      validate "tree/environments/$name.json"
      bash tree/deploy/env-file.sh --check "$name" || {
        echo "$name: the rendered file differs from its template" >&2
        exit 1
      }
    done

    mkdir -p environments
    cp tree/environments/staging.json environments/staging.json
    ${eae-deploy}/bin/eae-deploy --dry-run down eae-520 > feature-branch-down.log
    grep -F 'would delete Fly app eae-520-workers' feature-branch-down.log
    grep -F "staging's shared Supabase project and Storage are left unchanged" feature-branch-down.log
    ! grep -F 'would delete Supabase project' feature-branch-down.log

    if ${eae-deploy}/bin/eae-deploy --dry-run down production > /dev/null 2>&1; then
      echo 'production teardown was accepted' >&2
      exit 1
    fi
    if ${eae-deploy}/bin/eae-deploy --dry-run eae-520 supabase > /dev/null 2>&1; then
      echo 'feature-branch Supabase mutation was accepted' >&2
      exit 1
    fi

    # Each per-app package runs its app's read-only path: the tools it needs
    # are its own, and the build trees are named where they are used.
    ${packages.deploy-setup}/bin/eae-deploy-setup --dry-run staging setup
    ${packages.deploy-supabase}/bin/eae-deploy-supabase --dry-run staging supabase
    ${packages.deploy-auth}/bin/eae-deploy-auth --dry-run staging auth |
      grep -F 'would push'

    touch $out
  '';
}
