#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export CLANG_MODULE_CACHE_PATH="$tmp/cache"

# Part 1: Real production DNGProfile + IndigoRender (Metal/CPU) + Pixels (SourceImage / BufferPool / Fallback / ProRAW)
swiftc -O \
  iOS/CXOFilmPack/Core/DNGProfile.swift \
  iOS/CXOFilmPack/Core/IndigoRender.swift \
  iOS/CXOFilmPack/Core/Pixels.swift \
  tests/indigo-regression.swift \
  -o "$tmp/indigo-regression"
"$tmp/indigo-regression"

# Part 2: Verbatim production EditorModel & ControlViews timing regression (T1..T5)
python3 - "$tmp/indigo-timing-regression.swift" <<'PYEOF'
import sys, pathlib

def extract_swift_block(src: str, signature: str) -> str:
    lines = src.splitlines(keepends=True)
    start_idx = None
    for idx, line in enumerate(lines):
        if signature in line:
            start_idx = idx
            break
    if start_idx is None:
        raise RuntimeError(f"Could not find declaration: {signature}")
    indent = lines[start_idx][:len(lines[start_idx]) - len(lines[start_idx].lstrip(" "))]
    closing = indent + "}"
    for end_idx in range(start_idx + 1, len(lines)):
        if lines[end_idx].rstrip("\r\n") == closing:
            return "".join(lines[start_idx:end_idx + 1])
    raise RuntimeError(f"Could not find closing brace for: {signature}")

editor_src = pathlib.Path("iOS/CXOFilmPack/Model/EditorModel.swift").read_text(encoding="utf-8")
control_src = pathlib.Path("iOS/CXOFilmPack/UI/ControlViews.swift").read_text(encoding="utf-8")
template = pathlib.Path("tests/indigo-timing-regression.swift").read_text(encoding="utf-8")

editor_sigs = [
    "private func beginExportBackgroundPause()",
    "private func endExportBackgroundPause()",
    "func stopFirstPreview()",
    "var canCancelCurrentDecode: Bool",
    "func cancelCurrentDecode()",
    "func retryCurrentDecode()",
    "private func decodeNext()",
    "func selectPhoto(_ id: UUID)",
    "private func refreshStrip(_ id: UUID)",
    "private func handleIndigoColorModeChange()",
    "private func thumbCacheKey(",
    "func cachedThumbnail(for film: FilmEntry)",
    "func thumbnail(for film: FilmEntry)",
    "private func publishPreview(_ strip: UIImage?)",
    "func scheduleRender(interactive:",
    "func clearExportResult()",
    "func clearStaleExport(matching signature: String)",
    "private func cleanupTempExportFiles(_ urls: [URL])",
    "private func ensureReadyForExport(_ photoID: UUID, indigoMode: IndigoColorMode, modeVersion: UInt64)",
    "func export(scope: ExportScope, signature: String? = nil)",
    "func exportSheet(signature: String? = nil)",
]

extracted_editor = "\n\n".join(extract_swift_block(editor_src, s) for s in editor_sigs)
extracted_sig = extract_swift_block(control_src, "private var currentExportSignature: String")

out = template.replace("// __EXTRACTED_PRODUCTION_EDITOR_METHODS__", extracted_editor)
out = out.replace("// __EXTRACTED_PRODUCTION_EXPORT_SIGNATURE__", extracted_sig)
pathlib.Path(sys.argv[1]).write_text(out, encoding="utf-8")
PYEOF

swiftc -O -parse-as-library \
  "$tmp/indigo-timing-regression.swift" \
  -o "$tmp/indigo-timing-regression"
"$tmp/indigo-timing-regression"
