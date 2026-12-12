<div align="center">

# CXO FilmPack for iOS & iPadOS

### Start with RAW. Finish with film.

An iPhone & iPad film photo editor for RAW development, ProRAW / Indigo DNG, open-source AI denoising, auto perspective & crop, and grain — crafted with a Champagne Gold floating Liquid Glass interface.

[![Release](https://img.shields.io/github/v/release/alfred8huang/CXO-FilmPack-IOS?color=c5a572)](https://github.com/alfred8huang/CXO-FilmPack-IOS/releases)
![Platform](https://img.shields.io/badge/iOS%20%7C%20iPadOS-SwiftUI%20%2B%20Liquid%20Glass-c5a572)
![Core](https://img.shields.io/badge/Core-Kotlin%20Multiplatform%20%2B%20Core%20ML%20%2B%20Metal-729678)
[![License](https://img.shields.io/badge/License-Non--commercial-a57762)](LICENSE)

[简体中文](README.md) · [Frontend Handoff Contract](docs/FRONTEND_HANDOFF_CONTRACT.md) · [LibRaw Pipeline Notes](docs/RAW-LibRaw-接入.md) · [Releases](https://github.com/alfred8huang/CXO-FilmPack-IOS/releases) · [Report an issue](https://github.com/alfred8huang/CXO-FilmPack-IOS/issues)

</div>

Bring authentic film color, grain, open-source AI denoising, and automatic perspective rectification to your photos on iPhone and iPad. Powered by a Kotlin Multiplatform + Metal port of the CXO FilmPack 1.1.0 core engine, it develops LibRaw camera RAW, Apple ProRAW, and Project Indigo DNG alongside JPEG, PNG, and HEIC. All processing (including Core ML inference and geometry) runs 100% offline on device.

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

- **CXO FilmPack 1.1.0 Engine + Metal GPU Rendering Optimization:** 153 films and styles with search, favorites, thumbnail previews, and adjustable strength. A fused Metal compute pipeline (`cxoFilm` / `cxoOutput` / `cxoNoiseMix`) offloads RGB/HSV film shading, grain synthesis, tetrahedral WideGamut-to-sRGB output CMM, and luma/chroma denoise blending to the GPU using double-buffered tiles (overlapping CPU tile prep with GPU shading), backed by startup SHA-256 kernel verification and automatic CPU fallback.
- **Dual RAW Pipelines:**
  - **Standard Camera RAW (LibRaw + Body Calibration):** Decodes into the calibrated linear working space with full support for open-source AI denoising and automatic perspective correction.
  - **RAW 9 (Apple ProRAW / Project Indigo DNG):** Uses Apple linear floating-point RAW and DNG 1.7 Metal development; supports automatic perspective correction while bypassing external AI denoising by design.
- **Open-Source AI Denoising (Core ML):** Dual-model support (`DRUNet` and `NAFNet`) using linear log-encoded `512×512` tiled inference with separable Hann blending, independent chroma/luma strength sliders, and `DRUNet` Auto ISO / Sigma control. Skips neural inference during interactive slider drags and runs asynchronously at full resolution with stage progress on export.
- **Full-Screen Composition & Auto Perspective:** Interactive crop frame, 12 aspect presets + orientation flip, snap-to-zero rotation dial (`-45° ~ +45°`), and LSD vanishing-point perspective rectification (`Off / Vertical / Horizontal / Auto`, strength, auto-crop, pose lock, and manual pitch/roll/yaw fine-tune).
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

# 5. Run backend regression tests (denoise tiling, log encoding, perspective geometry)
bash tests/run.sh
```

| Directory | Contents |
| --- | --- |
| `iOS/` | SwiftUI app (iPhone & iPad layouts, full-screen Composition Mode, standalone Denoise tab, Metal/Core ML backend) and `gen_project.py` |
| `shared/` | Kotlin Multiplatform shared core (CXO FilmPack 1.1.0 film, RAW, grain, color management, and `PhotoHooks` bridge) |
| `native/` | LibRaw C/C++ bridge (`cxo_raw.h` / `cxo_raw.cpp`) and vendored LibRaw sources |
| `Assets/` | Film curves, camera RAW profiles, edge defects / light leaks, `models_manifest.json` (plus locally placed grain/model packs) |
| `scripts/` | Core ML denoise model exporter (`export_denoise_models.py`) |
| `tests/` | Backend denoise tiling and perspective geometry regression tests |
| `tools/` | Camera calibration and regression utilities |
| `docs/` | Technical notes, frontend handoff contract (`FRONTEND_HANDOFF_CONTRACT.md`), and RAW comparisons |
| `THIRD_PARTY_NOTICES/` | Third-party licenses and notices |

## License & Acknowledgements

Derived from [Macchen666816/CXO-FilmPack](https://github.com/Macchen666816/CXO-FilmPack). Original code and materials are covered by the [non-commercial license](LICENSE); **commercial use without permission is prohibited**, and this notice must be retained when redistributing. Third-party dependencies retain their own terms — see [THIRD_PARTY_NOTICES](THIRD_PARTY_NOTICES).

CXO FilmPack is not affiliated with DxO. Film names, trademarks, and third-party resources belong to their respective owners. The repository includes source or licensing notices for LibRaw (CDDL 1.0), Adobe DNG SDK, libjpeg-turbo, Little CMS, and related projects. This software is based in part on the work of the Independent JPEG Group.
