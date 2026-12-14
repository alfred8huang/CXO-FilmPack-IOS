#!/bin/bash
# Usage: build-libomp.sh <absolute cache directory> <iphoneos|iphonesimulator|macosx>
set -euo pipefail
script="$(cd "$(dirname "$0")" && pwd)/build-libomp.sh"
cache=$1
sdk=$2
version=19.1.7
mkdir -p "$cache/omp-src"
cd "$cache/omp-src"
fetch() {
  local pkg=$1 hash=$2
  if [[ ! -f $pkg.tar.xz ]]; then
    curl -fLSs --retry 3 "https://github.com/llvm/llvm-project/releases/download/llvmorg-$version/$pkg-$version.src.tar.xz" -o "$pkg.tar.xz.tmp"
    mv "$pkg.tar.xz.tmp" "$pkg.tar.xz"
  fi
  echo "$hash  $pkg.tar.xz" | shasum -a 256 -c - >&2
  if [[ ! -d $pkg-$version.src ]]; then tar xf "$pkg.tar.xz"; fi
}
fetch openmp bd7e6901ab086fd268750363017935fd4a717c153dad3c2aab86cb0140d9e3fe
fetch cmake 11c5a28f90053b0c43d0dec3d0ad579347fc277199c005206b963c19aae514e3
if [[ ! -e cmake ]]; then ln -s cmake-$version.src cmake; fi
key=$({ shasum -a 256 "$script"; xcrun clang --version; xcrun --sdk "$sdk" --show-sdk-version; } | shasum -a 256 | cut -d' ' -f1)
dir="$cache/omp-$sdk-$key"
if [[ ! -f "$dir/libomp.a" ]]; then
  flags=(-DCMAKE_OSX_SYSROOT="$(xcrun --sdk "$sdk" --show-sdk-path)")
  if [[ $sdk != macosx ]]; then
    flags+=(-DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=17.0 -DLIBOMP_ARCH=aarch64)
  fi
  cmake -G Ninja -S "openmp-$version.src" -B "$dir" "${flags[@]}" \
    -DCMAKE_BUILD_TYPE=Release -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
    -DLIBOMP_ENABLE_SHARED=OFF -DLIBOMP_OMPT_SUPPORT=OFF -DOPENMP_ENABLE_OMPT_TOOLS=OFF \
    -DOPENMP_ENABLE_LIBOMPTARGET=OFF -DLIBOMP_USE_HWLOC=OFF >&2
  cmake --build "$dir" --target omp -j 6 >&2
  cp "$dir/runtime/src/omp.h" "$dir/"
  cp "$dir/runtime/src/libomp.a" "$dir/"
fi
echo "$dir"
