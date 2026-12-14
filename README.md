<div align="center">

# CXO FilmPack for iOS & iPadOS

### 从 RAW 开始，把照片留在胶片里。

iPhone & iPad 胶片照片编辑器 · RAW 显影 · ProRAW / Indigo DNG · 开源 AI 降噪 · 自动透视与构图 · 香槟金悬浮 Liquid Glass 界面

[![Release](https://img.shields.io/github/v/release/alfred8huang/CXO-FilmPack-IOS?color=c5a572&label=版本)](https://github.com/alfred8huang/CXO-FilmPack-IOS/releases)
![Platform](https://img.shields.io/badge/iOS%20%7C%20iPadOS-SwiftUI%20%2B%20Liquid%20Glass-c5a572)
![Core](https://img.shields.io/badge/Core-Kotlin%20Multiplatform%20%2B%20Core%20ML%20%2B%20Metal-729678)
[![License](https://img.shields.io/badge/许可-禁止商用-a57762)](LICENSE)

[English](README.en.md) · [前后端接入契约](docs/FRONTEND_HANDOFF_CONTRACT.md) · [LibRaw 接入说明](docs/RAW-LibRaw-接入.md) · [iOS 性能优化总规划](docs/iOS-性能优化总规划.md) · [Releases](https://github.com/alfred8huang/CXO-FilmPack-IOS/releases) · [反馈问题](https://github.com/alfred8huang/CXO-FilmPack-IOS/issues)

</div>

在 iPhone 与 iPad 上给照片加入真实胶片色彩、颗粒、开源 AI 降噪与自动透视矫正。完整移植 CXO FilmPack 1.1.0 核心引擎（Kotlin Multiplatform + Metal 加速），支持 LibRaw（LLVM OpenMP 并行）相机 RAW 机身标定、Apple ProRAW 与 Project Indigo Linear DNG 显影，也可直接编辑 JPEG、PNG 与 HEIC。所有处理（含 Core ML 降噪与几何矫正）均在设备本地离线完成，无需上传。

## 本次版本重点改进

- **CPU + Metal GPU 协同调度与 RAW 性能大幅提升**：
  - **LibRaw + LLVM OpenMP 19.1.7 并行解码**：静态编译集成 LLVM OpenMP，多线程加速标准相机 RAW 解码与去马赛克，并优化临时 RGB16 缓冲映射以降低 48MP–61MP 大像素 RAW 峰值内存。
  - **Metal 双缓冲跨步流水线与零 CoW 回读**：升级 2-slot 双缓冲瓦片流水线（`MetalOutput`），持续重叠 CPU 瓦片准备与 GPU 着色计算，原地写回输出缓冲区消除大尺寸整图写时复制（Zero-CoW），支持快速抢占取消安全回收与 GPU 异常自动回退 CPU。
  - **分层只读 Metal LRU 缓存与空闲预热**：新增 `MetalBufferCache`（RGB LUT ≤ 24 MiB / HSV 参数 ≤ 6 MiB / 颗粒 ≤ 16 MiB，总稳态 ≤ 48 MiB），响应系统内存警告自动释放；启动空闲时轻量预热 Metal 管线，减少首帧与切胶片卡顿；新增只读性能遥测（`RenderTelemetry`）。
  - **有界 CPU 并行瓦片调度**：对 Display RGB 路径启用有界多线程瓦片处理；Camera RAW / Linear RAW 保持严格串行以确保零比特色彩一致。
- **ProRAW / Project Indigo DNG 显影与裁切修复**：
  - 修复 Apple ProRAW 只显示局部画面与 Project Indigo DNG 色彩/方向偏差问题，补全 DNG 1.7 `ProfileGainTableMap`、`RGBTables`、`DefaultCropOrigin` / `DefaultCropSize` 与方向坐标映射，确保 `IndigoRender.metal` GPU 与 CPU 路径逐像素一致。
- **本地照片库持久化与多轮崩溃安全加固**：
  - 新增 `PhotoLibraryStore`，自动持久化保存已导入照片、调色参数、当前选中项与导出设置（存储于本地应用目录且不占用 iCloud 备份），杀后台或重启应用后无缝恢复，可在设置中查看空间占用并一键清空。
  - 采用 **fail-closed 生命周期状态机**、**串行单调版本号写入**、**主/备双清单（`session.json` + `session.backup.json`）** 与 **隔离 `Staging/` + 持久化 `Pending/` 导入保护标记**：即使遇到启动恢复期切后台、写入失败（如磁盘满 `ENOSPC`）、进程强杀、清单损坏/缺失或目录权限受限，均优先保护本地照片并提供重试保存、重新加载不可读照片与重建图库索引入口。
- **导出流程稳定性修复与自动化回归测试**：
  - 修复单张/批量导出状态残留与重复触发问题；新增 Metal 管线/零 CoW/缓存/Indigo 回归测试（`tests/metal-pipeline-regression.sh`）、18 项照片库持久化与异常恢复回归测试（`tests/photo-library-regression.sh`）以及 LibRaw OpenMP 回归脚本（`tests/raw-regression.sh`）。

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

- **CXO FilmPack 1.1.0 引擎与 Metal GPU 渲染优化**：153 项胶片与风格，支持搜索、收藏、胶片缩略图预览与强度调整；融合式 Metal Compute 管线（`cxoFilm` / `cxoOutput` / `cxoNoiseMix`）将 RGB/HSV 胶片显影、颗粒叠加、WideGamut → sRGB 四面体输出 CMM 及 AI 降噪亮度/色度混合下沉至 GPU，配合 2-slot 双缓冲零 CoW 流水线、分层只读 LRU 缓存（`MetalBufferCache` ≤ 48 MiB）、空闲后台预热与启动 SHA-256 内核自检，在异常时自动无缝回退 CPU。
- **双轨 RAW 显影管线**：
  - **标准相机 RAW（LibRaw + LLVM OpenMP + 机身标定）**：使用集成 LLVM OpenMP 并行解码的 LibRaw 与机身标定数据进入线性工作空间，完整支持开源 AI 降噪与自动透视矫正。
  - **RAW 9（Apple ProRAW / Project Indigo DNG）**：走 Apple 线性浮点直通与修复后的 DNG 1.7 `IndigoRender` Metal 显影（完整支持增益图、RGBTables、裁切区域与方向映射），支持自动透视矫正，外挂 AI 降噪自动旁路（界面提示 `RAW 9 已端侧降噪 · 外挂 AI 降噪已旁路`）。
- **开源 AI 降噪（Core ML）**：支持 `DRUNet` 与 `NAFNet` 双模型，基于线性对数域 `512×512` 重叠分块与可分离 Hann 融合，支持亮度/色度独立降噪强度与 `DRUNet` Auto ISO / Sigma 控制；拖动滑块时跳过推理以保持流畅交互，全分辨率导出时异步执行并实时展示阶段进度。未检测到权重时自动安全降级，不影响透视与显影。
- **全屏构图与自动透视矫正**：集成可拖拽裁切框、12 种画幅预设与一键横竖翻转、回零吸附旋转拨盘（`-45° ~ +45°`），以及基于 LSD 消失点的自动透视分析（`关闭 / 垂直 / 水平 / 全自动`、矫正强度、自动去黑边、一键锁定预览角度与手动俯仰/滚转/偏航微调）。
- **本地照片库持久化与崩溃自愈**：导入的照片与调色/导出状态自动序列化保存并维护主备双清单与 `Staging/` / `Pending/` 跨进程导入保护，重启自动恢复；支持查看本地存储占用、重试保存/读取与重建图库索引。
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

# 5. 运行回归测试（降噪与透视 / Metal 管线与缓存 / 照片库持久化生命周期）
bash tests/run.sh
bash tests/metal-pipeline-regression.sh
bash tests/photo-library-regression.sh
```

| 目录 | 内容 |
| --- | --- |
| `iOS/` | SwiftUI 应用源码（iPhone/iPad 双端布局、全屏构图模式、独立降噪面板、Metal/Core ML 后端、`MetalBufferCache`、`RenderTelemetry`、`PhotoLibraryStore`）及 `gen_project.py` |
| `shared/` | Kotlin Multiplatform 共享模块（CXO FilmPack 1.1.0 胶片、RAW、颗粒、色彩管理与 `PhotoHooks` 桥接） |
| `native/` | LibRaw + OpenMP C/C++ 原生桥接源码（`cxo_raw.h` / `cxo_raw.cpp` / `cxo_trace.h`）与 LibRaw vendor 源码 |
| `Assets/` | 胶片曲线、机身 RAW 标定数据、漏光/边缘素材、内置开源许可、`models_manifest.json`（及本地放置的颗粒包/模型包） |
| `scripts/` | Core ML 降噪模型转换脚本（`export_denoise_models.py`）与 LLVM OpenMP 静态库构建脚本（`build-libomp.sh`） |
| `tests/` | 降噪分块、透视几何、Metal 双缓冲/零 CoW/缓存/Indigo、照片库持久化（18 项）与 LibRaw 回归测试脚本 |
| `tools/` | 相机标定与回归验证辅助工具 |
| `docs/` | 性能优化总规划（`iOS-性能优化总规划.md`）、前后端接入契约（`FRONTEND_HANDOFF_CONTRACT.md`）与效果对比图 |
| `THIRD_PARTY_NOTICES/` | 第三方开源与依赖许可声明（含 LLVM OpenMP 19.1.7） |

## 协议与致谢

本项目衍生自 [Macchen666816/CXO-FilmPack](https://github.com/Macchen666816/CXO-FilmPack)，原创代码和材料遵循[非商业使用协议](LICENSE)，**禁止未经授权的商业使用**；再分发时请保留本声明。第三方依赖与资源遵循各自许可，详见 [THIRD_PARTY_NOTICES](THIRD_PARTY_NOTICES)。

CXO FilmPack 与 DxO 无隶属关系，胶片名称、商标及第三方资源归各自权利人所有。仓库包含 LLVM OpenMP 19.1.7（Apache 2.0 with LLVM Exceptions）、LibRaw（CDDL 1.0）、Adobe DNG SDK、libjpeg-turbo、Little CMS 等开源项目的代码或许可说明。This software is based in part on the work of the Independent JPEG Group.
