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
