# Deploy

`nix run .#deploy` builds the website, the tool and admin from their committed
submodule trees and deploys them to Cloudflare Workers Static Assets. A laptop
and CI run the same command with the same pinned toolchain: bmake, Go, Node and
TypeScript from the flake's nixpkgs, and Wrangler from `package-lock.json`.

## What runs where

| Worker | Serves |
|---|---|
| `<name>` | router: `/tool/*` and `/admin/*` to their Workers, the rest to the website |
| `<name>-website` | the website, at `/` |
| `<name>-tool` | the tool at `/tool/`, the common web assets at `/tool/common/` |
| `<name>-admin` | admin, at `/admin/` |

`<name>` is `cloudflare.name` in the environment file. Only the router is
public; the app Workers are reached through its service bindings.

## Inputs

- `environments/<environment>.json` at the repository root: every setting,
  committed, shared with `migrate-infra`. Values in it end
  up in the browser anyway (Supabase URL and anon key, Mapbox token).
- `CLOUDFLARE_API_TOKEN`: the only secret, from the environment. Its scope:
  Account · Workers Scripts · Edit and Account · Account Settings · Read, on the
  environment's account. Add Zone · Workers Routes · Edit on the zone once
  `cloudflare.routes` is used.

## Running it

```sh
nix run .#deploy -- --dry-run staging all     # build and stage, no token, no upload
nix run .#deploy -- staging all               # setup, website, tool, admin, router
nix run .#deploy -- staging tool              # one app
```

`setup` makes sure the account has the environment's workers.dev subdomain.
A real deploy ends with smoke checks: `/tool/common/manifest.json` must equal
the build's, and `/`, `/tool/s/` and `/admin/` must answer 200.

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
