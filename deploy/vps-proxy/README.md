# Serving the new platform from the legacy servers

Until a hostname's DNS points at the platform, its server forwards every
request there. Both routes then reach the same site and data, so DNS can move
and propagate at any pace. The files here are applied by hand.

| File | On the server |
|---|---|
| `upstream-<env>.conf` | `/etc/nginx/conf.d/eae-proxy.conf` |
| `eae-proxy.conf` | `/etc/nginx/snippets/eae-proxy.conf` |

In a server block, `include snippets/eae-proxy.conf;` replaces the root and the
locations that served the old site. What stays in each block:

- Everything about `listen`, `server_name`, certificates and basic auth.
- `/.well-known/acme-challenge/` from the old root, or certificates stop
  renewing.
- `www`: its permanent redirect of `/admin/` to `admin.`. Browsers remember it,
  so redirecting `admin.` back to `www` would loop.
- `test`: the ticket builds and their fallback to the server's own trunk.

`www`, `protected`, `training` and `admin.` serve the platform; the tool takes
its environment from the hostname. `world.` is untouched. `api.` still answers
pages opened before the switch.

## Settings

| Variable | Environment | Value | When |
|---|---|---|---|
| `EAE_WORKERS_ORIGINS` | production | add `admin.energyaccessexplorer.org`, or paver refuses the admin's WebSocket | before |
| `EAE_AUTH_REDIRECT_URLS` | production | add `https://protected.energyaccessexplorer.org/**`, `https://training.energyaccessexplorer.org/**` and `https://admin.energyaccessexplorer.org/**` | before |
| `EAE_AUTH_RATE_LIMIT_EMAIL_SENT` | production | enough for every user to reset a password | before |
| `EAE_ORIGIN` | production | `https://www.energyaccessexplorer.org` | after: a deploy smokes the site through it |

Staging already allows `test`.

## Freezing legacy

Legacy is written through `api.` and `www/authenticator/` only. Refusing every
method but GET, HEAD and OPTIONS on the first, and everything on the second,
makes it read only: PostgREST runs a GET in a read-only transaction. Direct
database connections are not covered.

## Applying

1. Back up: `sudo cp -a /etc/nginx /etc/nginx.before-proxy`.
2. Install the upstream file, the snippet and the edited server blocks.
3. `sudo nginx -t && sudo systemctl reload nginx`.

On production this is the cutover. It follows the freeze, a last
`refresh` and `migrate-data production cutover`.

nginx resolves the platform's address when it loads: reload it if the address
ever changes.

## Going back

Restore the backup and reload. On production, anything written to the platform
since the switch is not in the legacy database.
