# Running and browsing this checkout

This directory is either the main EAE checkout or a `workmux` worktree
(created with `workmux add <name>`).

**Use the `run-eae` skill** (`.claude/skills/run-eae/SKILL.md`) for how to
detect which one you're in, start the right services, and open it in a real
browser. If a `WORKTREE.md` file exists here, read that too — it has this
worktree's exact name/URL pre-filled.

Quick reference if you can't load the skill: main checkout serves
`http://eae.localhost`; a worktree serves `http://<name>.eae.localhost`,
where `<name>` is the contents of `.worktree` in this directory. Both
require the main checkout's dev-server running, and a worktree additionally
needs its own. Start each with a single Bash call (a separate `nix develop`
call first won't work — shell state doesn't persist between tool calls):
`nix develop --command run` (main, background) /
`nix develop --command run-worktree` (worktree, background).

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
