<div align="center">

# CXO FilmPack for iOS & iPadOS

### 从 RAW 开始，把照片留在胶片里。

iPhone & iPad 胶片照片编辑器 · RAW 显影 · ProRAW / Indigo DNG · 开源 AI 降噪 · 自动透视与构图 · 香槟金悬浮 Liquid Glass 界面

[![Release](https://img.shields.io/github/v/release/alfred8huang/CXO-FilmPack-IOS?color=c5a572&label=版本)](https://github.com/alfred8huang/CXO-FilmPack-IOS/releases)
![Platform](https://img.shields.io/badge/iOS%20%7C%20iPadOS-SwiftUI%20%2B%20Liquid%20Glass-c5a572)
![Core](https://img.shields.io/badge/Core-Kotlin%20Multiplatform%20%2B%20Core%20ML%20%2B%20Metal-729678)
[![License](https://img.shields.io/badge/许可-禁止商用-a57762)](LICENSE)

[English](README.en.md) · [v1.1.2 更新说明](docs/v1.1.2-更新说明.md) · [前后端接入契约](docs/FRONTEND_HANDOFF_CONTRACT.md) · [LibRaw 接入说明](docs/RAW-LibRaw-接入.md) · [iOS 性能优化总规划](docs/iOS-性能优化总规划.md) · [Releases](https://github.com/alfred8huang/CXO-FilmPack-IOS/releases) · [反馈问题](https://github.com/alfred8huang/CXO-FilmPack-IOS/issues)

</div>

在 iPhone 与 iPad 上给照片加入真实胶片色彩、颗粒、开源 AI 降噪与自动透视矫正。完整移植 CXO FilmPack 1.1.0 核心引擎（Kotlin Multiplatform + Metal 加速），支持 LibRaw（LLVM OpenMP 并行）相机 RAW 机身标定、Apple ProRAW 与 Project Indigo Linear DNG 显影，也可直接编辑 JPEG、PNG 与 HEIC。所有处理（含 Core ML 降噪与几何矫正）均在设备本地离线完成，无需上传。

## 本次版本重点改进（模型外置瘦身 + 质感人像精修 + 物理光学镜头虚化）

- **统一外置 AI 模型架构与 IPA 瘦身（解决 LiveContainer 安装 OOM）**：
  - `build-ipa.command` 默认将大体积 `.mlpackage` / `.mlmodelc`（`drunet_rgb_512`、`nafnet_rgb_512`、`DepthAnythingV2SmallF16`）移出主 `.app` 包体至 `outputs/IPA/ExternalModels/`（主包仅保留 `models_manifest.json`），将主 IPA 体积压缩至 **~220 MB 以下**，彻底解决 LiveContainer 重签名与安装阶段爆内存重启问题；如需全量内置打包，可执行 `CXO_EMBED_AI_MODELS=1 ./build-ipa.command`。
  - 应用启动自动创建 `Documents/Models/`，支持按 **`Documents/Models/` > `Bundle/Assets/`** 优先级自动检索（同时兼容 `.mlpackage` 与已编译 `.mlmodelc`）。
  - App 内 **设置 → AI 模型** 以及降噪/虚化面板空状态均支持 **`fileImporter` 一键导入 `.mlpackage` / `.mlmodelc` / `.zip`**（内置 Apple `Compression` 流式解压，零第三方依赖），并支持查看占用空间与单模型删除释放空间。
- **统一 5 阶段无损渲染管线（全格式打通）**：
  - 严格按 **① 外置 AI 降噪（仅相机 RAW）→ ② 物理光学镜头虚化（16-bit 线性空间，全格式开放）→ ③ 胶片显影 & 几何透视 → ④ 质感人像高低频精修 → ⑤ 胶片颗粒 + 边缘漏光** 执行，确保焦外高光吃满 16-bit 线性宽容度、人像适配 Indigo 双色彩模式，且胶片颗粒永远自然覆盖在皮肤与焦外之上。
- **质感人像精修（Apple Vision + Metal 高低频分离）**：
  - 基于 `VNDetectFaceLandmarksRequest` 一次检测多人脸并缓存至照片对象；严格抠除双眼、睫毛、眉毛、嘴唇、鼻孔边缘并叠加 YCbCr 肤色色度权重，防止头发丝、眼镜框与衣领被磨糊；无人脸风景照自动安全旁路。
  - Metal 保边双边高低频分离（默认保留 **65%** 毛孔与肤质防塑料脸），支持磨皮强度、肤质保留、肤色提亮均匀、淡化黑眼圈（保留卧蚕立体感）、淡化法令纹、亮眼/眼神光、自然洁牙与轻度瘦脸（上限 35% 脸颊内侧余弦衰减，不拉歪背景直线）。
- **物理级光学镜头虚化（三路深度估计 + 6 款经典光学预设）**：
  - **三路深度估计与缓存**：优先读取硬件视差/深度辅助数据（自动对齐 EXIF 方向）→ 次选外置/内置 `DepthAnythingV2SmallF16`（ANE 推理）→ 兜底 Vision 人像分割软过渡距离场（导入深度模型后自动升级）。
  - 内置 **徕卡 Summilux、徕卡夜神（Noctilux）、蔡司旋焦（Biotar）、蔡司 Planar、泡泡焦外、标准多边形** 6 款光学预设，Metal 空间可变散景核完整模拟前景/背景防漏色（无边缘光晕 Halo）、口径蚀（边缘猫眼切角）、切向旋焦、球差奶油中心/泡泡亮环、7/9/11 叶片多边形 SDF、线性 HDR 点状高光保护与轴向色散（LoCA）。
  - **分级渲染与点击对焦**：拖动滑块时走半分辨率 20-tap 快速核保证流畅预览，静止与全分辨率导出自动升级 56-tap 黄金螺旋高精度核；开启虚化时支持单指轻点主画布重设对焦点并弹出短时对焦框。
- **双端 UI 接入与胶片品牌图标**：
  - 遵循 Apple HIG `44pt` 最小触控热区与 Liquid Glass 封装（无 Glass-on-Glass 嵌套）：iPhone 底部模块栏新增「人像」「虚化」，iPad `CustomizeView` 接入 `PortraitSection` 与 `BokehSection`，均支持总开关、长按对比原图与重置本组。

## IPA 安装与外置 AI 模型使用说明（LiveContainer / 侧载必读）

自本版本起，官方打包脚本 `./build-ipa.command` 默认采用**「瘦身主包 + 外置模型」**结构，以避免 LiveContainer / 自签工具在重签名 450 MB+ 大包时因内存不足（OOM）闪退或重启：

1. **安装主包（`CXOFilmPack.ipa`，约 ~220 MB 以下）**
   - 直接通过 **LiveContainer**、TrollStore、AltStore、SideStore 或 Xcode 安装 `CXOFilmPack.ipa`。
   - 不导入任何外置 AI 模型时，**所有 153 项胶片显影、RAW/ProRAW/Indigo DNG 解码、全屏构图透视、质感人像精修、硬件视差/人像分割光学虚化**均可直接使用，不会报错。
2. **按需导入外置 AI 模型（解锁相机 RAW AI 降噪 & 全场景 AI 景深虚化）**
   - 打包产物中的 `outputs/IPA/ExternalModels/` 包含外置模型包：
     - `drunet_rgb_512.mlpackage`（DRUNet 相机 RAW AI 降噪，支持 Auto ISO / Sigma）
     - `nafnet_rgb_512.mlpackage`（NAFNet 相机 RAW AI 降噪）
     - `DepthAnythingV2SmallF16.mlpackage`（可选，Depth Anything V2 通用全场景深度估计，解锁风景/静物/RAW 完整物理虚化）
   - **方式 A（推荐，直接下载后移入 `Documents/Models/`）**：下载对应模型包（如为 `.zip` 请先在「文件」App 中点一下解压得到 `.mlpackage` 文件夹），然后直接移动/拷贝到：
     - 普通安装 / 巨魔 / Xcode：**「文件」App → 我的 iPhone / 我的 iPad → CXO FilmPack → Models**
     - LiveContainer：**「文件」App → 我的 iPhone / 我的 iPad → LiveContainer → Data → Application → CXO FilmPack → Documents → Models**（首次打开 App 后会自动创建 `Models` 文件夹）
     - 放好后返回 App 即可自动识别（在「设置 → AI 模型」中显示「已外置」，无需重复占用双份导入空间，也支持一键删除释放空间）。
   - **方式 B（备选，App 内导入）**：若不方便找容器路径，也可在 App 内 **设置 → AI 模型 → 导入外置模型（`.mlpackage` / `.zip`）**（或降噪/虚化面板提示卡片）直接选取导入。
3. **开发者全量内置打包选项**
   - 如需将 `Assets/` 下的所有 AI 模型重新打进单一 IPA（适合 Xcode 真机直装或 TrollStore），运行：
     ```sh
     CXO_EMBED_AI_MODELS=1 ./build-ipa.command
     ```

## 历史版本重点改进（v1.1.2）

- **iPad 导出性能、防崩溃与照片栏滚动修复**：
  - 引入 `SourceImageBufferPool` 内存池与导出后主动回收机制，收口全分辨率编码/导出内存峰值，彻底修复 8 GB iPad（如 iPad Pro 11" 第三代）导出变慢及「导完一次再点图片闪退」问题；禁止 2000px 预览回写常驻 `originalThumb`（常驻缩略图严格 `<= 360px`）。
  - 修复 iPad 右侧照片栏（`PhotoGridPanel`）在照片数量较多时无法向下滑动的布局问题。
- **Project Indigo DNG 解码降级与 A+B 双色彩模式重构**：
  - `CIRAWFilter` 升级为降序版本自动降级回退（每次回退新建实例，保持 `scaleFactor = 1.0`），修复部分 Project Indigo DNG 强选高版本解码失败的问题；修复 DNG 1.7 `MaskSubArea`（Tag 52536）宽高反转并补全防溢出/类型/安全整数校验。
  - 设置页新增 **Indigo DNG 双模式切换**：**线性直通（高宽容度，默认）**仅应用 `GainMap2` 并保留 Float32 高光 `> 1.0` 宽容度进入 `RawEngine`；**Adobe 原厂色彩（SDR）**完整应用 `GainMap2 + RGBTables` 与语义蒙版输出 16-bit sRGB 直入 `FilmEngine`，消除双重 S 曲线与过曝。
  - 严格隔离普通 Apple ProRAW（不受 Indigo 模式影响），引入 `indigoModeVersion` 单调版本号保护异步预览/缩略图/导出竞态，导出签名纳入模式并在中途切换时拦截旧结果发布。
- **120 MP 超高像素相机 RAW 与哈苏中画幅标定支持**：
  - 将 LibRaw 相机 RAW 解码上限从 64 MP 提升至 **120 MP**（`max_raw_memory_mb = 1280`），加固 64 位缓存/缩放索引运算，并在超 50 MP 解码前主动回收缓冲池腾出 Jetsam 空间。
  - 新增 `cameraCalibrationCandidates` 兼容 LibRaw 哈苏传感器后缀命名，实测 **Hasselblad X2D II 100C（105.3 MP `.3fr`）** 与 **Sony A7R V（60.2 MP `.arw`）** 均命中原生机身标定且串行/OpenMP 3 线程逐字节一致。
- **102 MP 大 RAW 滑块 ~700× 预览提速与相册/文件导入全链路重构**：
  - 修复 `RawEngine.sampleFor()` 在拖动非曝光滑块时反复重读全分辨率（612 MB / 102 MP）磁盘缓存的问题，引入 320px 预览基准样本缓存与 `PostProcessTransform` 优化，102 MP 哈苏 `.3fr` 调色滑块预览由数秒降至 **~4 ms**，同时保持全分辨率导出逐字节一致。
  - 相册导入升级为 `PHAssetResourceManager` 原件直读（`preferredItemEncoding: .current`），避免哈苏 `.3fr` 等相机 RAW 被降级为 ~11 MP JPEG 代理。
  - 重构文件与文件夹导入流程：改用 UIKit `DocumentPickerPresenter`（`asCopy: true`），补齐 `Info.plist` 文件共享、`LSSupportsOpeningDocumentsInPlace` 与 `.onOpenURL`（支持系统「文件」App 直接「打开方式 → CXO FilmPack」及「我的 iPhone → CXO FilmPack」本机文件夹直读），统一提供带进度条、耗时与一键取消的 `ImportCard`，并固定 `build-ipa.command` 输出路径为 `outputs/IPA/CXOFilmPack.ipa`。
  - **批量大 RAW 导入秒进工作台与按需懒解码**：导入拷贝阶段不再抢占解码 I/O，文件入库完成后立刻以内嵌预览进入工作台（不再弹窗锁屏等待解码）；取消后台对未选中大 RAW 的抢先全解，严格按需只解码当前查看的照片，切图时自动取消旧解码优先响应新图，索引图/照片条/构图编辑器同步兼容内嵌预览。
- **扩展自动化回归测试套件**：
  - 新增 `tests/indigo-regression.sh`（7 项核心管线 + 5 项受控异步时序验证）、`tests/v112-ipad-regression.sh`、`tests/raw-preview.sh` 与 `tests/raw-import-regression.swift`，并扩展 `tests/raw-regression.sh` 覆盖 61 MP / 102 MP 真实大文件，与既有 Metal 管线及 18 项照片库持久化回归全部通过。详见 [v1.1.2 更新说明](docs/v1.1.2-更新说明.md)。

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
  - **标准相机 RAW（LibRaw + LLVM OpenMP + 机身标定，最高 120 MP）**：使用集成 LLVM OpenMP 并行解码的 LibRaw 与机身标定数据进入线性工作空间（支持 Sony A7R V 61 MP、Hasselblad X2D II 100C 102 MP 等高像素机身），完整支持开源 AI 降噪与自动透视矫正。
  - **RAW 9（Apple ProRAW / Project Indigo DNG）**：Apple ProRAW 走线性浮点直通；Project Indigo DNG 支持解码器版本自动回退与「线性直通（高宽容度）」/「Adobe 原厂色彩（SDR）」双模式 `IndigoRender` Metal 显影，支持自动透视矫正，外挂 AI 降噪自动旁路（界面提示 `RAW 9 已端侧降噪 · 外挂 AI 降噪已旁路`）。
- **开源 AI 降噪（Core ML）**：支持 `DRUNet` 与 `NAFNet` 双模型，基于线性对数域 `512×512` 重叠分块与可分离 Hann 融合，支持亮度/色度独立降噪强度与 `DRUNet` Auto ISO / Sigma 控制；拖动滑块时跳过推理以保持流畅交互，全分辨率导出时异步执行并实时展示阶段进度。未检测到权重时自动安全降级，不影响透视与显影。
- **全屏构图与自动透视矫正**：集成可拖拽裁切框、12 种画幅预设与一键横竖翻转、回零吸附旋转拨盘（`-45° ~ +45°`），以及基于 LSD 消失点的自动透视分析（`关闭 / 垂直 / 水平 / 全自动`、矫正强度、自动去黑边、一键锁定预览角度与手动俯仰/滚转/偏航微调）。
- **本地照片库持久化与崩溃自愈**：导入的照片与调色/导出状态自动序列化保存并维护主备双清单与 `Staging/` / `Pending/` 跨进程导入保护，重启自动恢复；支持查看本地存储占用、重试保存/读取与重建图库索引。
- **颗粒与后处理**：99 种内置真实胶片颗粒，支持曝光、对比度、高光/阴影、色温/色调等调色参数，以及漏光与边缘做旧效果。
- **批量工作流与索引图**：支持分模块复制/粘贴设置、一键同步全部照片、批量导出与生成多图索引图（Contact Sheet）。
- **无损与高质导出**：支持 JPEG（质量 1–100）或无压缩 RGB8 TIFF，保留原尺寸或按需缩放，导出界面实时显示 RAW 读取 / AI 降噪 / 胶片显影 / 透视分析 / 输出进度。

## 格式与兼容性

| 输入 | 显影管线 | AI 降噪 | 自动透视与裁切 |
| --- | --- | --- | --- |
| 标准相机 RAW（ARW / NEF / RW2 / CR2 / 3FR / DNG 等，最高 120 MP） | LibRaw + 机身标定 | 支持（Core ML 线性域） | 支持 |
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

# 5. 运行回归测试（降噪与透视 / Metal 管线与缓存 / Indigo 双模式与时序 / iPad 内存与导出 / 照片库持久化 / LibRaw）
bash tests/run.sh
bash tests/metal-pipeline-regression.sh
bash tests/indigo-regression.sh
bash tests/v112-ipad-regression.sh
bash tests/photo-library-regression.sh
bash tests/raw-regression.sh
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
