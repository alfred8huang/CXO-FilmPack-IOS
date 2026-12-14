#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export CLANG_MODULE_CACHE_PATH="$tmp/cache"
swiftc -O \
  iOS/CXOFilmPack/Core/RenderTelemetry.swift \
  tests/v112-ipad-regression.swift \
  -o "$tmp/v112-ipad-regression"
"$tmp/v112-ipad-regression"
