#!/usr/bin/env bash
# Prints what a migration target needs to know about an environment's buckets,
# read out of the rendered environments/<environment>.json: the file is a
# deployment input, so it is queried at run time rather than by the flake.
set -euo pipefail

usage() {
  cat >&2 <<'EOF'
usage: deploy/env-query.sh <environment> <paver-buckets|keep-prefixes|repave-fly>

  paver-buckets  <country id>=<bucket>,… for the countries that have a paver
                 bucket of their own; empty when every file goes to REPAVE_BUCKET
  keep-prefixes  URL prefixes, comma-separated, of the environment's external
                 buckets, the files migrate-data leaves where they are
  repave-fly     JSON {name, org, region, workers_app} for migrate-data's Fly
                 repave runner: cloudflare.name and workers.fly.*
EOF
  exit 2
}

die() {
  printf 'eae-env-query: %s\n' "$*" >&2
  exit 1
}

[ $# = 2 ] || usage
environment=$1
what=$2
case $environment in
  *[!a-z0-9-]* | "") die "environment names are lower-case letters, digits and dashes: '$environment'" ;;
esac
case $what in
  paver-buckets | keep-prefixes | repave-fly) ;;
  *) usage ;;
esac

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
file="$root/environments/${environment}.json"
[ -f "$file" ] ||
  die "no environments/${environment}.json (bash deploy/env-file.sh $environment renders it)"

case $what in
  paver-buckets)
    jq -r '[.workers.paver_buckets[] | select(.geography) | "\(.geography)=\(.bucket)"]
      | join(",")' "$file"
    ;;
  repave-fly)
    jq -c '{name: .cloudflare.name, org: .workers.fly.org,
      region: .workers.fly.region, workers_app: .workers.fly.app}' "$file"
    ;;
  keep-prefixes)
    # Every host style AWS serves an external bucket's files under.
    jq -r '[(.workers.external_buckets // [])[]
      | . as $b
      | ($b.provider | sub("^s3\\."; "")) as $rest
      | ["https://\($b.bucket).\($b.provider)/", "https://\($b.provider)/\($b.bucket)/"]
        + (if ($b | has("region")) and $rest != $b.provider then
            ["https://\($b.bucket).s3.\($b.region).\($rest)/",
             "https://s3.\($b.region).\($rest)/\($b.bucket)/"]
          else [] end)]
      | add // []
      | join(",")' "$file"
    ;;
esac
