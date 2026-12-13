# Deploy

`nix run .#deploy` is the single deploy entry point for a whole environment.
Each step brings its piece in line with the environment file, creating what is
missing, so rerunning it on a complete environment changes nothing. It
converges the Supabase project, renders and pushes Auth emails, builds and
deploys paver and departer as one on-demand Fly.io Machine, and builds the
website, tool and admin from their committed trees for Cloudflare
Workers Static Assets. A laptop and CI run the same command with the same
pinned toolchain: bmake, Go, Node and TypeScript from the flake's nixpkgs,
Wrangler from `package-lock.json`, and flyctl and the Supabase CLI from
nixpkgs.

## What runs where

| Worker | Serves |
|---|---|
| `<name>` | router: `/common/*`, `/tool/*` and `/admin/*` to their Workers, the rest to the website |
| `<name>-common` | the common web assets, at `/common/` |
| `<name>-website` | the website, at `/` |
| `<name>-tool` | the tool, at `/tool/` |
| `<name>-admin` | admin, at `/admin/` |

`<name>` is `cloudflare.name` in the environment file. Only the router is
public; the app Workers are reached through its service bindings.

The Fly app in `workers.fly.app` serves `/paver/*` and `/departer/*`. Its
Machine starts on demand and exits after `workers.idle` without requests or
jobs. Its image is `packages.x86_64-linux.workers-image`, built here by Nix,
pushed to `registry.fly.io/<app>:<tag>` and deployed with `flyctl deploy
--image`; from a Mac that needs an x86_64-linux builder, either one in
`nix.conf` or `EAE_BUILD_HOST=<user>@<host>`, which builds over the calling
shell's ssh so an agent can unlock the key. Only changed store paths upload. A
Machine that already runs the tree's tag is left alone.

## Inputs

- `environments/<environment>.json` at the repository root: every setting,
  committed, shared with `migrate-infra`. The Supabase project is named by
  `supabase.organization`, `supabase.name` and `supabase.region`; its ref,
  URL, keys and pooler are looked up at run time, never pinned. Where a
  frontend or workers setting needs the project URL it writes
  `{supabase_url}`.
- `CLOUDFLARE_API_TOKEN`, for Cloudflare deploys: Account · Workers Scripts ·
  Edit and Account · Account Settings · Read, on the environment's account. Add
  Zone · Workers Routes · Edit and Zone · DNS · Edit on the zone once
  `cloudflare.routes` is used: a route with `"custom_domain": true` makes
  Cloudflare create the hostname's DNS record and certificate.
- `SUPABASE_ACCESS_TOKEN`, for the supabase, Auth and workers steps: a scoped
  personal access token over the organization's projects with Organization
  projects, Project settings, Auth config, Data API config, Migrations and
  Storage config read and write, and API keys, API key secrets and Connection
  pooling read only. It needs no SQL access. The project's secret API key is
  read through it for Storage and staged as a Fly secret, never written into
  the environment file or build context.
- `SUPABASE_DB_PASSWORD`, for the supabase step: `supabase db push` applies
  the migrations, recording the files' own versions, and the seeds, whose
  hashes it compares to know which changed.
- `SUPABASE_SMTP_PASS`, only when `auth.smtp` is declared and differs.
- `FLY_API_TOKEN`, for workers deploys.
- `PAVER_BUCKET_<NAME>_KEY` and `PAVER_BUCKET_<NAME>_SECRET` for every bucket
  in `workers.external_buckets`, kept outside Supabase. The workers step
  checks the keys sign for the bucket and stages the entry, credentials
  included, as paver's `PAVER_EXTERNAL_BUCKETS` Fly secret. It never creates
  or deletes an external bucket, and no teardown touches one.

## Country buckets

Admin sends a country's uploads and paver routines to its own paver bucket
(`india` for India's geographies). Each entry in `workers.paver_buckets` names
a Supabase bucket in the project, and its `geography` sends that country's
files there when repaving; admin uploads into it directly, as it does for the
default bucket. An entry in `workers.external_buckets` is a bucket outside
Supabase instead, which paver signs uploads for. `migrate-infra` leaves the
files in it where they are and never writes to it. Production keeps India in AWS
S3 `energyaccess-storage` in `ap-south-1`, for Indian jurisdiction, with its
keys in pass as `eae/s3/india-key` and `eae/s3/india-secret`; staging points
`india` at `paver-outputs`, the bucket world uses.

## Running it

```sh
nix run .#deploy -- --dry-run staging all     # build and stage, no token, no upload
nix run .#deploy -- --check staging all       # read only: what differs, non-zero on drift
nix run .#deploy -- staging all               # Supabase, Auth, workers and Cloudflare apps
nix run .#deploy -- staging supabase          # only the Supabase project
nix run .#deploy -- staging auth              # only Auth email templates
nix run .#deploy -- staging tool              # one app
nix run .#deploy -- staging workers           # paver and departer on Fly
```

`setup` makes sure the account has the environment's workers.dev subdomain.
The supabase step finds `supabase.name` in `supabase.organization` or creates
it in `supabase.region` (optionally at `supabase.instance_size`), restores it
when paused, and waits until its services are healthy. It then sets the API,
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
workers.dev switch and custom domains, the Machine's region, size and memory,
and whether external bucket keys sign. A change to the build logic alone does
not change a hash.
A real deploy ends with smoke checks: `/common/manifest.json`
must equal the build's, `/`, `/tool/s/` and `/admin/` must answer 200, and both
workers must report the commits being deployed.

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
```

`down` is restricted to staging; production has no teardown command. It
requires the environment name after `--yes=` and deletes only staging's
Cloudflare custom domains and regular routes, its four Workers,
its Fly app, and its Supabase project, in that order. Missing resources count
as already removed, so a partial teardown can be rerun. It needs all three
Cloudflare, Fly and Supabase tokens before changing anything. External buckets
and their contents are never touched, and the account's shared workers.dev
subdomain is not removed. Deleting the Supabase project deletes its database
and Storage. `--dry-run` lists what would be removed without reading or
changing live state.

## Adding an environment

Copy `environments/staging.json` to `environments/<environment>.json` and set:
its own `cloudflare.name`, `origin`, `supabase.name` and `supabase.region`,
endpoints and, for a custom domain, `cloudflare.routes` (for example
`[{"pattern": "www.example.org", "custom_domain": true}]`) with
`workers_dev: false`. Set `SUPABASE_DB_PASSWORD` for the first deploy, which
creates the project. `nix flake check` validates every environment file and
rejects pinned project URLs.

The project helper is also available directly:

```sh
nix run .#supabase-project -- show environments/staging.json    # JSON, missing = exit 3
nix run .#supabase-project -- ensure environments/staging.json  # create/restore/wait, then JSON
nix run .#supabase-project -- secret-key <project-ref>          # command substitution only
```
