<div align="center">

# CXO FilmPack for iOS & iPadOS

### 从 RAW 开始，把照片留在胶片里。

iPhone & iPad 胶片照片编辑器 · RAW 显影 · ProRAW / Indigo DNG · 颗粒 · 香槟金悬浮 Liquid Glass 界面

[![Release](https://img.shields.io/github/v/release/alfred8huang/CXO-FilmPack-IOS?color=c5a572&label=版本)](https://github.com/alfred8huang/CXO-FilmPack-IOS/releases)
![Platform](https://img.shields.io/badge/iOS%20%7C%20iPadOS-SwiftUI%20%2B%20Liquid%20Glass-c5a572)
![Core](https://img.shields.io/badge/Core-Kotlin%20Multiplatform%20%2B%20Apple%20RAW-729678)
[![License](https://img.shields.io/badge/许可-禁止商用-a57762)](LICENSE)

[English](README.en.md) · [LibRaw 历史接入说明](docs/RAW-LibRaw-接入.md) · [Releases](https://github.com/alfred8huang/CXO-FilmPack-IOS/releases) · [反馈问题](https://github.com/alfred8huang/CXO-FilmPack-IOS/issues)

</div>

在 iPhone 与 iPad 上给照片加入胶片色彩与颗粒。完整移植 CXO FilmPack 1.1.0 核心引擎（Kotlin Multiplatform），支持相机 RAW、Apple ProRAW 与 Indigo DNG 显影，也可直接编辑 JPEG、PNG 与 HEIC。所有处理均在设备本地完成，无需上传。

## iOS / iPadOS 界面展示

采用**香槟金点缀的悬浮 Liquid Glass（iOS 26 原生玻璃质感，旧版系统自动回退毛玻璃）**工作台设计，分别针对 iPhone 竖屏单手操作与 iPad 大屏生产力做了专属布局：

- **iPhone 工作台**：紧凑单行悬浮顶栏、可折叠顶部照片条、底部三胶囊悬浮模块栏与双层停靠编辑面板，支持实时 RGB 直方图、按住对比原图与双指缩放。
- **iPad 工作台**：Lightroom 风格全画幅深色暗房画布、右侧可收起悬浮 Liquid Glass 检查器（胶片 / 后处理 / 照片）、底部胶片缩略图条、实时 RGB 直方图，以及多选批量同步与索引图（Contact Sheet）制作。

<table>
  <tr>
    <td align="center" width="30%">
      <img src="docs/images/iphone-workbench.jpg" alt="CXO FilmPack iPhone 香槟金悬浮 Liquid Glass 编辑界面" />
      <br /><sub><b>iPhone 界面</b> · 悬浮双层工作台与香槟金 Liquid Glass</sub>
    </td>
    <td align="center" width="70%">
      <img src="docs/images/ipad-workbench.jpg" alt="CXO FilmPack iPad / Mac 香槟金悬浮 Liquid Glass 编辑界面" />
      <br /><sub><b>iPad / Mac 界面</b> · 全画幅暗房画布、右侧悬浮检查器与底部照片条</sub>
    </td>
  </tr>
</table>

## RAW 效果展示

以下对照由 CXO 实际 RAW 处理管线生成。每组使用同一张 RAW，依次展示 **Original、Kodak Portra 400、Kodak Elite Color 400**；胶片强度为 100，未额外添加颗粒或后处理。

### Panasonic RAW · P1176257.RW2

![RAW 风光：Original、Portra 400、Elite Color 400](docs/images/raw-landscape.jpg)

### Nikon RAW · DSC_3271.NEF

![Nikon RAW：Original、Portra 400、Elite Color 400](docs/images/raw-city.jpg)

### Sony RAW · DSC07319.ARW

![Sony RAW：Original、Portra 400、Elite Color 400](docs/images/raw-sony.jpg)

## 核心功能

- **CXO FilmPack 1.1.0 引擎**：153 项胶片与风格，支持搜索、收藏、胶片缩略图预览与强度调整。
- **相机 RAW 线性直通**：默认通过 Core Image 选择该文件支持的最高 Apple RAW 解码器版本，将浮点线性 ProPhoto RGB 交给 CXO 胶片引擎。设置中也可选用苹果 RAW（16-bit sRGB）。
- **Apple ProRAW 与 Indigo DNG**：Apple ProRAW 使用 Core Image RAW（16-bit sRGB）兼容管线。含 Adobe 增益图或 RGB 表的 Project Indigo Linear DNG 使用 DNG 1.7 Metal 显影。
- **颗粒与后处理**：99 种内置真实胶片颗粒，支持曝光、对比度、高光/阴影等调色参数，以及漏光与边缘做旧效果。
- **批量工作流与索引图**：支持分模块复制/粘贴设置（胶片、颗粒、调色与边缘）、一键同步全部照片、批量导出与生成多图索引图（Contact Sheet）。
- **直方图与预览交互**：实时 RGB 直方图叠层、按住比较原图、捏合缩放、双击复位、底部渲染状态与耗时提示。
- **无损与高质导出**：支持 JPEG（质量 1–100）或无压缩 RGB8 TIFF，保留原尺寸或按需缩放。

## 格式与兼容性

| 输入 | 支持情况 |
| --- | --- |
| JPEG / PNG / HEIC | 直接从系统相册或「文件」导入进入编辑流程 |
| 相机 RAW（RW2 / NEF / ARW / CR2 / DNG 等） | 默认使用 Apple RAW 线性直通，机型及压缩格式支持取决于系统解码器 |
| Apple ProRAW | Core Image RAW 兼容管线 |
| Project Indigo Linear DNG | `IndigoRender` DNG 1.7 Metal 显影 |

导出为 SDR sRGB；TIFF 为 8 位无压缩 RGB。153 项胶片与风格中包含 7 项实验模型。

## 构建与项目结构

项目使用 **SwiftUI（iOS / iPadOS）**、**Kotlin Multiplatform（共享核心）** 和苹果 Core Image。`native/` 与 `Assets/raw/` 保留作历史对照，默认 IPA 会剔除机身标定资源 `Assets/raw/`，工程也已移除 `CxoRaw.xcframework`。

> **颗粒资源包说明**：`Assets/native-grain8-v1.cxograinpack`（约 130 MB）超过 GitHub 单文件限制，未纳入 Git 版本库。首次构建前请从 Release 获取该文件并放置到项目 `Assets/` 目录中。

```sh
# 1. 编译 Kotlin Multiplatform 共享框架（CxoShared）
./build-shared.command

# 2. 编译 iOS 模拟器版本（无需签名）
./build-ios.command

# 3. 打包无签名真机 IPA（或在 Xcode 中打开 iOS/CXOFilmPack.xcodeproj 签名安装）
./build-ipa.command
```

| 目录 | 内容 |
| --- | --- |
| `iOS/` | SwiftUI 应用源码（iPhone/iPad 双端布局、Liquid Glass 组件、相册/文件导入与导出）及 Xcode 工程 |
| `shared/` | Kotlin Multiplatform 共享模块（CXO FilmPack 1.1.0 胶片、RAW、颗粒、色彩管理与后处理引擎） |
| `native/` | LibRaw C/C++ 原生桥接源码（`cxo_raw.h` / `cxo_raw.cpp`）与 LibRaw vendor 源码 |
| `Assets/` | 胶片曲线、584 机身 RAW 标定数据、漏光/边缘素材与多语言说明 |
| `docs/` | RAW 接入技术说明与效果对比图 |
| `THIRD_PARTY_NOTICES/` | 第三方开源与依赖许可声明 |

## 协议与致谢

本项目衍生自 [Macchen666816/CXO-FilmPack](https://github.com/Macchen666816/CXO-FilmPack)，原创代码和材料遵循[非商业使用协议](LICENSE)，**禁止未经授权的商业使用**；再分发时请保留本声明。第三方依赖与资源遵循各自许可，详见 [THIRD_PARTY_NOTICES](THIRD_PARTY_NOTICES)。

CXO FilmPack 与 DxO 无隶属关系，胶片名称、商标及第三方资源归各自权利人所有。仓库包含 LibRaw（CDDL 1.0）、Adobe DNG SDK、libjpeg-turbo、Little CMS 等开源项目的代码或许可说明。This software is based in part on the work of the Independent JPEG Group.
