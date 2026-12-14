#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export CLANG_MODULE_CACHE_PATH="$tmp/cache"
swiftc -O \
  iOS/CXOFilmPack/Model/PhotoLibraryStore.swift \
  tests/photo-library-regression.swift \
  -o "$tmp/photo-library-regression"
"$tmp/photo-library-regression"
