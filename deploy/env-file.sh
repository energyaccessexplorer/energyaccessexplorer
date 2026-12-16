#!/usr/bin/env bash
# Renders environments/<environment>.json from environments/<environment>.example.json
# and the process environment, so a deployment's settings come from repository
# variables and the repository holds only the template. See deploy/README.md.
set -euo pipefail

usage() {
  cat >&2 <<'EOF'
usage: deploy/env-file.sh [--check] <environment>

  Renders environments/<environment>.json from its template
  environments/<environment>.example.json, substituting every ${NAME} with the
  value of the environment variable NAME, or the empty string for ${NAME:-}.
  Names unset or empty are all reported and nothing is written.

  --check  render to a temporary file, diff it against the environment file and
           exit 3 on a difference; writes nothing.
EOF
  exit 2
}

die() {
  printf 'eae-env-file: %s\n' "$*" >&2
  exit 1
}

note() {
  printf 'eae-env-file: %s\n' "$*"
}

check=0
environment=""
for arg in "$@"; do
  case $arg in
    --check) check=1 ;;
    -h | --help) usage ;;
    -*) usage ;;
    *)
      [ -z "$environment" ] || usage
      environment=$arg
      ;;
  esac
done
[ -n "$environment" ] || usage
case $environment in
  *[!a-z0-9-]* | "") die "environment names are lower-case letters, digits and dashes: '$environment'" ;;
esac

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
template="$root/environments/${environment}.example.json"
target="$root/environments/${environment}.json"
[ -f "$template" ] || die "no $template"

missing=""
rendered=""

# One pass over the template: a substituted value is never rescanned, so a
# setting holding a literal $ or {placeholder} survives.
render() {
  local text=$1 out="" head rest name value optional
  while [[ $text == *'${'* ]]; do
    head=${text%%'${'*}
    rest=${text#*'${'}
    if [[ $rest != *'}'* ]]; then
      out+=$head'${'$rest
      text=""
      break
    fi
    name=${rest%%\}*}
    optional=0
    case $name in
      *:-) optional=1; name=${name%:-} ;;
    esac
    [[ $name =~ ^[A-Z][A-Z0-9_]*$ ]] ||
      die "$template: \${$name} is not a place for an environment variable"
    value=${!name-}
    if [ -z "$value" ] && [ "$optional" -eq 0 ]; then
      case " $missing " in
        *" $name "*) ;;
        *) missing="$missing $name" ;;
      esac
    fi
    out+=$head$value
    text=${rest#*\}}
  done
  rendered=$out$text
}

render "$(<"$template")"

# Every name at once, so one run of the script names them all.
if [ -n "$missing" ]; then
  names=$(printf '%s\n' "$missing" | tr ' ' '\n' | sed '/^$/d' | LC_ALL=C sort)
  while read -r name; do
    printf 'eae-env-file: %s is not set\n' "$name" >&2
  done <<<"$names"
  printf 'eae-env-file: environments/%s.json not rendered: %s unset\n' \
    "$environment" "$(printf '%s\n' "$names" | wc -l | tr -d ' ')" >&2
  exit 1
fi

tmp=$(mktemp "$(dirname -- "$target")/.${environment}.XXXXXX")
trap 'rm -f "$tmp"' EXIT
# jq writes the layout, not the variables' authors: an array set inline and one
# set over several lines render the same file.
if ! printf '%s\n' "$rendered" | jq . >"$tmp"; then
  die "the rendered environments/${environment}.json is not valid JSON"
fi

if [ "$check" -eq 1 ]; then
  if [ ! -f "$target" ]; then
    printf 'eae-env-file: %s does not exist; render it with %s\n' \
      "environments/${environment}.json" "deploy/env-file.sh $environment" >&2
    exit 3
  fi
  if diff -u --label "environments/${environment}.json" \
    --label "environments/${environment}.example.json, rendered" \
    "$target" "$tmp"; then
    note "check: environments/${environment}.json matches its template"
    exit 0
  fi
  printf 'eae-env-file: environments/%s.json differs from its template\n' "$environment" >&2
  exit 3
fi

mv -f "$tmp" "$target"
note "rendered environments/${environment}.json"
