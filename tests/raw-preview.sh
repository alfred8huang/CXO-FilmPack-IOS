#!/bin/bash
# Pass the RGB16 LibRaw cache of Hasselblad X2D II 100C 0512413224.3fr.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ -z "${JAVA_HOME:-}" && -x "$PWD/.jdk17/Contents/Home/bin/java" ]]; then
  export JAVA_HOME="$PWD/.jdk17/Contents/Home"
  export PATH="$JAVA_HOME/bin:$PATH"
fi
if ! command -v konanc >/dev/null; then
  for compiler in "${KONAN_DATA_DIR:-$HOME/.konan}"/kotlin-native-prebuilt-macos-aarch64-*/bin/konanc; do
    if [[ -x "$compiler" ]]; then export PATH="$(dirname "$compiler"):$PATH"; fi
  done
fi
cache=${1:?expected path to RAW RGB16 cache}
[[ $(stat -f %z "$cache") == $((8842*11904*6)) ]]
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
konanc -target macos_arm64 -opt -Xmulti-platform -opt-in=kotlin.ExperimentalUnsignedTypes \
  -Xcommon-sources="$(find shared/src/commonMain -name '*.kt' | paste -sd, -)" \
  $(find shared/src -name '*.kt') tests/RawPreview.kt -o "$tmp/test"
"$tmp/test.kexe" "$cache"
