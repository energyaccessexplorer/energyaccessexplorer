# Deploy

`nix run .#deploy` is the single deploy entry point for a whole environment.
Each step brings its piece in line with the environment file, creating what is
missing, so rerunning it on a complete environment changes nothing. It
converges the Supabase project, renders and pushes Auth emails, builds and
deploys paver and departer as one on-demand Fly.io Machine, and builds the
website, tool and admin from their committed submodule trees for Cloudflare
Workers Static Assets. A laptop and CI run the same command with the same
pinned toolchain: bmake, Go, Node and TypeScript from the flake's nixpkgs,
Wrangler from `package-lock.json`, and flyctl and the Supabase CLI from
nixpkgs.

## What runs where

| Worker | Serves |
|---|---|
| `<name>` | router: `/tool/*` and `/admin/*` to their Workers, the rest to the website |
| `<name>-website` | the website, at `/` |
| `<name>-tool` | the tool at `/tool/`, the common web assets at `/tool/common/` |
| `<name>-admin` | admin, at `/admin/` |

`<name>` is `cloudflare.name` in the environment file. Only the router is
public; the app Workers are reached through its service bindings.

The Fly app in `workers.fly.app` serves `/paver/*` and `/departer/*`. Its
Machine starts on demand and exits after `workers.idle` without requests or
jobs. The image is built by Nix on Fly's remote builder; the Dockerfile only
runs that build and copies its closure.

## Inputs

- `environments/<environment>.json` at the repository root: every setting,
  committed, shared with `migrate-infra`. Values in it end
  up in the browser anyway (Supabase URL and anon key, Mapbox token).
- `CLOUDFLARE_API_TOKEN`, for Cloudflare deploys: Account · Workers Scripts ·
  Edit and Account · Account Settings · Read, on the environment's account. Add
  Zone · Workers Routes · Edit on the zone once `cloudflare.routes` is used.
- `SUPABASE_ACCESS_TOKEN`, for the supabase, Auth and workers steps: a scoped
  personal access token over the organization's projects with Organization
  projects, Project settings, Auth config, Data API config, Migrations and
  Storage config read and write, and API keys, API key secrets and Connection
  pooling read only. It needs no SQL access. The project's secret API key is
  read through it for Storage and staged as a Fly secret, never written into
  the environment file or build context.
- `SUPABASE_DB_PASSWORD`, only when migrations are pending: `supabase db push`
  records the migration files' own versions, which the Management API's
  migration endpoint cannot.
- `SUPABASE_SMTP_PASS`, only when `auth.smtp` is declared and differs.
- `FLY_API_TOKEN`, for workers deploys.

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
The supabase step finds `supabase.name` in `supabase.organization`, requires it
to be the pinned `supabase.project_ref`, waits until it is healthy, then sets
the API, Storage and Auth settings that differ, applies the committed
`database/` migrations its history lacks, and creates or corrects every bucket
in `supabase.buckets`. Settings the file leaves out are not managed; buckets it
does not declare are reported and never deleted. The Auth step pushes every
rendered email field and verifies the hosted configuration. The workers step
creates the Fly app when missing. `--check` covers the supabase and Auth steps.
A real deploy ends with smoke checks: `/tool/common/manifest.json`
must equal the build's, `/`, `/tool/s/` and `/admin/` must answer 200, and both
workers must report the commits being deployed.

Inside pi-sandbox the token comes from the pass store, and the build directory
has to sit where the sandbox may execute files:

```sh
pass-sandbox-exec --justify 'Deploy EAE staging to Cloudflare' \
  --env CLOUDFLARE_API_TOKEN=eae/dash.cloudflare.com/api-token \
  -- env TMPDIR="$PWD/cache/tmp" nix run .#deploy -- staging all
```

## Adding an environment

Copy `environments/staging.json` to `environments/<environment>.json` and set:
its own `cloudflare.name`, `origin`, Supabase project, endpoints and, for a
custom domain, `cloudflare.routes` (for example
`[{"pattern": "www.example.org", "custom_domain": true}]`) with
`workers_dev: false`. `nix flake check` validates every environment file.
