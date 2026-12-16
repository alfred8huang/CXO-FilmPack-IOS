#!/bin/bash
# Finder 双击运行。正式包和日志保存在项目 outputs/IPA 下。
# 默认将大体积 AI 模型移出主 IPA 到 outputs/IPA/ExternalModels/（减小主包体至 ~220 MB 以下，避免 LiveContainer 重签名 OOM）。
# 如需全量内置打包，执行：CXO_EMBED_AI_MODELS=1 ./build-ipa.command
set -euo pipefail
cd "$(dirname "$0")" || exit 1

OUT="$PWD/outputs/IPA"
EXT_MODELS="$OUT/ExternalModels"
EMBED_AI_MODELS="${CXO_EMBED_AI_MODELS:-0}"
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
    local assets_dir="$app/Assets"
    if [[ "$EMBED_AI_MODELS" == "1" ]]; then
        echo "AI 模型模式：全量内置（CXO_EMBED_AI_MODELS=1）"
        return 0
    fi
    if [[ ! -d "$assets_dir" ]]; then
        return 0
    fi
    mkdir -p "$EXT_MODELS"
    local moved=0
    local item base
    shopt -s nullglob
    for item in "$assets_dir"/*.mlpackage "$assets_dir"/*.mlmodelc; do
        base="$(basename "$item")"
        rm -rf -- "$EXT_MODELS/$base"
        mv -- "$item" "$EXT_MODELS/$base"
        echo "外置 AI 模型：$base -> outputs/IPA/ExternalModels/$base"
        moved=$((moved + 1))
    done
    shopt -u nullglob
    if [[ $moved -gt 0 ]]; then
        echo "已将 $moved 个 AI 模型移出主包（models_manifest.json 保留在包内）"
    else
        echo "主包内无大体积 AI 模型需外置"
    fi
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
    if [[ "$EMBED_AI_MODELS" != "1" && -d "$EXT_MODELS" ]]; then
        echo "外置模型  $EXT_MODELS ($(du -sh "$EXT_MODELS" | cut -f1))"
    fi
}

echo "构建日志  $LOG"
build_ipa 2>&1 | tee -a "$LOG" | awk '/^(构建时间|Xcode |正在|AI 模型模式|外置 AI 模型|已将|主包内|打包完成|外置模型|\*\* BUILD)|error:|^ld:|Undefined symbols/ {print; fflush()}'
echo "归档目录  $OUT"
if [[ -t 1 && "${TERM_PROGRAM:-}" == Apple_Terminal ]]; then
    open -R "$IPA" || echo "请在归档目录中查看 IPA。"
fi
