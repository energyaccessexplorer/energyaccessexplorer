#!/usr/bin/env bash
# Builds the offline export kit served by admin: the runme binaries for every
# export platform plus the offline website and tool. Everything comes from the
# monorepo trees passed in, never from a checkout or a git remote.
#
# usage: offroad.sh <offroad src> <common src> <website src> <tool src> <locales src> <kit dir> <work dir>
#
# The kit holds build/ (website and tool) and runme-linux, runme-windows.exe and
# runme-darwin. Exported data is never part of it.
#
# EAE_KIT_CACHE, when set, holds component artifacts keyed by their exact build
# inputs: runme by the offroad tree and Go version, website by the website and
# common trees and offroad's website files, tool by the tool tree and offroad's
# tool.mk and the shared locales tree. EAE_DEPS_CACHE remains only a cache of
# fetched dependency files.

set -euo pipefail

offroad_src=$1
common_src=$2
website_src=$3
tool_src=$4
locales_src=$5
kit=$6
work=$7
kit_cache=${EAE_KIT_CACHE:-}

note() {
  printf 'offroad.sh: %s\n' "$*" >&2
}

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

tree_hash() {
  local dir=$1
  (
    cd "$dir" || exit 1
    find . ! -path './.git/*' \( -type f -o -type l \) -print0 |
      LC_ALL=C sort -z |
      while IFS= read -r -d '' file; do
        if [ -L "$file" ]; then
          printf 'l\0%s\0%s\0' "$file" "$(readlink "$file")"
        else
          mode=$(stat -c '%a' "$file" 2>/dev/null || stat -f '%Lp' "$file")
          printf 'f\0%s\0%s\0%s\0' "$file" "$mode" "$(sha256sum -- "$file" | cut -d' ' -f1)"
        fi
      done |
      sha256sum | cut -d' ' -f1
  )
}

file_hash() {
  sha256sum -- "$1" | cut -d' ' -f1
}

key_hash() {
  printf '%s\0' "$@" | sha256sum | cut -d' ' -f1
}

cache_take() {
  local kind=$1 key=$2 dest=$3 entry
  [ -n "$kit_cache" ] || return 1
  entry="$kit_cache/$kind/$key"
  if [ -f "$entry/.complete" ]; then
    mkdir -p "$dest"
    rsync -a "$entry/files/" "$dest/"
    note "$kind: cache hit ($key)"
    return 0
  fi
  note "$kind: cache miss ($key)"
  return 1
}

cache_put() {
  local kind=$1 key=$2 src=$3 root entry tmp
  [ -n "$kit_cache" ] || return 0
  root="$kit_cache/$kind"
  entry="$root/$key"
  [ -f "$entry/.complete" ] && return 0
  mkdir -p "$root"
  tmp="$root/.tmp-$key-$$"
  rm -rf "$tmp"
  mkdir -p "$tmp/files"
  rsync -a "$src/" "$tmp/files/"
  : >"$tmp/.complete"
  rm -rf "$entry"
  mv "$tmp" "$entry" || rm -rf "$tmp"
}

build_runme() {
  local dest=$1 key target binary
  key=$(key_hash \
    runme-v1 "$(file_hash "${BASH_SOURCE[0]}")" "$(tree_hash "$offroad_src")" \
    "$(go version)" 'CGO_ENABLED=0 GOOS=linux,windows,darwin GOARCH=amd64 go build -trimpath -ldflags -s -w .')
  if cache_take runme "$key" "$dest"; then return 0; fi
  mkdir -p "$dest"
  # The export program runs on the user's machine, without our C libraries.
  for target in linux windows darwin; do
    binary="$dest/runme-$target"
    [ "$target" = windows ] && binary="$binary.exe"
    CGO_ENABLED=0 GOOS="$target" GOARCH=amd64 \
      go build -C "$offroad_src" -trimpath -ldflags '-s -w' -o "$binary" .
  done
  cache_put runme "$key" "$dest"
}

build_site() {
  local dest=$1 key
  key=$(key_hash \
    site-v1 "$(file_hash "${BASH_SOURCE[0]}")" \
    "$(tree_hash "$website_src")" "$(tree_hash "$common_src")" \
    "$(file_hash "$offroad_src/website.mk")" \
    "$(file_hash "$offroad_src/website.diff")" \
    "$(file_hash "$offroad_src/images.sh")" \
    "$(go version)")
  if cache_take site "$key" "$dest"; then return 0; fi
  mkdir -p "$dest" "$work/website"
  rsync -a --exclude .git "$website_src/" "$work/website/"
  cp "$offroad_src/website.mk" "$work/website/.env"
  patch -p1 --batch --forward --silent -d "$work/website" < "$offroad_src/website.diff"
  deps_restore offline-website "$work/website/assets/lib"
  (cd "$work/website" && bmake build)
  deps_keep offline-website "$work/website/assets/lib"
  cp -R "$work/website/dist/." "$dest/"
  cp -R "$work/website/assets/lib" "$dest/"
  mkdir -p "$dest/common"
  rsync -a "$common_src/assets/" "$dest/common/assets/"
  # Tool views still use root-relative /stylesheets, /javascripts, /images and /lib URLs.
  rsync -a "$common_src/assets/." "$dest/"

  (cd "$kit" && sh "$offroad_src/images.sh")
  rm -rf "$kit/logos" "$kit/photos"
  cache_put site "$key" "$dest"
}

build_tool() {
  local dest=$1 key stamp
  key=$(key_hash \
    tool-v1 "$(file_hash "${BASH_SOURCE[0]}")" "$(tree_hash "$tool_src")" \
    "$(tree_hash "$locales_src")" \
    "$(file_hash "$offroad_src/tool.mk")" \
    "$(go version)" "$(node --version)" "$(tsc --version)")
  if cache_take tool "$key" "$dest"; then return 0; fi
  mkdir -p "$dest" "$work/tool" "$work/locales"
  rsync -a --exclude .git "$tool_src/" "$work/tool/"
  rsync -a --exclude .git "$locales_src/" "$work/locales/"
  cp "$offroad_src/tool.mk" "$work/tool/.env"
  patch -p1 --batch --forward --silent -d "$work/tool" < "$tool_src/offroad.diff"
  deps_restore offline-tool "$work/tool/dist/lib"
  # A source-derived stamp keeps a rebuild byte-equivalent to a cache entry.
  seconds=$((946684800 + 0x${key:0:8} % 3155760000))
  stamp=$(date -u -d "@$seconds" +'%Y-%m-%d--%T' 2>/dev/null ||
    date -u -r "$seconds" +'%Y-%m-%d--%T')
  (cd "$work/tool" && bmake reconfig env=local && bmake "TIMESTAMP=$stamp" deps build)
  deps_keep offline-tool "$work/tool/dist/lib"
  cp -R "$work/tool/dist/." "$dest/"
  cache_put tool "$key" "$dest"
}

mkdir -p "$kit" "$work"

runme_dir="$work/runme"
build_runme "$runme_dir"
cp -R "$runme_dir/." "$kit/"
build_site "$kit/build"
build_tool "$kit/build/tool"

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
