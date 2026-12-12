<div align="center">

# CXO FilmPack for iOS & iPadOS

### 从 RAW 开始，把照片留在胶片里。

iPhone & iPad 胶片照片编辑器 · RAW 显影 · ProRAW / Indigo DNG · 开源 AI 降噪 · 自动透视与构图 · 香槟金悬浮 Liquid Glass 界面

[![Release](https://img.shields.io/github/v/release/alfred8huang/CXO-FilmPack-IOS?color=c5a572&label=版本)](https://github.com/alfred8huang/CXO-FilmPack-IOS/releases)
![Platform](https://img.shields.io/badge/iOS%20%7C%20iPadOS-SwiftUI%20%2B%20Liquid%20Glass-c5a572)
![Core](https://img.shields.io/badge/Core-Kotlin%20Multiplatform%20%2B%20Core%20ML%20%2B%20Metal-729678)
[![License](https://img.shields.io/badge/许可-禁止商用-a57762)](LICENSE)

[English](README.en.md) · [前后端接入契约](docs/FRONTEND_HANDOFF_CONTRACT.md) · [LibRaw 接入说明](docs/RAW-LibRaw-接入.md) · [Releases](https://github.com/alfred8huang/CXO-FilmPack-IOS/releases) · [反馈问题](https://github.com/alfred8huang/CXO-FilmPack-IOS/issues)

</div>

在 iPhone 与 iPad 上给照片加入真实胶片色彩、颗粒、开源 AI 降噪与自动透视矫正。完整移植 CXO FilmPack 1.1.0 核心引擎（Kotlin Multiplatform + Metal 加速），支持 LibRaw 相机 RAW 机身标定、Apple ProRAW 与 Project Indigo Linear DNG 显影，也可直接编辑 JPEG、PNG 与 HEIC。所有处理（含 Core ML 降噪与几何矫正）均在设备本地离线完成，无需上传。

## iOS / iPadOS 界面展示

采用**香槟金点缀的悬浮 Liquid Glass（iOS 26 原生玻璃质感，旧版系统自动回退毛玻璃）**工作台设计，分别针对 iPhone 竖屏单手操作与 iPad 大屏生产力做了专属布局：

- **iPhone 工作台**：紧凑单行悬浮顶栏、可折叠顶部照片条、底部主模块栏（胶片 / 颗粒 / 降噪 / 后处理 + 构图入口）与双层停靠编辑面板；独立「降噪」Tab 支持直接在主画布双指放大 100%–200% 盯暗部细节并长按对比原图。
- **iPad 工作台**：Lightroom 风格全画幅深色暗房画布、右侧可收起悬浮 Liquid Glass 检查器（胶片 / 降噪 / 后处理 / 照片）、顶部一键进入全屏构图模式、底部胶片缩略图条、实时 RGB 直方图，以及多选批量同步与索引图（Contact Sheet）制作。
- **全屏构图模式**：隐藏胶片与调色栏以最大化画布视野，提供可拖拽四边/四角裁切框、3×3 九宫格与拖动自动切换的 9×9 建筑校准细网格、12 种画幅预设（含 `XPan 65:24`、`2.39:1`、`6:7`）与横竖翻转、带刻度水平旋转拨盘（`-45° ~ +45°`，回零吸附触觉反馈），以及自动透视矫正控制。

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

- **CXO FilmPack 1.1.0 引擎与 Metal GPU 渲染优化**：153 项胶片与风格，支持搜索、收藏、胶片缩略图预览与强度调整；新增融合式 Metal Compute 管线（`cxoFilm` / `cxoOutput` / `cxoNoiseMix`），将 RGB/HSV 胶片显影、颗粒叠加、WideGamut → sRGB 四面体输出 CMM 及 AI 降噪亮度/色度混合下沉至 GPU，并通过双缓冲瓦片实现 CPU 准备与 GPU 着色并行，启动时执行内核 SHA-256 精度自检并在异常时无缝回退 CPU。
- **双轨 RAW 显影管线**：
  - **标准相机 RAW（LibRaw + 机身标定）**：使用 LibRaw 与机身标定数据进入线性工作空间，完整支持开源 AI 降噪与自动透视矫正。
  - **RAW 9（Apple ProRAW / Project Indigo DNG）**：走 Apple 线性浮点直通与 DNG 1.7 Metal 显影，支持自动透视矫正，外挂 AI 降噪自动旁路（界面提示 `RAW 9 已端侧降噪 · 外挂 AI 降噪已旁路`）。
- **开源 AI 降噪（Core ML）**：支持 `DRUNet` 与 `NAFNet` 双模型，基于线性对数域 `512×512` 重叠分块与可分离 Hann 融合，支持亮度/色度独立降噪强度与 `DRUNet` Auto ISO / Sigma 控制；拖动滑块时跳过推理以保持流畅交互，全分辨率导出时异步执行并实时展示阶段进度。未检测到权重时自动安全降级，不影响透视与显影。
- **全屏构图与自动透视矫正**：集成可拖拽裁切框、12 种画幅预设与一键横竖翻转、回零吸附旋转拨盘（`-45° ~ +45°`），以及基于 LSD 消失点的自动透视分析（`关闭 / 垂直 / 水平 / 全自动`、矫正强度、自动去黑边、一键锁定预览角度与手动俯仰/滚转/偏航微调）。
- **颗粒与后处理**：99 种内置真实胶片颗粒，支持曝光、对比度、高光/阴影、色温/色调等调色参数，以及漏光与边缘做旧效果。
- **批量工作流与索引图**：支持分模块复制/粘贴设置、一键同步全部照片、批量导出与生成多图索引图（Contact Sheet）。
- **无损与高质导出**：支持 JPEG（质量 1–100）或无压缩 RGB8 TIFF，保留原尺寸或按需缩放，导出界面实时显示 RAW 读取 / AI 降噪 / 胶片显影 / 透视分析 / 输出进度。

## 格式与兼容性

| 输入 | 显影管线 | AI 降噪 | 自动透视与裁切 |
| --- | --- | --- | --- |
| 标准相机 RAW（ARW / NEF / RW2 / CR2 / DNG 等） | LibRaw + 机身标定 | 支持（Core ML 线性域） | 支持 |
| Apple ProRAW / Project Indigo DNG（RAW 9） | Core Image 线性浮点 / `IndigoRender` Metal | 端侧直通旁路 | 支持 |
| JPEG / PNG / HEIC | 原有 sRGB 渲染管线 | 旁路 | 保持原图管线 |

导出为 SDR sRGB；TIFF 为 8 位无压缩 RGB。153 项胶片与风格中包含 7 项实验模型。

## 构建与项目结构

项目使用 **SwiftUI（iOS / iPadOS）**、**Kotlin Multiplatform（共享核心）**、**Metal** 与 **Core ML**。

> **大体积资源包说明**：`Assets/native-grain8-v1.cxograinpack`（约 124 MB）、`Assets/drunet_rgb_512.mlpackage`（约 125 MB）与 `Assets/nafnet_rgb_512.mlpackage`（约 112 MB，NAFNet-SIDD-width32）均超过 GitHub 单文件 100 MB 限制，已通过 `.gitignore` 排除。首次构建前请从 Release 获取并放入 `Assets/` 目录，或使用 `scripts/export_denoise_models.py` 自行转换导出 Core ML 模型。

```sh
# 1. 编译 Kotlin Multiplatform 共享框架（CxoShared）
./build-shared.command

# 2. 刷新 Xcode 工程配置（新增/删减 Swift 文件后执行）
python3 iOS/gen_project.py

# 3. 编译 iOS 模拟器版本（无需签名）
./build-ios.command

# 4. 打包无签名真机 IPA（或在 Xcode 中打开 iOS/CXOFilmPack.xcodeproj 签名安装）
./build-ipa.command

# 5. 运行后端单元测试（验证降噪分块、对数编码与透视几何）
bash tests/run.sh
```

| 目录 | 内容 |
| --- | --- |
| `iOS/` | SwiftUI 应用源码（iPhone/iPad 双端布局、全屏构图模式、独立降噪面板、Metal/Core ML 后端）及 `gen_project.py` |
| `shared/` | Kotlin Multiplatform 共享模块（CXO FilmPack 1.1.0 胶片、RAW、颗粒、色彩管理与 `PhotoHooks` 桥接） |
| `native/` | LibRaw C/C++ 原生桥接源码（`cxo_raw.h` / `cxo_raw.cpp`）与 LibRaw vendor 源码 |
| `Assets/` | 胶片曲线、机身 RAW 标定数据、漏光/边缘素材、`models_manifest.json`（及本地放置的颗粒包/模型包） |
| `scripts/` | Core ML 降噪模型转换脚本（`export_denoise_models.py`） |
| `tests/` | 后端降噪分块与透视几何回归测试脚本与结果 |
| `tools/` | 相机标定与回归验证辅助工具 |
| `docs/` | 技术路线、前后端接入契约（`FRONTEND_HANDOFF_CONTRACT.md`）与效果对比图 |
| `THIRD_PARTY_NOTICES/` | 第三方开源与依赖许可声明 |

## 协议与致谢

本项目衍生自 [Macchen666816/CXO-FilmPack](https://github.com/Macchen666816/CXO-FilmPack)，原创代码和材料遵循[非商业使用协议](LICENSE)，**禁止未经授权的商业使用**；再分发时请保留本声明。第三方依赖与资源遵循各自许可，详见 [THIRD_PARTY_NOTICES](THIRD_PARTY_NOTICES)。

CXO FilmPack 与 DxO 无隶属关系，胶片名称、商标及第三方资源归各自权利人所有。仓库包含 LibRaw（CDDL 1.0）、Adobe DNG SDK、libjpeg-turbo、Little CMS 等开源项目的代码或许可说明。This software is based in part on the work of the Independent JPEG Group.
