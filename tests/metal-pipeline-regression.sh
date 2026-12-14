#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export CLANG_MODULE_CACHE_PATH="$tmp/cache"
swiftc -O \
  iOS/CXOFilmPack/Core/RenderTelemetry.swift \
  iOS/CXOFilmPack/Core/MetalBufferCache.swift \
  iOS/CXOFilmPack/Core/MetalOutput.swift \
  iOS/CXOFilmPack/Core/DNGProfile.swift \
  tests/metal-pipeline-regression.swift \
  -o "$tmp/metal-regression"
"$tmp/metal-regression"
