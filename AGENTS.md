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

- Main checkout: part of `run` above (also proxies every worktree's subdomain
  — it must be running for *any* `*.eae.localhost` URL to resolve, including
  your own worktree's).
- Worktree: `nix develop --command run-worktree` (also long-running — run in
  background; refuses to run outside a worktree; listens on
  `/tmp/eae-dev-<name>.sock`; also starts this worktree's own Paver on
  `/tmp/paver-server-<name>.sock`).

```sh
ls /tmp/eae-dev-*.sock /tmp/paver-server-*.sock 2>&1   # confirms which worktree dev-servers (and their Pavers) are up
```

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

## Gotchas

- Bash tool calls don't share shell state — see the note above. This is
  the #1 cause of "binary exists in the nix store but isn't on PATH."
- `curl http://<name>.eae.localhost/` returning `000`/connection refused
  almost always means the **main** dev-server isn't running, not the
  worktree's — check that first.
- A worktree's dev-server not up yet shows as a 404 from the main
  dev-server's router with an explicit "no dev-server running for worktree
  '<name>'" message — that's expected, just run `run-worktree` there.
- Website changes (`website/`) are **not** watched/rebuilt automatically —
  only `tool/src`, `tool/stylesheets`, `tool/views`, and `admin/src` are.
  Rebuild website manually (`bmake` in `website/`) after edits.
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
| `/tmp/eae-dev-<name>.sock` or `/tmp/paver-server-<name>.sock` missing | `nix develop --command run-worktree` (background) in that worktree — starts both |
| Subdomain 404 with "no dev-server running for worktree" | that worktree's `run-worktree` isn't up yet |
| Links doubled (`/tool/tool/...`) | see `window.BASE` gotcha above |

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

## Jira

Look up tickets (project EAE, https://gfw.atlassian.net) from the terminal:

- `jira-list` — tickets assigned to you, sorted by most recently updated.
- `jira-view <TICKET-KEY>` — prints a ticket's description/comments and
  downloads any attachments to `jira-attachments/<TICKET-KEY>/` in the repo
  root (gitignored).
- `jira-work <TICKET-KEY>` — pulls the ticket and hands it to
  `workmux add <lowercased-key> --prompt "..."` to start a worktree + agent
  pane already briefed on it.

Ticket keys look like `EAE-360`; case doesn't matter. Run these the same way
as other flake commands — single-shot `nix develop --command jira-list`, not
a separate `nix develop` call first (see the shell-state note above).

`JIRA_API_TOKEN` and `JIRA_LOGIN_EMAIL` come from the environment if already
set (the sandbox runtime injects these, along with `JIRA_CONFIG_FILE` since
`jira`'s own config can't live under `~/.config` in the sandbox); otherwise
the wrappers fall back to `pass show eae.atlassian.com/jira-token` / `pass
show eae.atlassian.com/login-email` for a human in their own terminal. The
token must be a **classic** API token — the "with scopes" variant fails
Basic Auth against `gfw.atlassian.net/rest/api/*` with a generic 401.
