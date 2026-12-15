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
      if [[ "$run" == serial && "$sample" == *0512413224.3fr ]]; then
        CXO_TEST_CANCEL=1 "$tmp/$run/test" "$sample" "$output"
      else
        "$tmp/$run/test" "$sample" "$output"
      fi
      if [[ $run == parallel ]]; then cmp "$tmp/serial.rgb" "$output"; fi
    done
    echo "PASS: serial and two OpenMP decodes identical"
  done
fi

# Optional X2D II fixture: exercise the app's real Swift file/dimension/cache and ImageIO paths.
# Reuse the serial objects above, without requiring an iOS device or the Kotlin framework.
for sample in "$@"; do
  if [[ $(basename "$sample") == "Hasselblad X2D II 100C 0512413224.3fr" ]]; then
    mkdir "$tmp/bridge"
    echo "module CxoRaw { header \"$PWD/native/cxo_raw.h\" export * }" > "$tmp/bridge/module.modulemap"
    clang++ -std=c++17 -O3 -DLIBRAW_NODLL -DLIBRAW_USE_AUTOPTR -DUSE_ZLIB -Inative/vendor/libraw \
      -dynamiclib native/cxo_raw.cpp "$tmp/serial"/*.o -lz -o "$tmp/bridge/libCxoRaw.dylib"
    sed '/^\/\/ MARK: - Assertion Helpers/,$d' tests/indigo-regression.swift |
      sed 's/final class FilmRuntime: @unchecked Sendable {}/final class FilmRuntime { let engine = 0 }/' > "$tmp/Shims.swift"
    sed '/^import Photos/d; /^import UIKit/d; /    static func saveToPhotos/,$d' \
      iOS/CXOFilmPack/Core/Encoder.swift > "$tmp/Encoder.swift"
    echo '}' >> "$tmp/Encoder.swift"
    swiftc -O -module-cache-path "$tmp/modules" -I "$tmp/bridge" -L "$tmp/bridge" -lCxoRaw \
      iOS/CXOFilmPack/Core/{DNGProfile,IndigoRender,Pixels}.swift "$tmp/Shims.swift" "$tmp/Encoder.swift" \
      tests/raw-import-regression.swift -o "$tmp/import-test"
    "$tmp/import-test" "$sample" "$tmp"
  fi
done
