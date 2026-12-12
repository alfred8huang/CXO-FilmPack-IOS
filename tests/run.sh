#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export CLANG_MODULE_CACHE_PATH="$tmp/cache"
swiftc -O iOS/CXOFilmPack/Core/{Noise,Perspective}.swift tests/main.swift -o "$tmp/tests"
"$tmp/tests"
