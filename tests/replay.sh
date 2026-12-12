#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
mkdir -p work/test
sed '/val header=params/i\
            if(!display) checkHooks(engine,raw,linear,job,film,grain,cpu,w,h,stride)
' tools/regression/Replay.kt >work/HookMain.kt
konanc -target macos_arm64 -opt -Xmulti-platform -opt-in=kotlin.ExperimentalUnsignedTypes -Xcommon-sources="$(find shared/src/commonMain -name '*.kt' | paste -sd, -)" $(find shared/src -name '*.kt') tests/HookReplay.kt work/HookMain.kt -o work/HookMain
work/HookMain.kexe "$1"
clang++ -O3 -ffp-contract=off -std=c++17 tools/regression/Host.cpp -o work/host
work/host work/test/*.params
