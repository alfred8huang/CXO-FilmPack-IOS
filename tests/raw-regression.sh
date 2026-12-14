#!/bin/bash
# Optional arguments: camera RAW files to compare against a build without OpenMP.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
OMP=$(bash scripts/build-libomp.sh "$PWD/native/build" macosx)
export tmp OMP

compile() {
  export mode=$1
  mkdir "$tmp/$mode"
  local flags=(-std=c++17 -O3 -DLIBRAW_NODLL -DLIBRAW_USE_AUTOPTR -DUSE_ZLIB -Inative/vendor/libraw)
  local libs=(-lz)
  if [[ $mode == parallel ]]; then
    flags+=(-Xpreprocessor -fopenmp -DLIBRAW_FORCE_OPENMP -I"$OMP")
    libs+=("$OMP/libomp.a")
  fi
  find native/vendor/libraw/src -name '*.cpp' ! -name '*_ph.cpp' -print0 |
    xargs -0 -P 6 -n 1 bash -c '
      src=${!#}
      clang++ "${@:1:$#-1}" -c "$src" -o "$tmp/$mode/${src//\//_}.o"
    ' _ "${flags[@]}"
  clang++ "${flags[@]}" tests/raw-regression.cpp "$tmp/$mode"/*.o "${libs[@]}" -o "$tmp/$mode/test"
}

compile parallel
"$tmp/parallel/test" "$tmp/cache"
if [[ $# -gt 0 ]]; then
  compile serial
  for sample in "$@"; do
    for run in serial parallel parallel; do
      output="$tmp/$run.rgb"
      rm -f "$output"
      "$tmp/$run/test" "$sample" "$output"
      if [[ $run == parallel ]]; then cmp "$tmp/serial.rgb" "$output"; fi
    done
    echo "PASS: serial and two OpenMP decodes identical"
  done
fi
