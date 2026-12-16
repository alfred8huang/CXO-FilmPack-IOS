#!/bin/bash
# Finder 双击运行。正式包和日志保存在项目 outputs/IPA 下。
# 仅打包非模型资源，外置模型保存在 outputs/IPA/ExternalModels/。
set -euo pipefail
cd "$(dirname "$0")" || exit 1

OUT="$PWD/outputs/IPA"
EXT_MODELS="$OUT/ExternalModels"
mkdir -p "$OUT/logs"
STAMP="$(date +%Y%m%d-%H%M%S)"
LOG="$OUT/logs/CXOFilmPack-$STAMP.log"
IPA="$OUT/CXOFilmPack.ipa"
: > "$LOG"

WORK=$(mktemp -d "$OUT/.building.XXXXXXXX")
cleanup() {
    local result=$?
    trap - EXIT
    if ! rm -rf -- "$WORK"; then
        echo "清理失败，请检查 $WORK" >&2
        result=1
    fi
    if [[ $result -ne 0 ]]; then
        echo "构建未正常完成，详情见 $LOG" >&2
    fi
    exit "$result"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

externalize_ai_models() {
    local app="$1"
    if [[ -n "$(find "$app" \( -name '*.mlpackage' -o -name '*.mlmodelc' -o -name '*.mlpackage.zip' \) -print -quit)" ]]; then
        echo "error: 主包中仍包含外置模型"
        return 1
    fi
    mkdir -p "$EXT_MODELS"
    local item base
    shopt -s nullglob
    for item in Assets/*.mlpackage Assets/*.mlmodelc; do
        base="$(basename "$item")"
        # Preserve any newer package exported directly into ExternalModels.
        if [[ ! -e "$EXT_MODELS/$base" ]]; then
            ditto "$item" "$EXT_MODELS/$base"
        fi
    done
    shopt -u nullglob
}

build_ipa() {
    echo "构建时间  $(date)"
    xcodebuild -version
    echo "正在编译 iPhone / iPad Release 版本…"
    xcodebuild -project iOS/CXOFilmPack.xcodeproj -scheme CXOFilmPack \
        -destination 'generic/platform=iOS' -configuration Release \
        -derivedDataPath "$WORK/DerivedData" CODE_SIGNING_ALLOWED=NO \
        CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" build
    local app="$WORK/DerivedData/Build/Products/Release-iphoneos/CXOFilmPack.app"
    if [[ ! -f "$app/Info.plist" || ! -x "$app/CXOFilmPack" ]]; then
        echo "error: 未找到完整的 CXOFilmPack.app"
        return 1
    fi
    externalize_ai_models "$app"
    echo "正在打包并校验未签名 IPA…"
    mkdir "$WORK/Payload"
    mv "$app" "$WORK/Payload/"
    (cd "$WORK" && /usr/bin/zip -qry "CXOFilmPack.ipa" Payload)
    /usr/bin/unzip -tq "$WORK/CXOFilmPack.ipa"
    # Verify first, then atomically overwrite the previous IPA.
    mv -f "$WORK/CXOFilmPack.ipa" "$IPA"
    if [[ -e "$WORK/CXOFilmPack.ipa" || ! -s "$IPA" ]]; then
        echo "error: 归档失败"
        return 1
    fi
    echo "打包完成  $IPA ($(du -h "$IPA" | cut -f1))"
    if [[ -d "$EXT_MODELS" ]]; then
        echo "外置模型  $EXT_MODELS ($(du -sh "$EXT_MODELS" | cut -f1))"
    fi
}

echo "构建日志  $LOG"
build_ipa 2>&1 | tee -a "$LOG" | awk '/^(构建时间|Xcode |正在|AI 模型模式|外置 AI 模型|已将|主包内|打包完成|外置模型|\*\* BUILD)|error:|^ld:|Undefined symbols/ {print; fflush()}'
echo "归档目录  $OUT"
if [[ -t 1 && "${TERM_PROGRAM:-}" == Apple_Terminal ]]; then
    open -R "$IPA" || echo "请在归档目录中查看 IPA。"
fi
