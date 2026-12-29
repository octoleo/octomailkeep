#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
for f in bin/octomailkeep lib/*.sh tests/*.sh; do bash -n "$f"; done
bin/octomailkeep --help >/dev/null
test "$(bin/octomailkeep --version)" = "$(cat VERSION)"
for t in secrets sources restore engine; do bash "tests/$t.sh"; done
echo 'OctoMailKeep tests passed.'
