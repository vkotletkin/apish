#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
exec docker compose -f docker-compose.yml -f docker-compose.local.yml run --rm -e BOOTSTRAP_FORCE=1 bootstrap
