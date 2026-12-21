#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export CLANG_MODULE_CACHE_PATH="$tmp/cache"
swiftc -O \
  iOS/CXOFilmPack/Core/RenderTelemetry.swift \
  iOS/CXOFilmPack/Core/Noise.swift \
  iOS/CXOFilmPack/Core/PipelineStageCache.swift \
  tests/altraw-pipeline-regression.swift \
  -o "$tmp/altraw-regression"
"$tmp/altraw-regression"
