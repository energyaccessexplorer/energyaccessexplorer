# workmux post_create hook: nix run avoids an npm install before the COW copy.
set -eu

: "${WM_HANDLE:?WM_HANDLE not set — run via workmux}"
MAIN="${WM_PROJECT_ROOT:?WM_PROJECT_ROOT not set — run via workmux}"
WT="${WM_WORKTREE_PATH:-$PWD}"

cd "$WT"

NAME=$(printf '%s' "$WM_HANDLE" | tr -c 'A-Za-z0-9_-' '-')

if [ ! -e website/.git ]; then
  rmdir website 2>/dev/null || true
  git -C "$MAIN/website" worktree add -b "$WM_HANDLE" "$WT/website" \
    || git -C "$MAIN/website" worktree add "$WT/website" "$WM_HANDLE"
fi

# COW-copy a path only when it exists in the main checkout and is absent here.
cow() {
  local src="$MAIN/$1"
  local dst="$WT/$1"
  [ -e "$src" ] || return 0
  [ -e "$dst" ] && return 0
  mkdir -p "$(dirname "$dst")"
  cp -R --reflink=auto "$src" "$dst"
  echo "[worktree-setup] COW-copied $1"
}

cow node_modules
cow tool/node_modules
cow admin/node_modules
cow tool/dist
cow admin/dist
cow website/dist
cow tool/.env
cow admin/.env
cow website/.env
cow cache
cow ea-private.jwk
cow ea-public.pem
cow ea.jwk
cow paver/paver-buckets.json

printf '%s\n' "$NAME" > .worktree

cat > WORKTREE.md <<'EOF'
# Worktree: __NAME__

Your test URL: **http://__NAME__.eae.localhost**

Branch "__NAME__", here and in the website submodule. Postgres and
Departer run shared from the main checkout; Paver runs its own dedicated instance for this worktree (its own
socket, named after the worktree).

Use the `run-eae` skill (`.claude/skills/run-eae/SKILL.md`) for how to
start the dev-server(s) and open this URL in a real browser (Claude:
claude-in-chrome; Kimi: kimi-webbridge) — same steps for every worktree,
just with __NAME__ as your subdomain. See AGENTS.md for the generic
overview and gotchas.

No pane runs this worktree's dev-server: you start and restart it yourself —
see "Worktree dev-server: you own it" in AGENTS.md before browsing your URL.
EOF
sed -i.bak "s/__NAME__/$NAME/g" WORKTREE.md && rm -f WORKTREE.md.bak

echo ""
echo "[worktree-setup] Worktree '$NAME' ready."
echo "[worktree-setup]   URL: http://$NAME.eae.localhost"
