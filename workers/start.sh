#!/bin/bash
# eae-workers-start — the image's entrypoint: paver and departer behind
# eae-workers on :8080, until it has been idle for $WORKERS_IDLE.
set -euo pipefail

export HOME=/tmp/home
mkdir -p "$HOME"

exec eae-workers \
  -listen :8080 \
  -idle "${WORKERS_IDLE:-10m}" \
  -paver run-paver \
  -paver-socket /tmp/paver.sock \
  -departer run-departer \
  -departer-socket /tmp/departer.sock \
  -departer-builds /tmp/departer/builds
