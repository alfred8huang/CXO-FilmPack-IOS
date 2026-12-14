<div align="center">

# CXO FilmPack for iOS & iPadOS

### Start with RAW. Finish with film.

An iPhone & iPad film photo editor for RAW development, ProRAW / Indigo DNG, open-source AI denoising, auto perspective & crop, and grain — crafted with a Champagne Gold floating Liquid Glass interface.

[![Release](https://img.shields.io/github/v/release/alfred8huang/CXO-FilmPack-IOS?color=c5a572)](https://github.com/alfred8huang/CXO-FilmPack-IOS/releases)
![Platform](https://img.shields.io/badge/iOS%20%7C%20iPadOS-SwiftUI%20%2B%20Liquid%20Glass-c5a572)
![Core](https://img.shields.io/badge/Core-Kotlin%20Multiplatform%20%2B%20Core%20ML%20%2B%20Metal-729678)
[![License](https://img.shields.io/badge/License-Non--commercial-a57762)](LICENSE)

[简体中文](README.md) · [Frontend Handoff Contract](docs/FRONTEND_HANDOFF_CONTRACT.md) · [LibRaw Pipeline Notes](docs/RAW-LibRaw-接入.md) · [iOS Performance Roadmap](docs/iOS-性能优化总规划.md) · [Releases](https://github.com/alfred8huang/CXO-FilmPack-IOS/releases) · [Report an issue](https://github.com/alfred8huang/CXO-FilmPack-IOS/issues)

</div>

Bring authentic film color, grain, open-source AI denoising, and automatic perspective rectification to your photos on iPhone and iPad. Powered by a Kotlin Multiplatform + Metal port of the CXO FilmPack 1.1.0 core engine, it develops LibRaw (with LLVM OpenMP parallelism) camera RAW, Apple ProRAW, and Project Indigo DNG alongside JPEG, PNG, and HEIC. All processing (including Core ML inference and geometry) runs 100% offline on device.

## What's New in This Release

- **CPU + Metal GPU Co-Scheduling & RAW Performance Upgrade:**
  - **LibRaw + LLVM OpenMP 19.1.7 Parallel Decoding:** Bundles statically linked LLVM OpenMP to parallelize camera RAW demosaicing and decoding, paired with optimized temporary RGB16 buffer mapping to keep peak memory under control on 48MP–61MP RAW files.
  - **Double-Buffered Metal Pipeline & Zero-CoW Readback:** Upgraded 2-slot continuous Metal tile pipelining (`MetalOutput`) overlaps CPU tile prep with GPU shading, writes directly into uniquely owned output buffers to eliminate full-frame copy-on-write (Zero-CoW) copies, guarantees clean preemption/cancellation reclamation, and falls back seamlessly to CPU on GPU faults.
  - **Tiered Read-Only Metal LRU Cache & Idle Prewarm:** Added `MetalBufferCache` with strict per-layer budgets (RGB LUT ≤ 24 MiB, HSV params ≤ 6 MiB, Grain ≤ 16 MiB, total steady ≤ 48 MiB) that automatically evicts on memory warnings, lightweight idle background Metal prewarming to reduce first-frame/film-switch latency, and read-only runtime telemetry (`RenderTelemetry`).
  - **Bounded CPU Tile Parallelism:** Enables bounded multi-worker tile execution on audited Display RGB paths while keeping Camera RAW / Linear RAW strictly serial to preserve zero-bit color fidelity.
- **Apple ProRAW & Project Indigo DNG Rendering & Crop Fixes:**
  - Fixed cropped/partial rendering on Apple ProRAW and color/orientation mismatches on Project Indigo DNG by completing DNG 1.7 `ProfileGainTableMap`, `RGBTables`, `DefaultCropOrigin` / `DefaultCropSize`, and orientation coordinate mapping with pixel-exact parity between the `IndigoRender.metal` GPU shader and CPU fallback.
- **Crash-Safe Local Photo Library Persistence & Recovery:**
  - Added `PhotoLibraryStore` to persist imported media, per-photo looks, active selection, and export options locally (excluded from iCloud backup) across app relaunches, with live storage usage and one-tap library clearing in Settings.
  - Hardened across multiple review rounds with a **fail-closed lifecycle state machine**, **serialized monotonic-revision writes**, **primary + backup manifests (`session.json` + `session.backup.json`)**, and **isolated `Staging/` + durable `Pending/` import markers**: protects local media against startup backgrounding, write failures (e.g. `ENOSPC`), process termination, corrupt/missing manifests, and unreadable directories, with UI actions to retry saves, reload unreadable photos, or rebuild the library index from disk.
- **Export Reliability Fixes & Automated Regression Suites:**
  - Fixed single/batch export state glitches and duplicate triggers; added automated regression suites for Metal pipelining/Zero-CoW/cache/Indigo (`tests/metal-pipeline-regression.sh`), 18 photo-library lifecycle & failure-recovery scenarios (`tests/photo-library-regression.sh`), and LibRaw OpenMP parity/benchmarks (`tests/raw-regression.sh`).

## Interface (iPhone & iPad)

Designed with a **Champagne Gold floating Liquid Glass** workbench (native Liquid Glass on iOS 26 with translucent material fallback on earlier releases), tailored separately for iPhone and iPad:

- **iPhone Workbench:** Compact single-row floating top bar, collapsible photo strip, bottom module dock (Film / Grain / Denoise / Post + Composition entry) with dual-tier controls; standalone **Denoise** tab lets you pinch-zoom 100%–200% into shadows on the live canvas with press-and-hold original comparison.
- **iPad Workbench:** Lightroom-style full-bleed darkroom canvas, collapsible floating right-side Liquid Glass inspector (Films / Denoise / Post / Photos), one-tap Composition entry in the top bar, bottom filmstrip, live RGB histogram, batch sync, and contact sheet generation.
- **Full-Screen Composition Mode:** Hides film and tone bars to maximize the canvas with draggable 4-edge/4-corner crop handles, a 3×3 grid that shifts to a dense 9×9 architectural calibration grid while dragging, 12 aspect presets (including `XPan 65:24`, `2.39:1`, `6:7`) with one-tap flip, a tick-marked rotation dial (`-45° ~ +45°`, snap-to-zero haptics), and automatic perspective correction.

<table>
  <tr>
    <td align="center" width="30%">
      <img src="docs/images/iphone-workbench.jpg" alt="CXO FilmPack iPhone Champagne Gold Liquid Glass workbench" />
      <br /><sub><b>iPhone</b> · Floating dual-tier workbench & Champagne Gold Liquid Glass</sub>
    </td>
    <td align="center" width="70%">
      <img src="docs/images/ipad-workbench.jpg" alt="CXO FilmPack iPad and Mac Champagne Gold Liquid Glass workbench" />
      <br /><sub><b>iPad / Mac</b> · Full-bleed darkroom canvas, floating inspector & photo strip</sub>
    </td>
  </tr>
</table>

## RAW Examples

These comparisons come from CXO's actual RAW processing pipeline. Each group shows the same RAW file as **Original, Kodak Portra 400, and Kodak Elite Color 400**, in that order. Film strength is 100, with no additional grain or post-processing.

### Panasonic RAW · P1176257.RW2

![RAW landscape: Original, Portra 400, Elite Color 400](docs/images/raw-landscape.jpg)

### Nikon RAW · DSC_3271.NEF

![Nikon RAW: Original, Portra 400, Elite Color 400](docs/images/raw-city.jpg)

### Sony RAW · DSC07319.ARW

![Sony RAW: Original, Portra 400, Elite Color 400](docs/images/raw-sony.jpg)

## Features

- **CXO FilmPack 1.1.0 Engine + Metal GPU Rendering Optimization:** 153 films and styles with search, favorites, thumbnail previews, and adjustable strength. A fused Metal compute pipeline (`cxoFilm` / `cxoOutput` / `cxoNoiseMix`) offloads RGB/HSV film shading, grain synthesis, tetrahedral WideGamut-to-sRGB output CMM, and luma/chroma denoise blending to the GPU using a 2-slot double-buffered zero-CoW pipeline, tiered read-only LRU buffer cache (`MetalBufferCache` ≤ 48 MiB), idle background prewarm, startup SHA-256 kernel verification, and automatic CPU fallback.
- **Dual RAW Pipelines:**
  - **Standard Camera RAW (LibRaw + LLVM OpenMP + Body Calibration):** Decodes in parallel via LibRaw + LLVM OpenMP into the calibrated linear working space with full support for open-source AI denoising and automatic perspective correction.
  - **RAW 9 (Apple ProRAW / Project Indigo DNG):** Uses Apple linear floating-point RAW and DNG 1.7 `IndigoRender` Metal development (with full gain-map, RGBTables, crop-origin/size, and orientation support); supports automatic perspective correction while bypassing external AI denoising by design.
- **Open-Source AI Denoising (Core ML):** Dual-model support (`DRUNet` and `NAFNet`) using linear log-encoded `512×512` tiled inference with separable Hann blending, independent chroma/luma strength sliders, and `DRUNet` Auto ISO / Sigma control. Skips neural inference during interactive slider drags and runs asynchronously at full resolution with stage progress on export.
- **Full-Screen Composition & Auto Perspective:** Interactive crop frame, 12 aspect presets + orientation flip, snap-to-zero rotation dial (`-45° ~ +45°`), and LSD vanishing-point perspective rectification (`Off / Vertical / Horizontal / Auto`, strength, auto-crop, pose lock, and manual pitch/roll/yaw fine-tune).
- **Crash-Safe Persistent Photo Library:** Imported photos, edits, and export preferences persist locally across relaunches with primary/backup manifests, monotonic serialized writes, durable `Staging/` + `Pending/` import protection, storage usage reporting, save/read retries, and disk index rebuild.
- **Grain & Finishing:** 99 bundled grain types, exposure/contrast/tone adjustments, plus light leaks and edge defects.
- **Batch Tools & Contact Sheet:** Modular copy/paste, one-tap sync across all photos, batch export, and contact sheet creation.
- **Export:** JPEG (quality 1–100) or uncompressed RGB8 TIFF at original or scaled dimensions with live stage-by-stage progress.

## Format Support

| Input | Pipeline | AI Denoise | Auto Perspective & Crop |
| --- | --- | --- | --- |
| Standard Camera RAW (ARW / NEF / RW2 / CR2 / DNG, etc.) | LibRaw + Body Calibration | Supported (Core ML linear) | Supported |
| Apple ProRAW / Project Indigo DNG (RAW 9) | Core Image Linear Float / `IndigoRender` Metal | Bypassed (on-device) | Supported |
| JPEG / PNG / HEIC | Standard sRGB pipeline | Bypassed | Standard pipeline |

Exports are SDR sRGB; TIFF output is 8-bit uncompressed RGB. Seven of the 153 film/style models are experimental.

## Build & Project Layout

The project uses **SwiftUI (iOS / iPadOS)**, **Kotlin Multiplatform (`shared/`)**, **Metal**, and **Core ML**.

> **Large asset packs:** `Assets/native-grain8-v1.cxograinpack` (~124 MB), `Assets/drunet_rgb_512.mlpackage` (~125 MB), and `Assets/nafnet_rgb_512.mlpackage` (~112 MB, NAFNet-SIDD-width32) exceed GitHub's 100 MB per-file limit and are excluded via `.gitignore`. Obtain them from Releases and place them in `Assets/`, or convert Core ML weights with `scripts/export_denoise_models.py`.

```sh
# 1. Build the Kotlin Multiplatform shared framework (CxoShared)
./build-shared.command

# 2. Regenerate the Xcode project (after adding/removing Swift files)
python3 iOS/gen_project.py

# 3. Build for iOS Simulator (no code signing required)
./build-ios.command

# 4. Build an unsigned IPA (or open iOS/CXOFilmPack.xcodeproj in Xcode to sign & run)
./build-ipa.command

# 5. Run regression tests (denoise/perspective, Metal pipeline & cache, photo library persistence)
bash tests/run.sh
bash tests/metal-pipeline-regression.sh
bash tests/photo-library-regression.sh
```

| Directory | Contents |
| --- | --- |
| `iOS/` | SwiftUI app (iPhone & iPad layouts, full-screen Composition Mode, standalone Denoise tab, Metal/Core ML backend, `MetalBufferCache`, `RenderTelemetry`, `PhotoLibraryStore`) and `gen_project.py` |
| `shared/` | Kotlin Multiplatform shared core (CXO FilmPack 1.1.0 film, RAW, grain, color management, and `PhotoHooks` bridge) |
| `native/` | LibRaw + OpenMP C/C++ bridge (`cxo_raw.h` / `cxo_raw.cpp` / `cxo_trace.h`) and vendored LibRaw sources |
| `Assets/` | Film curves, camera RAW profiles, edge defects / light leaks, bundled third-party licenses, `models_manifest.json` (plus locally placed grain/model packs) |
| `scripts/` | Core ML denoise model exporter (`export_denoise_models.py`) and static LLVM OpenMP builder (`build-libomp.sh`) |
| `tests/` | Regression suites for denoise tiling, perspective geometry, Metal double-buffering/Zero-CoW/cache/Indigo, photo library lifecycle (18 tests), and LibRaw |
| `tools/` | Camera calibration and regression utilities |
| `docs/` | Performance optimization roadmap (`iOS-性能优化总规划.md`), frontend handoff contract (`FRONTEND_HANDOFF_CONTRACT.md`), and RAW comparisons |
| `THIRD_PARTY_NOTICES/` | Third-party licenses and notices (including LLVM OpenMP 19.1.7) |

## License & Acknowledgements

Derived from [Macchen666816/CXO-FilmPack](https://github.com/Macchen666816/CXO-FilmPack). Original code and materials are covered by the [non-commercial license](LICENSE); **commercial use without permission is prohibited**, and this notice must be retained when redistributing. Third-party dependencies retain their own terms — see [THIRD_PARTY_NOTICES](THIRD_PARTY_NOTICES).

CXO FilmPack is not affiliated with DxO. Film names, trademarks, and third-party resources belong to their respective owners. The repository includes source or licensing notices for LLVM OpenMP 19.1.7 (Apache 2.0 with LLVM Exceptions), LibRaw (CDDL 1.0), Adobe DNG SDK, libjpeg-turbo, Little CMS, and related projects. This software is based in part on the work of the Independent JPEG Group.
