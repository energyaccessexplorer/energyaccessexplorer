# Running and browsing this checkout

This directory is either the main EAE checkout or a `workmux` worktree
(created with `workmux add <name>`). Paths below are relative to the repo
root — same layout in both.

## Detect where you are and your URL — one command, no exploration needed

```sh
if [ -f WORKTREE.md ]; then cat WORKTREE.md; elif [ -f .worktree ]; then echo "worktree: $(cat .worktree) -> http://$(cat .worktree).eae.localhost"; else echo "main checkout -> http://eae.localhost"; fi
```

If `WORKTREE.md` exists, it already has the worktree's name/URL and full
instructions pre-filled — read it and skip most of the rest of this file.
Otherwise the one-liner above tells you: main checkout (`http://eae.localhost`)
or a worktree (`http://<name>.eae.localhost`).

## Make sure services are running

**Important: each Bash tool call is a fresh shell — shell state (env, cwd
changes, an active `nix develop` subshell) does not carry over to the next
call.** Never run `nix develop` alone in one call and a project command
(`run`, `run-worktree`, `psql`, `bmake`...) in a separate call — the second
call won't have any of the devShell's PATH and will fail to find them (this
is exactly what "psql/bmake not found, binary exists in the nix store but
isn't on PATH" means — not a missing install, just a fresh shell). Always
use the single-shot form: `nix develop --command <cmd> [args...]`.

**Sandboxed agent runtimes (e.g. Claude Code's sandbox) may already have the
whole devShell on `PATH`** — `run`, `psql`, `bmake`, `database`, `jira-*`,
etc. — injected outside of `nix develop`, and `nix develop` itself can fail
there (e.g. `error: creating directory '~/.cache/nix': Operation not
permitted`). If a bare command (`jira-list`, `psql -h ...`, `run`) works
without `nix develop --command`, just use it directly — don't burn calls
retrying `nix develop` variants. Check with `which <cmd>` first if unsure;
fall back to `nix develop --command <cmd>` only if the bare command isn't
found.

**Shared services** (Postgres, PostgREST, Departer) run only in the **main
checkout**, on fixed `/tmp/*.sock` unix sockets, and are used by every
worktree. Paver is the exception — each worktree runs its own dedicated
instance (own socket, named after the worktree) alongside its dev-server, so
worktree-local paver changes don't leak into other worktrees; the main
checkout's Paver still runs on the fixed socket. Check the shared ones:

```sh
ls /tmp/eae-pgrest.sock /tmp/departer-server.sock /tmp/eae-postgres 2>&1
```

If missing, start them from the **main checkout** — this is a long-running
foreground process, run it in the background:

```sh
nix develop --command run   # run_in_background: true
```

**This checkout's dev-server** — the one that actually serves your URL:

- **Main checkout**: part of `run` above (it also proxies every worktree's
  subdomain — it must be running for *any* `*.eae.localhost` URL to resolve,
  including your own worktree's).
- **Worktree**: yours to run. See below.

### Worktree dev-server: you own it

A worktree's `workmux` window holds **one pane: you** — nothing starts
`run-worktree` for you. That is deliberate: owning the process is what lets you
restart it when a broken build wedges the watcher (the old separate-pane setup
left you no handle on it).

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
  itself — put a `cd … &&` in front and `$!` is a wrapper subshell, so `kill`
  on it silently does nothing while the dev server keeps running.
- `nix develop --command run-worktree` if it isn't on `PATH`.
- Dev server and Paver both log to `/tmp/eae-dev-<name>.log` (Paver lines are
  prefixed `PAVER:`) — `tail -50` it instead of guessing at a 500.
- `pgrep`/`ps` are blocked in the sandbox; `fuser` is not.
- Never leave two dev servers racing for one socket; check
  `ls /tmp/eae-dev-*.sock /tmp/paver-server-*.sock` before restarting.

**Paver needs its binary built once per worktree** — `paver/paver` is
gitignored, and `worktree-setup` never builds it. Check first (`ls paver/paver`); only build if it's missing:
```sh
nix develop ../.. --command make -C paver build
```
(run from the worktree root; ignore a trailing `envsubst: command not found`
error — that's the unrelated `paver.service` templating step, the binary is
already built by then). Skip this entirely if `paver/paver` already exists —
no need to rebuild on every run.

**One-off DB queries** (e.g. looking up a login email) — single-shot, no
interactive REPL:

```sh
nix develop --command psql -h /tmp/eae-postgres -U maca -d eae -t -c "SELECT email FROM users LIMIT 5"
```

Postgres's socket is `/tmp/eae-postgres` (not under `data/postgres` in the
main checkout) specifically so it's reachable — it's the same reasoning as
the other three services' `/tmp/*.sock` paths.

## Open it in a real browser (the actual test) — don't stop at curl

`curl` only proves the server responds; it does not test the feature. Drive
a real browser:

- **Claude**: `claude-in-chrome` MCP tools —
  `ToolSearch: select:mcp__claude-in-chrome__tabs_context_mcp,mcp__claude-in-chrome__navigate,mcp__claude-in-chrome__computer,mcp__claude-in-chrome__read_page,mcp__claude-in-chrome__find`,
  then `tabs_context_mcp (createIfEmpty: true)`, `navigate
  url="http://<name-or-eae>.eae.localhost/tool/s/" tabId=<from context>`,
  `computer action="screenshot" tabId=<same>`.
- **Kimi**: `kimi-webbridge` — navigate to the same URL, no other changes
  needed, same shared backend.

Verified sequence (Claude): navigated a workmux worktree subdomain
(`http://test2.eae.localhost/tool/s/`), screenshotted it, used `find` to
locate a link element, clicked it, and confirmed the resulting page.

## Spawning and managing worktrees from inside the sandbox

Agents in `pi-sandbox` can run `workmux` directly — spawn worktrees, watch
other agents, send them prompts — but the `workmux` on the sandbox PATH is
**not** the real CLI. It is a shim that forwards to a host-side daemon
(`workmux-ctl`), because workmux drives tmux and tmux access from a sandbox is
a host-shell escape in one line (`tmux send-keys` into any unsandboxed pane).
See `notes/workmux-bridge/README.md`; the `~/nix` half is applied from
`notes/workmux-bridge/workmux-bridge.patch` (see that README for the apply
steps and the mandatory `git add` — Nix reads the git tree).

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

## Gotchas

- Bash tool calls don't share shell state — see the note above. This is
  the #1 cause of "binary exists in the nix store but isn't on PATH."
- `curl http://<name>.eae.localhost/` returning `000`/connection refused
  almost always means the **main** dev-server isn't running, not the
  worktree's — check that first.
- A worktree's dev-server not up yet shows as a 404 from the main
  dev-server's router with an explicit "no dev-server running for worktree
  '<name>'" message — that's expected; start it yourself (see "Worktree
  dev-server: you own it" above).
- Website changes (`website/`) are **not** watched/rebuilt automatically —
  only `tool/src`, `tool/stylesheets`, `tool/views`, and `admin/src` are.
  Rebuild website manually (`bmake` in `website/`) after edits. `common/` and
  `login/` have no build: the dev-server serves their working copies at
  `/common/` and `/login/`.
- If a build breaks and the watcher stops picking up changes, fix it and
  then **restart your dev-server** (see "Worktree dev-server: you own it"
  above) — the watcher won't recover on its own, and in a worktree restarting
  it is entirely in your hands. While the build is broken, run `bmake`
  directly in the affected app (`tool/`, `admin/`, or `website/`; you
  are already inside `nix develop`), read the error, fix it, and re-run
  `bmake` — repeat until it builds clean.
- `*.eae.localhost` needs a local dnsmasq + `/etc/resolver/localhost` setup
  to resolve via system DNS; Chrome/puppeteer resolve `*.localhost` to
  loopback on their own regardless, so browser-driven testing works even if
  `curl`/plain DNS lookups don't.
- A worktree whose name starts with `test` or `dev` can trip a `window.BASE`
  heuristic in `tool/views/head.tmpl` meant for staging hosts, doubling
  built links (e.g. `/tool/tool/a/...`). Already patched for one worktree's
  branch; if you hit doubled `/tool/` in links, that hostname regex is the
  first place to check.

## Troubleshooting

| Symptom | Fix |
|---|---|
| Binary "not on PATH" though it's in the nix store | ran it in a separate Bash call from `nix develop` — use `nix develop --command <cmd>` as one call |
| `/tmp/eae-pgrest.sock` (or departer/eae-postgres) missing | `nix develop --command run` (background) in the **main checkout** |
| `/tmp/paver-server.sock` missing | `nix develop --command run` (background) in the **main checkout** |
| `/tmp/eae-dev-<name>.sock` or `/tmp/paver-server-<name>.sock` missing | in a worktree they're yours to start — see "Worktree dev-server: you own it" above (one command starts both) |
| Subdomain 404 with "no dev-server running for worktree" | that worktree's dev-server isn't up — start it; a 404 for *every* subdomain means the main checkout's `run` is down instead |
| Paver-backed action fails immediately ("Paver socket connection failed"), even though the log said "Paver started with PID: ..." | `paver/paver` binary doesn't exist in this worktree (gitignored, never built by `worktree-setup`) — build it once: `nix develop ../.. --command make -C paver build`, then restart the dev-server (`kill $(cat /tmp/eae-dev-<name>.pid)`, start it again) |
| `kill $(cat /tmp/eae-dev-<name>.pid)` does nothing (sockets still there, log never says "Stopping…") | you recorded a wrapper-subshell pid — the launcher had a `cd … &&` in front of `nohup run-worktree`. `fuser -u /tmp/eae-dev-<name>.sock` for the real holder, kill it, `rm -f` both sockets |
| Links doubled (`/tool/tool/...`) | see `window.BASE` gotcha above |
| `workmux: command not found` inside a sandbox | the shim isn't installed yet — apply the `~/nix` bridge patch and rebuild, then start a fresh pi-sandbox (see the workmux section above); if it persists, that project's devShell ships its own `workmux`, which is prepended to the sandbox PATH and shadows the shim |
| `workmux: no workmux bridge in this environment` | `workmux` was run outside pi-sandbox (host: use the real CLI), or the host daemon is down — `workmux-ctl status` on the host |
| `workmux add` refused: "`.workmux.yaml` was modified since this pi-sandbox started" | the config is pinned at launch; review the edit on the host and run `workmux-ctl reload` there |
| `workmux: this directory is not part of a live pi-sandbox session` | registering happens at pi-sandbox launch — restart the agent in that checkout |

## Database access

PostgreSQL is shared across the main checkout and all worktrees — there is
only one instance. The unix socket is at `/tmp/eae-postgres`.

Connect with:
- `nix develop --command database` — interactive psql shell (recommended)
- `nix develop --command psql -d eae` — one-off psql inside nix
- `psql --host=/tmp/eae-postgres -d eae` — if already inside `nix develop`

`PGHOST` and `PGDATABASE` are set automatically inside `nix develop`.
Never run `run-postgres` from a worktree — it manages the shared instance
and should only be started from the main checkout.

The `eae` database holds the self-hosted schema (frozen at database revision
`23e0714`). Schema work for Supabase goes through `db` (see
`database/README.md`): edit `database/sql/`, then `db migration new <name>`;
it works on a separate `eae_supabase` database and creates Supabase's API
roles on the shared cluster the first time it runs.

## Local Supabase (Auth, Storage, PostgREST)

The apps log in through Supabase Auth and read objects from Supabase
Storage. `run-supabase` runs the same services the Supabase CLI's
`supabase start` does, natively and without Docker, against `eae_supabase` on
the shared cluster: Auth on `127.0.0.1:54331`, Storage on `:54332` (file
backend in `data/supabase/storage`), PostgREST on `:54333`. One stack serves
every checkout; start it once, in the background:

```sh
nohup run-supabase </dev/null > /tmp/eae-supabase.log 2>&1 &
echo $! > /tmp/eae-supabase.pid
```

The first start creates `eae_supabase` (`supabase-platform`, then
`db migration up`) and writes `data/supabase/keys.env` (anon and service-role
keys, Storage's S3 credentials) and `data/supabase/paver-buckets.json`;
both are kept across restarts.

- `migrate-infra local db` replaces `eae_supabase`'s data with the local `eae`
  database's (checked table by table), consolidates users whose emails differ
  only in case (keeping the highest-privilege row; see
  `database/scripts/dedupe-users.sql`), and gives every user an Auth account
  with the same id, password `eae-local-dev` and `app_metadata.role` from
  `public.users.role`. `migrate-infra local repave` and `… originals` move
  the datasets' processed files and unpaved originals into local Storage, as
  `staging` and `production` do for those projects; they need the main
  checkout's dev-server, the gateway.
- Outbound email (password resets and the like) lands in the sink on
  `127.0.0.1:54334`, appended to `data/supabase/mailbox.mbox` — a plain mbox;
  nothing leaves the machine.
- Auth's email subjects and bodies are built from
  `nix/supabase/mail-templates/` (`<email>.html` plus `strings.csv`, one
  column per locale; the first is the fallback). Each email picks its language
  from the user's `user_metadata.locale`, which the website records at sign-up,
  login and password change. `nix build .#mail-templates` checks every
  template by rendering it and writes `preview/` (each email per locale);
  `run-supabase` serves them to local Auth. Hosted projects get them with
  `mail-templates diff <ref>` / `mail-templates push <ref>`
  (`SUPABASE_ACCESS_TOKEN` with Auth config and Project settings, read and
  write); edit them here, not in the dashboard.
- Local Auth confirms sign-ups on its own; hosted projects email a
  confirmation link first. Start `run-supabase` with
  `GOTRUE_MAILER_AUTOCONFIRM=false` to go through that path locally.

The dev-server is the gateway: `/auth/v1`, `/storage/v1` and `/rest/v1`
(and `/api`) reach the three services, and served pages get the local URL and
anon key in place of the production project's. Objects the apps request from
`wri-public-data` or `energyaccess-storage` on S3 are served from the
Storage bucket of the same name, fetched from S3 on first request. Local
paver writes to Storage through `data/supabase/paver-buckets.json`, never
to AWS.

## Jira

Look up tickets (project EAE, https://gfw.atlassian.net) from the terminal:

- `jira-list` — tickets assigned to you, sorted by most recently updated.
- `jira-view <TICKET-KEY>` — prints a ticket's description/comments and
  downloads any attachments to `jira-attachments/<TICKET-KEY>/` in the repo
  root (gitignored).
- `jira-work <TICKET-KEY>` — pulls the ticket and hands it to
  `workmux add <lowercased-key> --prompt "..."` to start a worktree + agent
  pane already briefed on it.
- `jira-figma <TICKET-KEY>` — downloads any Figma designs linked on the
  ticket to `jira-attachments/<TICKET-KEY>/figma/` (gitignored): a rendered
  PNG plus the raw node JSON (frame/text layer structure) for each linked
  node. Figma links live in Jira's separate "remote links" API, not the
  description or attachments `jira-view` covers, so `jira-view` alone won't
  show them.

Ticket keys look like `EAE-360`; case doesn't matter. These are flake
commands — same rules as above: try the bare command first (`jira-list`),
it's very likely already on `PATH` in a sandboxed runtime; fall back to a
single-shot `nix develop --command jira-list` (never a separate `nix
develop` call first) only if it isn't found.

`JIRA_API_TOKEN` and `JIRA_LOGIN_EMAIL` come from the environment if already
set (the sandbox runtime injects these, along with `JIRA_CONFIG_FILE` since
`jira`'s own config can't live under `~/.config` in the sandbox); otherwise
the wrappers fall back to `pass show eae.atlassian.com/jira-token` / `pass
show eae.atlassian.com/login-email` for a human in their own terminal. The
token must be a **classic** API token — the "with scopes" variant fails
Basic Auth against `gfw.atlassian.net/rest/api/*` with a generic 401.

`jira-figma` additionally needs `FIGMA_API_TOKEN`, which comes from the
environment if already set (same pattern as `JIRA_API_TOKEN` above);
otherwise it falls back to `pass show
figma.com/eae@macario.fastmail.com/token` for a human in their own
terminal. It's a personal access token generated at Figma → Settings →
Security → Personal access tokens (`File content: Read-only` scope is
enough).

# Backfill translations

Translate every missing French (`fr`) and Simplified Chinese (`zh`) string
in the EAE database, reusing existing DB translations as a cache so identical
English text is never translated twice.

## Database schema to process

Process one `(table, source expression, translations column, locale)`
combination at a time, in this order:

1. `datasets` — `coalesce(name_long, name)` → `name_long_translations`
2. `datasets` — `metadata->>'description'` → `description_translations`
3. `datasets` — `metadata->>'cautions'` → `cautions_translations`
4. `datasets` — `metadata->>'sources'` → `sources_translations`
5. `datasets` — `metadata->>'license'` → `license_translations`
6. `datasets` — `metadata->>'suggested_citation'` → `suggested_citation_translations`
7. `categories` — `name_long` → `name_long_translations`
8. `categories` — `description` → `description_translations`

For each combination, process both `fr` and `zh`.

## Tools

All tools are `python3 scripts/translation_backfill_tools.py ...` run from the
project root. The script expects `PGPASSWORD` to be available in the
environment. Example DSN:
`host=127.0.0.1 port=5433 dbname=eae user=eae`.

### List missing rows

```bash
python3 scripts/translation_backfill_tools.py missing \
  --dsn "host=127.0.0.1 port=5433 dbname=eae user=eae" \
  --table datasets \
  --source-expr "coalesce(name_long, name)" \
  --translations-col name_long_translations \
  --locale zh
```

Output: `[{"id": "...", "source_text": "..."}, ...]`

### Query an existing translation (cache lookup)

```bash
python3 scripts/translation_backfill_tools.py query \
  --dsn "host=127.0.0.1 port=5433 dbname=eae user=eae" \
  --table datasets \
  --source-expr "coalesce(name_long, name)" \
  --translations-col name_long_translations \
  --source-text "Wind speed at 100 meters" \
  --locale zh
```

Output: `{"found": true, "translation": "..."}` or
`{"found": false, "translation": null}`.

### Persist one translation

```bash
python3 scripts/translation_backfill_tools.py persist \
  --dsn "host=127.0.0.1 port=5433 dbname=eae user=eae" \
  --table datasets \
  --translations-col name_long_translations \
  --id <uuid> \
  --locale zh \
  --translated "翻译文本"
```

Output: `{"ok": true}` or `{"ok": false, "error": "..."}`.

### Persist a batch

```bash
printf '%s' '[{"id": "...", "translated": "..."}, ...]' | \
python3 scripts/translation_backfill_tools.py persist-batch \
  --dsn "host=127.0.0.1 port=5433 dbname=eae user=eae" \
  --table datasets \
  --translations-col name_long_translations \
  --locale zh
```

Output: `{"ok": N, "failed": [...], "total": N}`.

## Workflow

1. **List missing rows** with `missing` for one combination.
2. **Translate and persist.** For small batches, translate each row yourself:
   check `query` first, then translate if not cached, then `persist` or
   `persist-batch`. For large batches, delegate to coding sub-agents in
   chunks of up to 50 rows; give each sub-agent this exact workflow.
3. **Verify.** Re-run `missing` for the same combination. If rows remain,
   repeat.

## Translation rules

- `fr` = French; `zh` = Simplified Chinese.
- Preserve formatting (line breaks, lists, numbering).
- Translate the complete text; do not summarize, shorten, or omit anything.
- Keep proper nouns, place names, acronyms, and brand names untranslated.
- Use domain-appropriate terminology (e.g. "nighttime lights" means
  satellite imagery, not lamps).
- Output only the translation, with no commentary or preamble.

## Dry-run mode

To preview translations without writing to the database, add `--dry-run` to
any `persist` or `persist-batch` call. In this mode no `UPDATE` is executed.
Use dry-run for the first few rows of any new checkout or after workflow
changes; rerun without `--dry-run` once the translations look good.

## Safety and progress

- This workflow writes to the database. On the first run in any checkout, do
  a small dry-run (e.g. `--limit 5`), review the translations, then persist.
- If a tool returns JSON with an `error` key, stop and report it; do not
  retry blindly. A common cause is the DB tunnel being down.
- Each `persist` is a single-row UPDATE, so partial failures leave
  already-committed rows intact.
- After each batch finishes, print a one-line summary such as:
  `datasets.name_long_translations [zh]: 200 done, 0 failed, 1069 remaining`.
