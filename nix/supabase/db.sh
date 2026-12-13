export DB_PLATFORM="${DB_PLATFORM:-$(command -v supabase-platform)}"
dir=$PWD
until [ -f "$dir/database/flake.nix" ] || [ -f "$dir/nix/db.sh" ] || [ "$dir" = / ]; do
  dir=$(dirname "$dir")
done
if [ -f "$dir/nix/db.sh" ]; then
  flake=$dir
elif [ -f "$dir/database/flake.nix" ]; then
  flake=$dir/database
else
  echo "db: no EAE checkout at or above $PWD" >&2
  exit 1
fi
exec nix --extra-experimental-features 'nix-command flakes' run "$flake#db" -- "$@"
