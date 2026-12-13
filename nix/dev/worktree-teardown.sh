set -eu
MAIN="${WM_PROJECT_ROOT:?WM_PROJECT_ROOT not set — run via workmux}"
WT="${WM_WORKTREE_PATH:-$PWD}"
HANDLE="${WM_HANDLE:-}"

if [ -z "$HANDLE" ]; then
  echo "[worktree-teardown] WM_HANDLE not set, skipping cleanup."
  exit 0
fi

# -d, not -D: a branch with commits merged nowhere stays.
git -C "$MAIN/website" worktree remove --force "$WT/website" 2>/dev/null || true
if git -C "$MAIN/website" branch -d "$HANDLE" 2>/dev/null; then
  echo "[worktree-teardown] Deleted merged branch '$HANDLE' in website"
fi

# The ticket's legacy staging deploy, if any.
TICKET=$(printf '%s' "$HANDLE" | grep -oiE '^eae-[0-9]+' | tr '[:lower:]' '[:upper:]' || true)
if [ -n "$TICKET" ]; then
  if ssh eae-test "if [ -d /var/www/html/pr/$TICKET ]; then rm -rf /var/www/html/pr/$TICKET; echo removed; else echo absent; fi" | grep -q removed; then
    echo "[worktree-teardown] Removed staging deploy for $TICKET from eae-test"
  fi

  # Paver has no removal API; kill the process (if any) then clean both dirs.
  if ssh eae-paver "
    pkill -TERM -f '^/var/www/paver-tickets/$TICKET/paver ' || true
    sleep 2
    pkill -KILL -f '^/var/www/paver-tickets/$TICKET/paver ' || true
    had=0
    [ -d /tmp/paver-staging-orchestrator/$TICKET ] && had=1
    [ -d /var/www/paver-tickets/$TICKET ] && had=1
    rm -rf /tmp/paver-staging-orchestrator/$TICKET /var/www/paver-tickets/$TICKET
    [ \"\$had\" = 1 ] && echo removed || echo absent
  " | grep -q removed; then
    echo "[worktree-teardown] Removed staging paver instance for $TICKET from eae-paver"
  fi
fi
