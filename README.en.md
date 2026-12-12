<div align="center">

# CXO FilmPack for iOS & iPadOS

### Start with RAW. Finish with film.

An iPhone & iPad film photo editor for RAW development, ProRAW / Indigo DNG, grain, and finishing — crafted with a Champagne Gold floating Liquid Glass interface.

[![Release](https://img.shields.io/github/v/release/alfred8huang/CXO-FilmPack-IOS?color=c5a572)](https://github.com/alfred8huang/CXO-FilmPack-IOS/releases)
![Platform](https://img.shields.io/badge/iOS%20%7C%20iPadOS-SwiftUI%20%2B%20Liquid%20Glass-c5a572)
![Core](https://img.shields.io/badge/Core-Kotlin%20Multiplatform%20%2B%20Apple%20RAW-729678)
[![License](https://img.shields.io/badge/License-Non--commercial-a57762)](LICENSE)

[简体中文](README.md) · [Historical LibRaw Pipeline Notes](docs/RAW-LibRaw-接入.md) · [Releases](https://github.com/alfred8huang/CXO-FilmPack-IOS/releases) · [Report an issue](https://github.com/alfred8huang/CXO-FilmPack-IOS/issues)

</div>

Bring authentic film color and grain to your photos on iPhone and iPad. Powered by a Kotlin Multiplatform port of the CXO FilmPack 1.1.0 core engine, it develops camera RAW, Apple ProRAW, and Project Indigo DNG alongside JPEG, PNG, and HEIC. All processing runs locally on your device — nothing is uploaded.

## Interface (iPhone & iPad)

Designed with a **Champagne Gold floating Liquid Glass** workbench (native Liquid Glass on iOS 26 with translucent material fallback on earlier releases), tailored separately for iPhone and iPad:

- **iPhone Workbench:** Compact single-row floating top bar, collapsible photo strip, three-capsule floating module dock with a dual-tier editor panel, live RGB histogram, press-and-hold comparison, and pinch-to-zoom.
- **iPad Workbench:** Lightroom-style full-bleed darkroom canvas, collapsible floating right-side Liquid Glass inspector (Films / Post / Photos), bottom filmstrip, live RGB histogram, batch copy/paste/sync across photos, and contact sheet generation.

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

- **CXO FilmPack 1.1.0 Engine:** 153 films and styles with search, favorites, thumbnail previews, and adjustable strength.
- **Linear Camera RAW:** Core Image selects the newest Apple RAW decoder that supports the file and passes floating-point linear ProPhoto RGB to the CXO film engine. Apple RAW (16-bit sRGB) is also available in Settings.
- **Apple ProRAW & Indigo DNG:** Apple ProRAW uses the Core Image RAW compatibility path (16-bit sRGB). Project Indigo Linear DNG files with Adobe gain maps or RGB tables use the DNG 1.7 Metal renderer.
- **Grain & Finishing:** 99 bundled grain types, exposure/contrast/tone adjustments, plus light leaks and edge defects.
- **Batch Tools & Contact Sheet:** Modular copy/paste (film, grain, adjustments & edges), one-tap sync across all photos, batch export, and contact sheet creation.
- **Histogram & Inspection:** Live RGB histogram overlay, press-and-hold original comparison, pinch zoom, double-tap reset, and live render status/timing bar.
- **Export:** JPEG (quality 1–100) or uncompressed RGB8 TIFF at original or scaled dimensions.

## Format Support

| Input | Support |
| --- | --- |
| JPEG / PNG / HEIC | Direct import from Photos or Files |
| Camera RAW (RW2 / NEF / ARW / CR2 / DNG, etc.) | Apple RAW linear by default. Camera and compression support depend on the system decoder |
| Apple ProRAW | Core Image RAW compatibility path |
| Project Indigo Linear DNG | DNG 1.7 Metal development via `IndigoRender` |

Exports are SDR sRGB; TIFF output is 8-bit uncompressed RGB. Seven of the 153 film/style models are experimental.

## Build & Project Layout

The project uses **SwiftUI (iOS / iPadOS)**, **Kotlin Multiplatform (`shared/`)**, and Apple Core Image. The repository keeps `native/` and `Assets/raw/` for historical comparisons. The default IPA strips `Assets/raw/`, and the Xcode project has removed `CxoRaw.xcframework`.

> **Grain pack note:** `Assets/native-grain8-v1.cxograinpack` (~130 MB) exceeds GitHub's per-file limit and is excluded from Git. Before building, obtain the pack from Releases and place it in `Assets/`.

```sh
# 1. Build the Kotlin Multiplatform shared framework (CxoShared)
./build-shared.command

# 2. Build for iOS Simulator (no code signing required)
./build-ios.command

# 3. Build an unsigned IPA (or open iOS/CXOFilmPack.xcodeproj in Xcode to sign & run)
./build-ipa.command
```

| Directory | Contents |
| --- | --- |
| `iOS/` | SwiftUI app (iPhone & iPad layouts, Liquid Glass components, Photos/Files import & export) and Xcode project |
| `shared/` | Kotlin Multiplatform shared core (CXO FilmPack 1.1.0 film, RAW, grain, color management, and finishing engine) |
| `native/` | LibRaw C/C++ bridge (`cxo_raw.h` / `cxo_raw.cpp`) and vendored LibRaw sources |
| `Assets/` | Film curves, 584 camera RAW profiles, edge defects / light leaks, and localized metadata |
| `docs/` | Technical notes and RAW comparison imagery |
| `THIRD_PARTY_NOTICES/` | Third-party licenses and notices |

## License & Acknowledgements

Derived from [Macchen666816/CXO-FilmPack](https://github.com/Macchen666816/CXO-FilmPack). Original code and materials are covered by the [non-commercial license](LICENSE); **commercial use without permission is prohibited**, and this notice must be retained when redistributing. Third-party dependencies retain their own terms — see [THIRD_PARTY_NOTICES](THIRD_PARTY_NOTICES).

CXO FilmPack is not affiliated with DxO. Film names, trademarks, and third-party resources belong to their respective owners. The repository includes source or licensing notices for LibRaw (CDDL 1.0), Adobe DNG SDK, libjpeg-turbo, Little CMS, and related projects. This software is based in part on the work of the Independent JPEG Group.
