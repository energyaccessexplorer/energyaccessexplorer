# Running and browsing this checkout

This directory is either the main EAE checkout or a `workmux` worktree (created
with `workmux add <name>`). Paths below are relative to the repo root — same
layout in both.

The apps (`admin`, `database`, `offroad`, `paver`, `tool`) are directories of
this repository; `website` is a submodule. `common/` and `login/` are static
sites with no build of their own. Each deploys as its own Cloudflare Worker
behind a router, except paver, which runs on Fly. Offline exports are built in
the browser by admin from a kit built per deploy.
Deploying and provisioning: `deploy/README.md`.

## Detect where you are and your URL — one command, no exploration needed

```sh
if [ -f WORKTREE.md ]; then cat WORKTREE.md; elif [ -f .worktree ]; then echo "worktree: $(cat .worktree) -> http://$(cat .worktree).eae.localhost"; else echo "main checkout -> http://eae.localhost"; fi
```

If `WORKTREE.md` exists, it already has the worktree's name/URL and full
instructions pre-filled — read it and skip most of the rest of this file.

## The local stack

**Each Bash tool call is a fresh shell** — env, cwd changes and an active
`nix develop` subshell do not carry over. Never run `nix develop` alone in one
call and the project command in the next; it fails with "binary exists in the
nix store but isn't on PATH". Use the single-shot form:
`nix develop --command <cmd> [args...]`.

A sandboxed agent runtime may already have the whole devShell on `PATH`,
injected outside `nix develop`, and `nix develop` itself can fail there
(`error: creating directory '~/.cache/nix'`). If the bare command works, use it
— check with `which <cmd>` rather than retrying `nix develop` variants.

**The dev-server** serves your URL and proxies every worktree subdomain, so it
must be running for _any_ `*.eae.localhost` URL to resolve, including another
worktree's. In the main checkout `run` starts it in the background, with the
local Postgres cluster and Paver. In a worktree it is `run-worktree`,
which you own (below).

**The Supabase stack** (`run-supabase`) is what the apps actually talk to: Auth
on `127.0.0.1:54331`, Storage on `:54332` (file backend in
`data/supabase/storage`), PostgREST on `:54333`. It runs the same services the
Supabase CLI's `supabase start` does, natively and without Docker, against
`eae_supabase` in the local Postgres cluster (`data/postgres`, socket
`/tmp/eae-postgres`). One stack serves every checkout; start it once, from the
main checkout, in the background:

```sh
nohup run-supabase </dev/null > /tmp/eae-supabase.log 2>&1 &
echo $! > /tmp/eae-supabase.pid
```

The first start creates `eae_supabase` (`supabase-platform`, then
`db migration up`) and writes `data/supabase/keys.env` (anon and service-role
keys, Storage's S3 credentials) and `data/supabase/paver-buckets.json`; both are
kept across restarts. The bucket file only names the credentials in `keys.env`
(`"key": "$SUPABASE_S3_ACCESS_KEY_ID"`): `run-paver` exports them from there,
so no bucket file holds a secret. `paver/paver-buckets.json`, an override for
checkouts without the stack, must name its credentials too — a plaintext one is
refused, with `nix run .#paver-buckets-migrate` to move it into pass.

- `migrate-data staging|production …` copies a project's data into its Storage
  and database: `db`, `params`, `repave`, `originals`, `check`, `all`,
  `rollback`, `cutover`. Locally there is no legacy copy to copy from, so only
  `repave`, `originals`, `check` apply — a fresh `eae_supabase` is created
  empty by `supabase-platform` and `db migration up`.
- Outbound email (password resets and the like) lands in the sink on
  `127.0.0.1:54334`, appended to `data/supabase/mailbox.mbox` — a plain mbox;
  nothing leaves the machine.
- Auth's email subjects and bodies are built from `nix/supabase/mail-templates/`
  (`<email>.html` plus `strings.csv`, one column per locale; the first is the
  fallback). Each email picks its language from the user's
  `user_metadata.locale`, which the login pages record at sign-up, login and
  password change. `nix build .#mail-templates` checks every template by
  rendering it and writes `preview/` (each email per locale); `run-supabase`
  serves them to local Auth. Hosted projects get them with
  `mail-templates diff <ref>` / `mail-templates push <ref>`
  (`SUPABASE_ACCESS_TOKEN` with Auth config and Project settings, read and
  write); edit them here, not in the dashboard.
- Local Auth confirms sign-ups on its own; hosted projects email a confirmation
  link first. Start `run-supabase` with `GOTRUE_MAILER_AUTOCONFIRM=false` to go
  through that path locally.

The dev-server is the gateway: `/auth/v1`, `/storage/v1` and `/rest/v1` (and
`/api`) reach the three services, and served pages get the local URL and anon
key in place of the production project's. Objects the apps request from
`wri-public-data` or `energyaccess-storage` on S3 are served from the Storage
bucket of the same name, fetched from S3 on first request. Local paver writes to
Storage through `data/supabase/paver-buckets.json` — the main checkout's file,
for worktrees too — never to AWS. A worktree's paver otherwise reads the
stack's `keys.env` there as well; neither is copied into the worktree.

Schema work goes through `db` (see `database/README.md`): edit `database/sql/`,
then `db migration new <name>`; it works on `eae_supabase` and creates
Supabase's API roles on the cluster the first time it runs.

### Worktree dev-server: you own it

A worktree's `workmux` window holds **one pane: you** — nothing starts
`run-worktree` for you. That is deliberate: owning the process is what lets you
restart it when a broken build wedges the watcher.

```sh
# start — worktree root; it refuses to run in the main checkout
nohup run-worktree </dev/null > /tmp/eae-dev-<name>.log 2>&1 &
echo $! > /tmp/eae-dev-<name>.pid

# wait for the socket (~10-30s; Paver's first macOS launch can take a minute)
ls /tmp/eae-dev-<name>.sock

# restart — the TERM trap stops Paver too, and removes both sockets + pidfile
kill $(cat /tmp/eae-dev-<name>.pid)

# no pidfile (killed -9, hand-launched)? find and clear the holders:
fuser -u /tmp/eae-dev-<name>.sock
rm -f /tmp/eae-dev-<name>.sock /tmp/paver-server-<name>.sock
```

- Both start lines exactly as written: `&` must background `nohup run-worktree`
  itself — put a `cd … &&` in front and `$!` is a wrapper subshell, so `kill` on
  it silently does nothing while the dev server keeps running.
- `nix develop --command run-worktree` if it isn't on `PATH`.
- Dev server and Paver both log to `/tmp/eae-dev-<name>.log` (Paver lines are
  prefixed `PAVER:`) — `tail -50` it instead of guessing at a 500.
- `pgrep`/`ps` are blocked in the sandbox; `fuser` is not.
- Never leave two dev servers racing for one socket; check
  `ls /tmp/eae-dev-*.sock /tmp/paver-server-*.sock` before restarting.
- **Paver needs its binary built once per worktree** — `paver/paver` is
  gitignored and `worktree-setup` never builds it. Check (`ls paver/paver`) and
  build only if missing: `nix develop ../.. --command make -C paver build`,
  from the worktree root.

## Open it in a browser, not with curl

`curl` only proves the server responds. Open `http://<name>.eae.localhost/tool/s/`
in the chrome-headless skill (`chrome-ctl start`, then `agent-browser`), click
through the change and screenshot it. Stop Chrome when you're done.

## Spawning and managing worktrees from inside the sandbox

Agents in `pi-sandbox` can run `workmux` directly — spawn worktrees, watch other
agents, send them prompts — but the `workmux` on the sandbox PATH is **not** the
real CLI. It is a shim that forwards to a host-side daemon (`workmux-ctl`),
because workmux drives tmux and tmux access from a sandbox is a host-shell
escape in one line (`tmux send-keys` into any unsandboxed pane). The shim and
the daemon live in the `~/nix` sandbox configuration, not in this repository.

From inside the sandbox it looks like the normal CLI:

```sh
workmux add my-feature --prompt "do the thing"   # worktree + tmux window, agent inside
workmux ls | status | wait | send | capture | close | rm | merge | rebase
```

Refused by design: `run` (arbitrary command in an unsandboxed pane),
`setup`/`claude`/`config`/`sandbox`/`update`/`dashboard`/`sidebar`, unknown
commands and flags, cross-project `project:handle` targets, and `rm`/`merge` of
worktrees that were not created through the bridge. Hooks (`post_create`, i.e.
`nix run .#worktree-setup`) execute host-side and are opt-in via `ALLOW_HOOKS`
in `~/.sandbox/workmux/policy.env` (nix-managed, default 1).

The project's `.workmux.yaml` is **pinned when pi-sandbox starts**: pane
commands and hooks come from that copy, so after editing it on the host run
`workmux-ctl reload`; an edit made inside the sandbox is deliberately ignored
(otherwise a repo write would become host code execution).

Host-side ops: `workmux-ctl status` (socket, resolved workmux, policy, live
sessions), `workmux-ctl reload`, and `~/.sandbox/workmux/audit.log` — every
request with its argv, cwd, injected flags and exit code.

## Deploying

`nix run .#deploy -- <env> <app>…` is the only way anything is deployed;
`all` covers every app. `environments/<env>.json` is the single source for each
environment's settings and hosts, rendered from its `.example.json` template
by `deploy/env-file.sh` and gitignored. `nix run .#provision -- --check
staging`
reports drift from them and exits 3 when there is any. The workers image is
built and pushed by Fly's remote builders from `workers/Dockerfile`, so no
cross-compiling happens here. Details in `deploy/README.md`.

## Gotchas

- Every app's version is the last commit touching its directory, so a commit
  elsewhere leaves its Worker alone.
- Website changes (`website/`) are **not** watched: only `tool/src`,
  `tool/stylesheets`, `tool/views`, `locales` and `admin/src` are rebuilt by
  the watcher. Run `bmake` in `website/` after edits. `common/` and `login/`
  have no build — the dev-server serves their working copies at `/common/` and
  `/login/`.
- If a build breaks and the watcher stops picking up changes, fix it and then
  **restart your dev-server** — the watcher won't recover on its own. While it
  is broken, run `bmake` directly in the affected app (`tool/`, `admin/` or
  `website/`) and read the error.
- `curl http://<name>.eae.localhost/` returning `000` almost always means the
  **main** checkout's dev-server is down, not the worktree's. A worktree with no
  dev-server shows a 404 saying "no dev-server running for worktree '<name>'".
- `*.eae.localhost` needs local dnsmasq + `/etc/resolver/localhost` to resolve
  via system DNS; Chrome and puppeteer resolve `*.localhost` to loopback on
  their own, so browser testing works even when `curl` doesn't.
- A worktree named `test*` or `dev*` can trip a `window.BASE` heuristic in
  `tool/views/head.tmpl` meant for staging hosts, doubling built links
  (`/tool/tool/a/...`). That hostname regex is the first place to look.

## Troubleshooting

| Symptom                                   | Fix                                                                                                       |
| ----------------------------------------- | --------------------------------------------------------------------------------------------------------- |
| Binary "not on PATH" though it's installed | it ran in a separate Bash call from `nix develop` — use `nix develop --command <cmd>` as one call         |
| `/tmp/eae-dev-<name>.sock` missing         | yours to start — see "Worktree dev-server: you own it" (one command starts it and Paver's)                 |
| Paver action fails with a socket error     | `paver/paver` isn't built in this worktree (gitignored): `nix develop ../.. --command make -C paver build`, then restart the dev-server |
| `kill $(cat /tmp/eae-dev-<name>.pid)` does nothing | a wrapper-subshell pid — `fuser -u /tmp/eae-dev-<name>.sock` for the real holder, kill it, `rm -f` both sockets |
| `workmux: command not found` in a sandbox  | the shim isn't installed — apply the `~/nix` bridge patch and rebuild, then start a fresh pi-sandbox; if it persists, that project's devShell ships its own `workmux`, which shadows the shim |
| `workmux: no workmux bridge in this environment` | `workmux` was run outside pi-sandbox, or the host daemon is down — `workmux-ctl status` on the host |
| `workmux add` refused: "`.workmux.yaml` was modified since this pi-sandbox started" | the config is pinned at launch; review the edit on the host and run `workmux-ctl reload` |
| `workmux: this directory is not part of a live pi-sandbox session` | registering happens at pi-sandbox launch — restart the agent in that checkout |
