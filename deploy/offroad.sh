#!/usr/bin/env bash
# Builds the offline export kit served by admin: the runme binaries for every
# export platform plus the offline website and tool. Everything comes from the
# monorepo trees passed in, never from a checkout or a git remote.
#
# usage: offroad.sh <offroad src> <common src> <website src> <tool src> <kit dir> <work dir>
#
# The kit holds build/ (website and tool) and runme-linux, runme-windows.exe and
# runme-darwin. Exported data is never part of it.

set -euo pipefail

offroad_src=$1
common_src=$2
website_src=$3
tool_src=$4
kit=$5
work=$6

deps_restore() {
  [ -n "${EAE_DEPS_CACHE:-}" ] || return 0
  mkdir -p "$EAE_DEPS_CACHE/$1" "$2"
  cp -R "$EAE_DEPS_CACHE/$1/." "$2/" 2>/dev/null || true
}

deps_keep() {
  [ -n "${EAE_DEPS_CACHE:-}" ] || return 0
  mkdir -p "$EAE_DEPS_CACHE/$1" "$2"
  cp -R "$2/." "$EAE_DEPS_CACHE/$1/" 2>/dev/null || true
}

mkdir -p "$kit/build" "$work"

# The export program runs on the user's machine, without our C libraries.
for target in linux windows darwin; do
  binary="$kit/runme-$target"
  [ "$target" = windows ] && binary="$binary.exe"
  CGO_ENABLED=0 GOOS="$target" GOARCH=amd64 \
    go build -C "$offroad_src" -trimpath -ldflags '-s -w' -o "$binary" .
done

rsync -a --exclude .git "$website_src/" "$work/website/"
cp "$offroad_src/website.mk" "$work/website/.env"
patch -p1 --batch --forward --silent -d "$work/website" < "$offroad_src/website.diff"
deps_restore offline-website "$work/website/assets/lib"
(cd "$work/website" && bmake build)
deps_keep offline-website "$work/website/assets/lib"
cp -R "$work/website/dist/." "$kit/build/"
cp -R "$work/website/assets/lib" "$kit/build/"
mkdir -p "$kit/build/common"
rsync -a "$common_src/assets/" "$kit/build/common/assets/"
# Tool views still use root-relative /stylesheets, /javascripts, /images and /lib URLs.
rsync -a "$common_src/assets/." "$kit/build/"

(cd "$kit" && sh "$offroad_src/images.sh")
rm -rf "$kit/logos" "$kit/photos"

rsync -a --exclude .git "$tool_src/" "$work/tool/"
cp "$offroad_src/tool.mk" "$work/tool/.env"
patch -p1 --batch --forward --silent -d "$work/tool" < "$tool_src/offroad.diff"
deps_restore offline-tool "$work/tool/dist/lib"
(cd "$work/tool" && bmake reconfig env=local && bmake deps build)
deps_keep offline-tool "$work/tool/dist/lib"
mkdir -p "$kit/build/tool"
cp -R "$work/tool/dist/." "$kit/build/tool/"

if [ -e "$kit/data" ]; then
  echo "offroad.sh: the kit must not carry data" >&2
  exit 1
fi

files='[]'
size=0
while IFS= read -r file; do
  rel=${file#"$kit/"}
  bytes=$(wc -c < "$file" | tr -d ' ')
  size=$((size + bytes))
  files=$(jq -c --arg path "$rel" --argjson size "$bytes" '. + [{"path": $path, "size": $size}]' <<<"$files")
done < <(find "$kit/build" -type f | LC_ALL=C sort)

jq -n --argjson files "$files" --argjson size "$size" '
  {
    "binaries": {
      "linux": "runme-linux",
      "windows": "runme-windows.exe",
      "darwin": "runme-darwin"
    },
    "files": $files,
    "size": $size
  }' > "$kit/manifest.json"
