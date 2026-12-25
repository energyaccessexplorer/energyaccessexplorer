# Deploy

`nix run .#deploy` is the single deploy entry point for a whole environment.
Each step brings its piece in line with the environment file, creating what is
missing, so rerunning it on a complete environment changes nothing. It
converges the Supabase project, renders and pushes Auth emails, builds and
deploys paver as one on-demand Fly.io Machine, and builds the website, tool
and admin from their committed trees for Cloudflare Workers Static Assets (the
admin build also compiles the offline export kit from `offroad`, `common`,
`website` and `tool`). A laptop and CI run the same command with the same
pinned toolchain: bmake, Go, Node and TypeScript from the flake's nixpkgs,
Wrangler from `package-lock.json`, and flyctl and the Supabase CLI from
nixpkgs.

## What runs where

| Worker | Serves |
|---|---|
| `<name>` | router: `/paver/*` to the Fly app, `/common/*`, `/tool/*` and `/admin/*` to their Workers, the rest to the website |
| `<name>-common` | the common web assets, at `/common/`, with CORS for the allowlisted origins |
| `<name>-website` | the website, at `/` |
| `<name>-tool` | the tool, at `/tool/` |
| `<name>-admin` | admin, at `/admin/` |

`<name>` is `cloudflare.name` in the environment file. Only the router is
public; the app Workers are reached through its service bindings.

The Fly app in `workers.fly.app` serves `/paver/*`. Its Machine starts on
demand and exits after `workers.idle` without requests or jobs. Its image is
`workers/Dockerfile`, an Alpine image built and pushed to
`registry.fly.io/<app>:<tag>` by Fly's own remote builders
(`flyctl deploy --build-only --push --remote-only`) and deployed with `flyctl
deploy --image`. The build context is the committed tree of `paver` and
`workers`, so nothing local is ever deployed, and the builder keeps its layers
between builds. A Machine that already runs the tree's tag is left alone.

The common Worker serves the same static assets with a restrictive CORS
policy: a request whose `Origin` is in `common.cors_origins` gets
`Access-Control-Allow-Origin` and `Vary: Origin`; every other request,
same-origin included, is returned unchanged. There is no wildcard. This lets
a legacy website load modules and fonts across origins from its environment's
common Worker: staging allows `https://test.energyaccessexplorer.org` and
production `https://www.energyaccessexplorer.org`; a monorepo deployment served
from its own origin needs no allowlist entry.

The Fly app is a different origin, and neither it nor the other app Workers
answer CORS. The router therefore proxies `/paver/*` to
`https://<workers.fly.app>.fly.dev`, so the browser only ever talks to the
site's own origin and admin's endpoint defaults to `/paver` there. The proxy
streams both ways and forwards WebSocket upgrades, so uploads and paver's
progress socket are unaffected.

Admin builds the offline export kit (runme for Linux, Windows and macOS plus
the offline website and tool) once per deploy and serves it under
`/admin/kit/<admin tag>/`. The export page streams an uncompressed zip in the
browser: the kit and the selected geographies' data are fetched with the
user's own token and written straight to disk. `departer` and its server-side
build toolchain are gone; the `departer-builds` bucket stays in
`supabase.buckets` only so links to old exports keep working, and the
`EAE_WORKERS_DEPARTER_BUCKET` GitHub variable is no longer used and can be
deleted.

## Inputs

- `environments/<environment>.json` at the repository root: every setting,
  rendered from `environments/<environment>.example.json` by
  `deploy/env-file.sh`, shared with `migrate-data`. The Supabase project is
  named by `supabase.organization`, `supabase.name` and `supabase.region`, and
  `supabase.ref` pins its ref (the staging, production and feature-branch
  GitHub environments set it); its URL, keys and pooler are looked up at run
  time. Where a frontend or workers setting needs the project URL it writes
  `{supabase_url}`.
- `CLOUDFLARE_API_TOKEN`, for Cloudflare deploys: Account · Workers Scripts ·
  Edit and Account · Account Settings · Read, on the environment's account. Add
  Zone · Workers Routes · Edit and Zone · DNS · Edit on the zone once
  `cloudflare.routes` is used: a route with `"custom_domain": true` makes
  Cloudflare create the hostname's DNS record and certificate. The zone must
  already be active in the account.
- `SUPABASE_ACCESS_TOKEN`, for the supabase, Auth and workers steps: a personal
  access token scoped to the one project, with no organization permission.
  Grant Project settings, Auth config, Data API config and Storage config read
  and write, and Data API JWT secret, Migrations, API keys, API key secrets and
  Connection pooling read only. Project settings read and write is required by
  the Auth config update and to restore a paused project, Data API JWT secret
  read by the PostgREST config read, and API key secrets read to read the
  project's secret API key for Storage and to stage it as a Fly secret; the key
  is never written into the environment file or build context. It needs no SQL
  access. Only creating a project or looking one up by name when `supabase.ref`
  is empty needs Organization projects. Scoped tokens are created per project
  in the Supabase Dashboard; the staging and production GitHub environments
  each hold their own under this name.
- `SUPABASE_DB_PASSWORD`, for the supabase step: `supabase db push` applies
  the migrations, recording the files' own versions, and the seeds, whose
  hashes it compares to know which changed.
- `SUPABASE_SMTP_PASS`, only when `auth.smtp` is declared and differs.
- `FLY_API_TOKEN`, for workers deploys and the plan's live Fly secret digests.
  An organization token carries its `FlyV1` prefix, which is used as the
  `Authorization` header value.
- `PAVER_BUCKET_<NAME>_KEY` and `PAVER_BUCKET_<NAME>_SECRET` for every bucket
  in `workers.external_buckets`, kept outside Supabase. The workers step
  checks the keys sign for the bucket and stages the entry, credentials
  included, as paver's `PAVER_EXTERNAL_BUCKETS` Fly secret. It never creates
  or deletes an external bucket, and no teardown touches one.

### Configuration

An environment file holds deployment settings, not secrets, and differs per
GitHub account, so the repository carries only the templates: the workflows
render `environments/staging.json` and `environments/production.json` from
repository variables with `deploy/env-file.sh <environment>` before deploying,
and a rendered file is gitignored. Every `${NAME}` in a template is the
environment variable `NAME`, and `${NAME:-}` may be empty (unset or empty
renders as `""`); a substitution is never rescanned, so a value may hold `$`
and `{supabase_url}`, which the deploy expands. A boolean,
number or array is written bare in the template and the variable holds its
JSON, so `EAE_CLOUDFLARE_WORKERS_DEV=true` renders a boolean.

| Variable | JSON path | Example |
|---|---|---|
| `EAE_CLOUDFLARE_ACCOUNT_ID` | `cloudflare.account_id` | `0123456789abcdef0123456789abcdef` |
| `EAE_CLOUDFLARE_NAME` | `cloudflare.name` | `eae-staging` |
| `EAE_CLOUDFLARE_WORKERS_SUBDOMAIN` | `cloudflare.workers_subdomain` | `example` |
| `EAE_CLOUDFLARE_WORKERS_DEV` | `cloudflare.workers_dev` | `true` |
| `EAE_CLOUDFLARE_ROUTES` | `cloudflare.routes` | `[{"pattern":"www.example.org","custom_domain":true}]` |
| `EAE_ORIGIN` | `origin` | `https://eae-staging.example.workers.dev` |
| — | `common.cors_origins` (optional) | `["https://test.energyaccessexplorer.org"]` |
| `EAE_SUPABASE_ORGANIZATION` | `supabase.organization` | `abcdefghijklmnopqrst` |
| `EAE_SUPABASE_NAME` | `supabase.name` | `eae-staging` |
| `EAE_SUPABASE_REF` | `supabase.ref` | `abcdefghijklmnopqrst` |
| `EAE_SUPABASE_REGION` | `supabase.region` | `eu-west-1` |
| `EAE_SUPABASE_API_MAX_ROWS` | `supabase.api.max_rows` | `10000` |
| `EAE_SUPABASE_API_SCHEMAS` | `supabase.api.schemas` | `["public","graphql_public"]` |
| `EAE_SUPABASE_STORAGE_FILE_SIZE_LIMIT` | `supabase.storage.file_size_limit` | `1610612736` |
| `EAE_SUPABASE_BUCKETS` | `supabase.buckets` | `[{"name":"paver-outputs","public":true}]` |
| `EAE_AUTH_SITE_URL` | `auth.site_url` | `https://test.example.org` |
| `EAE_AUTH_REDIRECT_URLS` | `auth.redirect_urls` | `["https://test.example.org/**"]` |
| `EAE_AUTH_SMTP` | `auth.smtp` | `{"host":"smtp.resend.com","port":"465","user":"resend","admin_email":"noreply@example.org","sender_name":"EAE"}`, or `null` to leave Auth's mailer as it is |
| `EAE_AUTH_RATE_LIMIT_EMAIL_SENT` | `auth.rate_limit_email_sent` | `30` (emails per hour), or `null` |
| `EAE_LOGIN_WORLD` | `login.world` | `https://world.example.org` |
| `EAE_TOOL_ENV` | `tool.env` | `test` |
| `EAE_TOOL_DEPLOYMENT` | `tool.deployment` | `public,test` |
| `EAE_TOOL_DOMAIN` | `tool.domain` | `example.org` |
| `EAE_TOOL_TITLE` | `tool.title` | `Energy Access Explorer` |
| `EAE_TOOL_WORLD` | `tool.world` | `{supabase_url}/rest/v1` |
| `EAE_TOOL_MAPBOX_TOKEN` | `tool.mapbox_token` | `pk.…` |
| `EAE_TOOL_MAPBOX_THEME` | `tool.mapbox_theme` | `mapbox/basic-v9` |
| `EAE_TOOL_EMBED_ORIGINS` | `tool.embed_origins` | empty, or the sites that may drive an embedded tool: `https://example.org,https://www.example.org` |
| `EAE_TOOL_FORCE_RELOAD` | `tool.force_reload` | empty, or `true` to reload open tabs |
| `EAE_ADMIN_UPLOAD` | `admin.upload` | `s3` |
| `EAE_ADMIN_UPLOAD_BUCKET` | `admin.upload_bucket` | `paver-outputs` |
| `EAE_ADMIN_UPLOAD_PREFIX` | `admin.upload_prefix` | `EnergyAccess/uploads` |
| `EAE_ADMIN_FORCE_RELOAD` | `admin.force_reload` | empty, or `true` to reload open tabs |
| `EAE_WORKERS_FLY_ORG` | `workers.fly.org` | `example-org` |
| `EAE_WORKERS_FLY_APP` | `workers.fly.app` | `eae-staging-workers` |
| `EAE_WORKERS_FLY_REGION` | `workers.fly.region` | `lhr` |
| `EAE_WORKERS_FLY_VM_SIZE` | `workers.fly.vm_size` | `performance-2x` |
| `EAE_WORKERS_FLY_MEMORY` | `workers.fly.memory` | `4gb` |
| `EAE_WORKERS_IDLE` | `workers.idle` | `10m` |
| `EAE_WORKERS_ORIGINS` | `workers.origins` | `["test.example.org"]` |
| `EAE_WORKERS_PAVER_BUCKETS` | `workers.paver_buckets` | `[{"name":"world","bucket":"paver-outputs","directory":""}]` |
| `EAE_WORKERS_EXTERNAL_BUCKETS` | `workers.external_buckets` | `[{"name":"india","provider":"s3.amazonaws.com","bucket":"example-storage","region":"ap-south-1","directory":"paver-outputs"}]` |
| `EAE_WORKERS_STORAGE_URL` | `workers.storage_url` | `{supabase_url}/storage/v1/object/public/paver-outputs/EnergyAccess/` |

```sh
bash deploy/env-file.sh staging            # render environments/staging.json
bash deploy/env-file.sh --check staging    # diff it against the template, exit 3 on drift
```

A fork copies a template to its own `environments/<environment>.example.json`,
sets these variables in each GitHub environment its workflows run in, and
renders with the same command. `staging`, `production` and `feature-branch`
each need their own values; a feature-branch deploy renders staging's file and
derives the ticket's names from it.

`tool` and `admin` publish their deploy tag as `version.json`, which loaded
pages poll; a changed tag shows a reload banner. Setting
`EAE_TOOL_FORCE_RELOAD=true` or `EAE_ADMIN_FORCE_RELOAD=true` marks that app's
file with `"force": true`, so every open tab whose loaded build differs
reloads on its next check instead of offering the banner. The flag is part of
the app's inputs tag, so toggling it redeploys the app. Turn it off again once
the deploy has landed; it reloads tabs with unsaved work too.

## Country buckets

Admin sends a country's uploads and paver routines to its own paver bucket
(`india` for India's geographies). Each entry in `workers.paver_buckets` names
a Supabase bucket in the project, and its `geography` — the id of the country's
root geography — sends that country's files there when repaving; admin uploads
into it directly, as it does for the default bucket. An entry in
`workers.external_buckets` is a bucket outside Supabase instead, which paver
signs uploads for. `migrate-data` leaves the files in it where they are and
never writes to it. Production keeps India in AWS S3 `energyaccess-storage` in
`ap-south-1`, for Indian jurisdiction, with its keys in pass as
`eae/s3/india-key` and `eae/s3/india-secret`; staging points `india` at
`paver-outputs`, the bucket world uses.

The routing is the environment file's alone: nothing names India in the apps.
`deploy.sh` bakes it into admin as `upload_bucket_geographies` (geography id to
bucket name) and `upload_bucket_default` (the bucket every geography without
one of its own goes to), and paver signs uploads for every bucket its
`PAVER_BUCKETS_JSON` holds except the `scratch` ones it fills itself — so a
country added to the file needs no change in either app. Local paver reads the
same pass entries, under the same `$PAVER_BUCKET_INDIA_KEY`/`_SECRET` names the
workers are given (`paver/README.md`, Buckets), so an external bucket can be
tried locally without its keys on disk.

## Migrating legacy data

`migrate-data <target> <step>` moves the legacy database and files onto a
Supabase project (see `nix/supabase/migrate-data.sh`). Its `params`, `repave`
and `originals` steps run paver locally by default; `MIGRATE_RUNNER=fly` runs
each paver invocation on temporary Machines in a dedicated Fly app derived
from the environment (`<cloudflare.name>-repave`, overridable with
`REPAVE_FLY_APP`, `REPAVE_FLY_ORG`, `REPAVE_FLY_REGION` and
`REPAVE_FLY_WORKERS_APP`). The Machine uses the image the workers app currently
runs, the workers app's org and region, `REPAVE_FLY_VM_SIZE` (default
`performance-4x`), `REPAVE_FLY_MEMORY` (default `8192`) and `REPAVE_JOBS`
(default `8` under fly).

Job lists and manifests go to the project's private `repave` Storage bucket
(`REPAVE_FLY_BUCKET`); canonical manifests stay at `manifests/<file>.jsonl`
in it and resume any checkout. The Storage key and `PAVER_BUCKETS_JSON` are
Fly app secrets on the repave app, never machine arguments or files, and the
database password stays on the operator's machine. Ctrl-C destroys the
Machine; machines auto-destroy when they finish, and preview environments
(`eae-<number>`) are refused. `bash nix/supabase/fly-fixture.sh` exercises
the runner against stubbed Fly, Storage and Postgres APIs.

## Running it

```sh
nix run .#deploy -- --dry-run staging all     # build and stage, no token, no upload
nix run .#deploy -- --check staging all       # read only: what differs, non-zero on drift
bash deploy/deploy.sh --plan staging all      # read only: which apps a deploy would change
nix run .#deploy -- staging all               # Supabase, Auth, workers and Cloudflare apps
nix run .#deploy -- staging supabase          # only the Supabase project
nix run .#deploy -- staging auth              # only Auth email templates
nix run .#deploy -- staging tool              # one app
nix run .#deploy -- staging workers           # paver on Fly
nix run .#deploy -- eae-520 all               # one feature-branch deployment
nix run .#deploy-tool -- staging tool         # one app, its own tools only
```

`setup` makes sure the account has the environment's workers.dev subdomain.
The supabase step uses `supabase.ref` when pinned, else finds `supabase.name`
in `supabase.organization` or creates it in `supabase.region` (optionally at
`supabase.instance_size`); it restores it when paused and waits until its
services are healthy. It then sets the API,
Storage and Auth settings that differ, applies the committed `database/`
migrations its history lacks and the seeds (`database/supabase/seeds/`, the
reference data such as `countries`) whose content changed, creates or corrects
every bucket in `supabase.buckets`, and publishes the REST API's OpenAPI
description at `docs/rest-api.json`. Settings the file leaves out are not
managed; buckets it does not declare are reported and never deleted. The Auth step pushes every
rendered email field and verifies the hosted configuration. The workers step
creates the Fly app when missing. Every step that needs the project looks it
up through the same helper; a token-free dry run builds against a placeholder.

`--check` reads every step's live state and exits 3 on drift, starting
nothing and building nothing. Each Cloudflare deploy is tagged, and the Fly
Machine labelled (`EAE_INPUTS`), with a hash of its source commit and the part
of the environment file it reads; the check compares that hash with what this
tree would deploy. It also compares the workers.dev subdomain, the router's
workers.dev switch, custom domains, regular routes and bindings, the Machine's
region, size and memory, and whether external bucket keys sign. A change to the
build logic alone does not change a hash.

## Deploying only what changed

A deploy skips an app whose live state already carries what this tree would
put there, and `--plan` says which apps that leaves, as JSON on stdout with
the reasons on stderr:

```sh
bash deploy/deploy.sh --plan staging all
# {"deploy":["tool"],"reasons":{"tool":"tool: eae-staging-tool runs 0122669513f2dcb1, this tree builds c31a50316822f0ba"}}
```

It exits 0 whether or not anything needs deploying, and runs with bash, git,
jq, curl and coreutils only: the API reads and the tags are the deploy's own,
so a plan and a deploy never disagree. `--force` deploys what it was asked
for anyway.

Every read of live state answers, says the thing does not exist, or refuses.
Only the service's own not-found answer counts as absence — the Machines API's
404 for an app, Cloudflare's 404 with error code 10007 for a Worker, a 404 from
the Management API, a 404 or Storage's own 400 `{"statusCode":"404",
"error":"not_found"}` for an object, an empty list from a 200. An expired token, a
403, a rate limit, a 5xx or no answer at all stops the run with
`eae-deploy: <app>: <service> <request>: HTTP <code> <service message>`, and
under `--plan` fails the plan job rather than printing a plan. Reading an error
as absence would create, or worse recreate, what it could not see.

| App | Decided by |
|---|---|
| `common` `login` `website` `tool` `admin` | the inputs tag against the live Worker's tag |
| `router` | the tag, and the bindings, vars, workers.dev switch and custom domains its deploy writes |
| `workers` | the tag in the Machine's `EAE_INPUTS`, its region, size and memory, plus the secrets hash and live Fly secret digests below |
| `setup` | the account's workers.dev subdomain |
| `supabase` | pending migrations and the API, Storage, Auth and bucket settings as the Management and Storage APIs report them |
| `auth` | the rendered templates' hash below |

`common`'s tag hashes the trees `common/nix/default.nix` packages,
`common/worker.js` and `common.cors_origins`, so it needs no Nix to compute
it.

The router's tag covers its own code and the environment it reads, never the
app Workers it binds by name, so a binding removed or repointed outside a
deploy is drift the tag cannot carry: the plan and the check compare the live
bindings with what a deploy writes, and a deploy puts them back. The same
holds for the router's live routing state: a custom domain detached outside a
deploy, a regular route changed, or the workers.dev switch flipped is planned
and repaired even when the tag matches. Declared custom domains are attached
and undeclared ones and routes removed on deploy; a declared custom domain
already attached to another Worker stops the deploy instead of taking it over.
Wrangler's non-interactive deploy overrides an existing conflicting DNS record
for a declared custom domain, so confirm the zone and its records before adding
one.

A tag covers the functions that build the app, and a shell prints those its own
way: bash 5.2 and 5.3 agree, bash 3.2 (macOS `/bin/bash`) does not. Run
`--plan` from the nix shell when comparing against what CI computed.

The seed hashes the Supabase CLI keeps in its own schema and the rendered Auth
emails have no API that reports them in comparable form, and Fly's API returns
secret names and digests but never values. A deploy records the seed and
template hashes, and for the workers the hash of the secrets it would import
and the exact name/digest list Fly reports after setting them, in the project's
`docs` bucket under `deploy-state/`; a plan compares against that. A missing
record reads as "cannot tell" and deploys. The workers plan reads Fly's live
secret names and digests through its GraphQL API and compares them with the
recorded list, so a secret removed or changed outside a deploy plans workers.
A rotated key or a changed bucket list also changes the desired-secrets hash.
A record written without digests plans workers once, and its deploy records the
list.

`EAE_DEPS_CACHE` names a directory where the files `tool/bin/deps` fetches
(`dependencies.tsv`) are kept between builds; a build copies what it finds
there and copies back what it fetched. CI sets it, a laptop does not. It is
only a dependency download cache: a changed source tree never reuses a kit
component from it.

`EAE_KIT_CACHE` names a directory where `deploy/offroad.sh` keeps the offline
kit's components, each under a content key of its exact inputs: runme by the
offroad tree, Go version and build flags; the site by the website and common
trees and offroad's website files; the tool by the tool tree, offroad's
`tool.mk`, the shared `locales` tree and the Go/Node/TypeScript versions. A
cache hit is a byte-identical copy of the component a rebuild would produce; the
tool's build timestamp is derived from its input key so a rebuild and a restore
match. The admin tag still hashes every kit input and `deploy/offroad.sh`, so
changed inputs deploy a new kit instead of keeping a stale one. CI gives each component its own
`actions/cache` entry keyed by those exact sources, with separate keys for each
feature ticket. `EAE_GO_CACHE` relocates the Go build and module caches out of
the disposable deploy work directory so CI can cache them keyed on the go.mod,
go.sum and flake files.

`bash deploy/plan-fixture.sh` runs the deploy against stubbed APIs, from a
checkout with a rendered `environments/staging.json` and no tokens: the first
plan must plan every app and a second one, against the state the first one's
reasons describe, must plan nothing; a deploy of that state must therefore
find every app already carrying the tag the plan computed, the router
included; a refused Fly, Cloudflare or Supabase read must fail the plan and
plan nothing, while a Fly 404 must plan the app as missing; a router whose
bindings differ from what a deploy writes must be planned, and its deploy must
put them back; and a `common` job must verify its own Worker's tag without
touching the site, which only the router's job checks. A Storage 400
`not_found` on the recorded state is an unwritten record and plans that app;
any other 400 fails the plan.

A deploy verifies each app where it is served, never through something a later
job deploys. A Cloudflare app is verified by reading back the tag wrangler just
uploaded. The router's job, which runs last, checks the site through it:
`/common/manifest.json` must answer (and equal the build's, when that job built
common), and `/`, `/login/`, `/tool/s/` and `/admin/` must answer 200. The
workers job waits for both services to report the commits being deployed.

Inside pi-sandbox the token comes from the pass store, and the build directory
has to sit where the sandbox may execute files:

```sh
pass-sandbox-exec --justify 'Deploy EAE staging to Cloudflare' \
  --env CLOUDFLARE_API_TOKEN=eae/dash.cloudflare.com/api-token \
  -- env TMPDIR="$PWD/cache/tmp" nix run .#deploy -- staging all
```

## Tearing an environment down

```sh
nix run .#deploy -- down staging --dry-run
nix run .#deploy -- down staging --yes=staging
nix run .#deploy -- --dry-run down eae-520
nix run .#deploy -- down eae-520 --yes=eae-520
```

`down` is restricted to staging and `eae-<number>`; production has no
teardown command. It requires the environment name after `--yes=`. For
staging it deletes the custom domains and regular routes, its six Workers,
its Fly app and its Supabase project, in that order, and needs Cloudflare,
Fly and Supabase tokens. For a feature branch it deletes only the ticket's
six Workers and Fly app and needs only Cloudflare and Fly tokens; staging's
shared Supabase project, database and Storage remain. Missing resources count
as already removed, so a partial teardown can be rerun. External buckets and
their contents are never touched, and the account's shared workers.dev
subdomain is not removed. Deleting staging's Supabase project deletes its
database and Storage. `--dry-run` lists what would be removed without reading
or changing live state.

## Adding an environment

Copy `environments/staging.example.json` to
`environments/<environment>.example.json` and set its variables (see
Configuration above): its own `cloudflare.name`, `origin`, `supabase.name` and
`supabase.region`, endpoints and, for a custom domain, `EAE_CLOUDFLARE_ROUTES`
(for example `[{"pattern": "www.example.org", "custom_domain": true}]`) with
`EAE_CLOUDFLARE_WORKERS_DEV=false`. Leave `EAE_SUPABASE_REF` unset for the first
deploy, which creates the project, then set it to the new project's ref so the
project-scoped token needs no organization permission. Set
`SUPABASE_DB_PASSWORD` for that first deploy. `nix flake check` renders every
template and validates it and any rendered file present, rejecting pinned
project URLs.

## Main and feature-branch CI

A push to `main` deploys staging. Production deploys when someone runs the
`Deploy production` workflow from `main`, which is the approval step: the
`production` environment also only accepts deployments from `main` through its
branch policy, and its required-reviewer rule applies to every job that
references it. Staging and production have independent, non-cancelling
concurrency locks.

Each workflow starts with a `plan` job that renders the environment file and
runs `--plan`: no Nix, so a push that changes nothing holds the lock for a
checkout and a few API calls and stops there. What the plan asks for then runs
in order — `setup`, `supabase`, `auth` in one job, then `workers`, `common`,
`login`, `website`, `tool` and `admin` as one job each, in parallel — and the
router last, because it binds the app Workers by name. Each job runs
`nix run .#deploy-<app> -- <environment> <app>`, a package whose runtime inputs
are that app's tools: a Cloudflare job does not fetch Go or `flyctl`, and a
Supabase job does not fetch the Workers npm tree. `nix run .#deploy` still
carries all of them for a laptop.

Nix itself comes from `cachix/install-nix-action` (the installer the other
workflows already use) and the store is kept in the repository's GitHub
Actions cache by `nix-community/cache-nix-action`, keyed on `flake.lock`,
`deploy/package-lock.json` and the nix files, with restore prefixes for a
changed lock and for an older run. What `cache.nixos.org` does not serve — the
wrangler npm tree, this repository's own derivations — is what the cache is
for. The files `tool/bin/deps` fetches are cached separately, keyed on the
`dependencies.tsv` files. The admin job also restores the Go build/module
caches and the three kit component caches, each keyed on the exact sources that
produce it, so a tool change rebuilds only the tool component and an offroad
change rebuilds runme and the affected site or tool components.

A push to any other branch whose head commit contains `[Tests EAE-520]`
deploys `eae-520`. Every distinct ticket tag in the message gets its own
deployment, planned the same way: a ticket's first deploy has no live tags to
match, so it deploys everything, and later pushes skip what already carries
their tree's tag. A ticket's apps deploy sequentially in one job with the
router last, not as the parallel app matrix staging uses: matrix jobs sharing
the ticket's concurrency lock would cancel one another, and one job holds that
lock against cleanup and GC. CI checks out exactly the pushed commit, including
the website submodule; it does not merge `main` first. A ticket has its own
origin, and admin reaches paver on it:

```text
https://eae-520.energyaccessexplorer.workers.dev
```

The router proxies `/paver/` to the ticket's own Fly app,
`https://eae-520-workers.fly.dev`.

The Cloudflare router and its five app Workers, plus one Fly app with one
Machine, are named after the ticket. Nothing deploys to or restarts staging's
resources. Feature branches share staging's Supabase database, Auth and
Storage, so `setup`, `supabase` and `auth` are refused for ticket environments.
Their Machines exit after five idle minutes and start again on the next
request.

Two knobs avoid hardcoding policy: `feature_branch.idle` in the environment
file sets the feature-branch Machine timeout (default `"5m"`), and the daily
collector reads the account and Fly org from `environments/staging.json` —
overridable with `EAE_FEATURE_BRANCH_SOURCE`, `EAE_GC_MAX_AGE_DAYS` and
`EAE_GC_MAX_PREVIEWS`.

Closing a same-repository PR, merged or not, deletes every ticket deployment
named by its commit messages. Fork PRs are ignored by cleanup. Ticket tags in
commits pushed directly to `main` also trigger cleanup. A daily workflow then
catches anything those events missed: it deletes deployments seven days after
their last deploy, keeps at most the ten most recently deployed unexpired
tickets, and removes Cloudflare Workers whose Fly app is already absent. The
cleanup jobs take the same per-ticket lock as deployment. The manual cleanup
workflow accepts one ticket. Deletion covers only the ticket's Fly app and
Cloudflare Workers; shared Supabase data and objects remain.

GitHub environments named `staging`, `production` and `feature-branch` hold
the corresponding credentials and environment variables. Feature-branch and
cleanup jobs need no Supabase database password or SMTP secret; cleanup needs
only Cloudflare and Fly tokens. Production deploys only by a manual run from
`main`. Checkout uses `GITHUB_TOKEN`, which reads this repository and the
public website submodule; a token scoped to one repository would lose the
other. Restrict the staging and production environments to `main`; the
feature-branch environment must accept ticket branches.

The project helper is also available directly:

```sh
nix run .#supabase-project -- show environments/staging.json    # JSON, missing = exit 3
nix run .#supabase-project -- ensure environments/staging.json  # create/restore/wait, then JSON
nix run .#supabase-project -- secret-key <project-ref>          # command substitution only
```
