# CXO FilmPack iOS — Apple RAW 9 线性直通切换与 App 瘦身交接文档

本文档记录当前工作区（基于 `09e5cea` 之后）完成的 **Apple RAW 9 线性直通管线（`.appleLinear`）接入、默认引擎切换、以及从 App 构建产物中剥离 LibRaw** 的全部改动、验证数据与后续构建/测试事项。技术架构与数据流图另见 `docs/RAW9-线性直通-技术路线.md`。

## 1. 背景与决策结论

- **目标**：相机 Bayer RAW 默认切换为 **Apple RAW 9（`CIRAWFilter`）硬件加速 + ANE AI 降噪线性重建**，以 Float32 线性 ProPhoto（ROMM）RGB 直通 CXO 胶片核心；同时从 App 打包产物中移除 `CxoRaw.xcframework`（LibRaw 0.22.3）与 `Assets/raw`（584 款机身标定 JSON），保留 `native/` 与 `Assets/raw/` 在 Git 仓库中不删，以备后续回退或对照。
- **此前 RGBA16 方案的实测依据**（3 张 Sony A7R V 60MP 9504×6336 RAW，`DSC01841/01842/01791.ARW`，无胶片 & Portra 400）：
  - **暗部降噪**：ISO 100 下暗部色度噪点降低 **40.7%–67.9%**，亮度噪点降低 **11.1%–23.7%**。
  - **曝光与色彩对齐（方案 B）**：显式将 `filter.baselineExposure = 0`（消除 Apple 默认 `+0.40 EV` 在 16-bit 量化前造成的平顶高光裁切）并将 `LinearRawMeta.exposureBiasEv` 校准至 `0.94` 后，`DSC01841/01842` 中间调曝光差降至 `+0.008 ~ +0.020 EV`，平均色差 $\Delta E_{76}$ 由 `7.25–7.86` 降至 `2.88–2.90`，`DSC01791` Portra 400 高光裁切由 `1.29%` 降至 `0.70%`。
- **机型支持评估**：
  - CXO 原版 LibRaw 路径受 `rawSupportsCamera` 限制仅覆盖 584 款标定机身，且开源 LibRaw 0.22.3 默认不支持 Nikon `HE / HE*`。
  - Apple 在 iOS 27 发布 RAW 9，并随系统更新增加支持机型。App 针对每张照片选择 `CIRAWFilter.supportedDecoderVersions` 中的最高版本。 [Apple RAW 9 技术说明](https://developer.apple.com/videos/play/wwdc2026/305/)

## 2. 改动文件清单

### 2.1 共享引擎（Kotlin / `CxoShared`）

- **`shared/src/commonMain/kotlin/dev/cxo/filmpack/engine/RawEngine.kt`**
  - `RawFilmPipeline.transformLinear(...)` 接收 Float32 线性 ProPhoto RGB 主图和分析样本，完成解码增益还原和线性显影后复用原版 RAW 的 `RawSensorToWorking`、`DngRenderingProfile`、`RawColorIntentEstimator`、HSV/RGB 动态网格烘焙及 `RawOriginalTone`。
  - `RawCameraProfiles.entries` 为 `by lazy`，不走 LibRaw 路径时不会读取 `Assets/raw/cameras.json`，因此 App 包内剔除 `Assets/raw` 不影响引擎初始化与运行。
- **`shared/src/commonMain/kotlin/dev/cxo/filmpack/engine/FilmEngine.kt`**
  - 新增线性 RAW 渲染任务准备入口，对接 `RawFilmPipeline.transformLinear`。
- **`shared/src/iosMain/kotlin/dev/cxo/filmpack/engine/IosBridge.kt`**
  - 通过 `IosBridgeKt.prepareLinearRawJob(...)` 传入 Float32 分析样本，通过 `renderBandFloat(...)` 逐带传入主图。

### 2.2 iOS 应用层（Swift）

- **`iOS/CXOFilmPack/Model/Look.swift`**
  - `RawPipeline` 新增 `.appleLinear` 枚举项（`original, appleLinear, apple`）。
- **`iOS/CXOFilmPack/Core/Pixels.swift`**
  - 新增 `LinearRawMeta` 与 `SourceImage.linearRawBuffer(...)`：
    - 自动选择 `CIRAWFilter.supportedDecoderVersions` 中的最高版本（第 7 节真机选中 RAW 9）。
    - 关闭苹果影调介入：`baselineExposure = 0`、`boostAmount = 0`、`boostShadowAmount = 0`、`localToneMapAmount = 0`、`extendedDynamicRangeAmount = 0`。
    - 主图与 256px 样本都用 `exposure = −2 EV` 和 `.RGBAf` 渲染到 `Linear ProPhoto / ROMM RGB`。传输时记为 `exposureBiasEv = +2.94` 与 `decoderRecoveryEv = +2.0`。共享引擎用 ×4 还原像素，并以 `+0.94 EV` 做胶片烘焙和场景意图估计。超过 64 MiB 的位图使用临时文件映射，逐带读取。
    - Apple ProRAW 与 Indigo DNG 路径保持不变。
  - 使用 `#if canImport(CxoRaw)` 条件隔离 `import CxoRaw`、`CameraRawSource.init(cacheURL:info:)` 及全部 `cxo_raw_*` 解码逻辑；无 `CxoRaw` 时提供私有占位 `init()` 保证 Swift 编译通过，并将历史 `.original` 请求自动路由到 `linearRawBuffer`。
- **`iOS/CXOFilmPack/Core/Renderer.swift`**
  - 在 `Renderer.prepare(...)` 中新增 `source.linearRaw` 分支，调用 `IosBridgeKt.prepareLinearRawJob(...)`。
- **`iOS/CXOFilmPack/Model/EditorModel.swift`**
  - 默认及所有回退 `RawPipeline` 统一改为 `.appleLinear`。
  - 启动初始化 `cameraRawPipeline` 时：在无 `CxoRaw` 构建下，若 `UserDefaults` 遗留 `"original"`，自动迁移为 `"appleLinear"`。
- **`iOS/CXOFilmPack/UI/ControlViews.swift`**
  - `SettingsView` 将 `RAW 9 线性（默认）` 置于首位；使用 `#if canImport(CxoRaw)` 隐藏 `原版 LibRaw` 选项与 `LibRaw 0.22.3 · CDDL 1.0` 声明，并同步更新管线说明文案。

### 2.3 工程配置与瘦身（Xcode 工程）

- **`iOS/gen_project.py` & `iOS/CXOFilmPack.xcodeproj/project.pbxproj`**
  - 从 `PBXFileReference`、`PBXBuildFile`、`Frameworks` 组及 `PBXFrameworksBuildPhase` 移除 `CxoRaw.xcframework`（约 `3.1 MB`，arm64 slice 约 `1.5 MB`）。
  - 在 `PBXResourcesBuildPhase` 后新增 `Strip LibRaw Body Profiles` 构建脚本阶段（`PBXShellScriptBuildPhase`），构建时执行：
    ```sh
    rm -rf "${TARGET_BUILD_DIR}/${UNLOCALIZED_RESOURCES_FOLDER_PATH}/Assets/raw"
    ```
    仅从 `.app` 产物中剥离约 `4.9 MB` 的 584 款机身标定 JSON，仓库中的 `Assets/raw/` 与 `native/` 目录保持原样。

### 2.4 新增文档

- `docs/RAW9-线性直通-技术路线.md`：RAW 9 线性直通架构、Mermaid 数据流图与早期方案 B 参数依据。本交接文档记录当前浮点入口和实测。
- `docs/RAW9-切换与瘦身-交接文档.md`：本交接文档。

## 3. 高光裁切与 EDR 对照

在 macOS 27.2.1 上用 Core Image 解码器版本 9 测试 Sony A7R V 样张。所有方案将基础曝光、明暗增益、局部影调设为 0。旧路径使用默认 Core Image 工作格式并输出 `.RGBA16`。新路径和 EDR 对照都用浮点工作格式及 `.RGBAf`，分别采用 −2 EV / EDR 0 与 0 EV / EDR 1。

在进入 CXO 显影之前，按每像素最大 RGB 通道统计直方图顶部。新路径先乘 4 还原到预压前的曝光单位。全尺寸 `DSC01791.ARW` 共 60,217,344 像素。

| Core Image 入口方案 | [0.95, 0.99) | [0.99, 1) | 等于 1 | (1, 1.25) | [1.25, 2) | ≥ 2 | 最大值 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 旧 RGBA16，0 EV，EDR 0 | 5,925 | 9,871 | 129,124 | 0 | 0 | 0 | 1.0000 |
| 新 RGBAf，−2 EV，EDR 0，还原 ×4 | 3,399 | 867 | 0 | 16,148 | 44,654 | 153,050 | 2.5819 |
| 对照 RGBAf，0 EV，EDR 1 | 3,348 | 867 | 0 | 16,177 | 43,576 | 154,293 | 2.5878 |

旧入口至少一通道达到 65535 的像素占 **0.2144%**，三通道均达到 65535 的占 **0.2142%**。新入口取消此整型截断，预压后的最大通道为 **0.6455**，没有通道触到 1。还原后 **213,852** 个像素高于 1，占 **0.3551%**。在 2000px 版本中，入口裁切由 **0.2022%** 降至 0，`DSC01841` 与 `DSC01842` 的两版入口均无裁切。0 EV / EDR 0 即使输出浮点，最大值也只有约 1（含浮点舍入误差），因此格式升级需要配合曝光预压。

EDR 1 和 −2 EV 都保留了超白细节。全尺寸对照里，EDR 1 相对 −2 EV 的中间调亮度差为 **+0.0033 EV**，平均色差 $\Delta E_{76}$ 为 **0.05**。将高光块归一到相同亮度后，两者的平均色度差为 **5.65 ΔE₇₆**。这是两种解码结果之间的差异。以 2000px 样张通过同一版 CXO 输出，Portra 400 中达到 sRGB 254 的像素占比如下。

| `DSC01791` 2000px | 任一通道 ≥ 254 | 三通道均 ≥ 254 |
| --- | ---: | ---: |
| LibRaw + 原版机身标定 | 0.3980% | 0.2296% |
| Apple RAW 9，−2 EV / EDR 0 | 0.7053% | 0.0897% |
| Apple RAW 9，0 EV / EDR 1 | 0.7048% | 0.1619% |
| Apple RAW 9，−2 EV / EDR 0，显影 −1 EV、高光 −50 | 0.4569% | 0.0179% |

采用 **−2 EV / EDR 0**。两种方案的超白范围接近，预压方案的 Portra 400 输出保留了更多高光通道差异。最终 sRGB 的胶片白点与入口是否裁切是两项不同的指标。

## 4. 从 RAW 解码到输出的处理顺序

1. `CIRAWFilter` 在可用的最高解码版本下做解码、相机白平衡和苹果机身色彩映射。主图与 256px 样本共用 Float32 线性 ROMM RGB 设置。
2. `prepareLinearRaw` 调用 `transformLinear`。主图和分析样本都先还原 ×4，然后用浮点应用用户曝光和相对白平衡。按 RGB 峰值从 0.9 开始对高光做连续肩部压缩，三个通道共享比例。高光、阴影、曲线和饱和度等控制仍在 RAW 显影阶段应用，感知 LUT 的采样坐标使用非线性编码，结果在线性空间中传递。
3. `RawColorIntentEstimator` 使用同样的显影结果、矩阵与净曝光偏置。胶片动态 HSV/RGB 网格按色温和净曝光偏置烘焙。`RawSensorToWorking` 在浮点中处理原版曝光曲线、线性工作空间矩阵及色域保护，随后进入原版胶片核心的线性 Q15 输入。映射或原色曲线产生宽色域编码值，颗粒也在输出色彩转换前叠加。
4. `RenderJob.finishOutput` 中的 `FixedWideGamutToSrgb` 做最终输出 ICC 转换，随后量化并封装为 RGBA8。边缘漏光及边框贴图在显示 sRGB 中按原有规则合成，这一步只做纹理叠加。曝光、白平衡、影调与胶片色彩处理都在输出转换前完成。

## 5. 离线 3×3 残差矩阵

用仓库 `native/` 的 LibRaw 0.22.3 包装器解码同一组 Sony ARW，以 `body-4087` JSON 和白平衡表生成参考。从两条管线提取进入胶片核心前的线性工作 RGB。2000px 结果按像素中心匹配两条管线的 1333/1334 行差，再取 8×8 块均值。每次用另外两张图的非近黑、非高光块拟合带稳健权重的 3×3 矩阵。将残差左乘 ROMM→工作空间矩阵后，作为留出图的 `prepareLinearRaw(matrix = ...)` 覆盖值。在线性域用 ROMM/XYZ D50 计算 Lab，净中间调 EV 取参考线性 Y 在 [0.10, 0.70] 内的平均 $\log_2(Y_\mathrm{Apple}/Y_\mathrm{LibRaw})$。另将无胶片结果经最终 ICC 输出后计算 sRGB D65 Lab。

| 留出样张 | 胶片前平均 ΔE₇₆，默认 → 拟合 | 胶片前中间调 ΔEV，默认 → 拟合 | 无胶片 sRGB 平均 ΔE₇₆，默认 → 拟合 |
| --- | ---: | ---: | ---: |
| `DSC01791` | 3.862 → **1.241** | −0.0833 → −0.0269 | 6.112 → 1.900 |
| `DSC01841` | 2.953 → **1.035** | +0.0131 → −0.0009 | 2.464 → 1.539 |
| `DSC01842` | 2.985 → **1.001** | +0.0091 → +0.0003 | 2.517 → 1.455 |

胶片前达到 1.5 的目标，但 `DSC01791` 的 166 个高亮块（参考最大线性通道 > 0.70）平均 ΔE₇₆ 从 **25.98 升至 33.50**。该过曝样张最终 Portra 400 的平均 ΔE₇₆ 从 7.508 降至 3.366。样张覆盖一款机身，其中 `DSC01841/01842` 来自相近场景，缺少受控肤色色卡来确认过渡。因此当前发布仍使用默认 ROMM→工作空间矩阵，残差仅保留为离线实验。设置页明确说明 Apple RAW 9 使用苹果机身色彩映射，支持的设备可用 ANE 加速降噪。

## 6. 构建与交付验证

已清理 `build/ios-dd` 和 `build/ipa-dd`，按顺序运行 `./build-shared.command`、`./build-ios.command`、`./build-ipa.command`。共享框架、iOS 模拟器 Debug、iOS 设备 Release 均通过。无签名 `CXOFilmPack.ipa` 通过 ZIP 完整性检查。条目中没有 `CxoRaw` 或 `Assets/raw/`，Release 可执行文件的动态依赖及符号中没有 LibRaw 或 `cxo_raw_*`。仓库内的 LibRaw 源码和机身标定继续用于离线对照。

第 3 至第 5 节的画质数据来自 macOS Core Image RAW 9 与同一份 Kotlin 共享引擎。iPhone 的 60MP 导出与 ANE 硬件证据见第 7 节。ProRAW / Indigo DNG 的实际导入导出仍待设备验证。

## 7. iPhone 真机 60MP 导出与 ANE 验证

2026-12-10 在 **iPhone 16 Pro Max（iOS 27.2.1，24B156）** 上测试 `DSC01791.ARW`。使用单独签名的 Release 诊断 App，复用正式版的 `SourceImage.makeBuffer`、`RenderQueue` 和 `Encoder`，从样张解码计时到 JPEG 原子写入完成。设置为全分辨率、Portra 400 强度 100、JPEG 品质 98，关闭颗粒、边缘缺陷和水印。该轮不挂 Instruments，计时不含诊断 App 启动和传文件。

| 默认显影，1 次完整导出 | 真机结果 |
| --- | ---: |
| 输出尺寸 | 9504 × 6336（60,217,344 像素） |
| RAW 解码与 Float32 位图生成 | 13.07 秒 |
| CXO 渲染（含任务准备） | 11.65 秒 |
| JPEG 编码与写盘 | 0.73 秒 |
| 总耗时 | **25.45 秒** |
| App 物理内存峰值 | **593.1 MiB**（621,858,312 字节） |
| JPEG 大小 | 15.60 MiB |

峰值使用 iOS `TASK_VM_INFO.ledger_phys_footprint_peak`，是进程启动以来的物理内存高水位。计时起点的当前物理内存为 26.9 MiB，解码结束时累计峰值为 544.4 MiB。该指标针对 App 进程，未合计系统服务或 ANE 独立占用。

编码前的 sRGB RGBA8 有 492,595 个像素至少一通道达到 254（**0.8180%**），其中 55,436 个像素三通道均达到 254（**0.0921%**）。将真机 JPEG 拷回 Mac，独立确认尺寸与 sRGB 色彩配置，并按最大 RGB 通道统计顶部六档。

| 真机 JPEG 最大通道值 | 250 | 251 | 252 | 253 | 254 | 255 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 像素数 | 81,532 | 77,992 | 76,534 | 79,185 | 90,339 | 392,531 |

JPEG 解码后，任一通道 ≥254 为 482,870（0.8019%），三通道均 ≥254 为 50,633（0.0841%）。这些是最终 SDR 输出的近白比例。第 3 节的 RAW 入口裁切率来自 macOS 线性缓冲。下节记录两档使用同一诊断版本的复测。

### 高光恢复复测

旧诊断 App 的一次运行在报告解码完成后退出，沙盒没有可验收的 JPEG 或结果文件。旧入口无条件返回退出码 0，无法从该记录定位正式渲染链的异常。新版诊断 App 使用独立启动入口，把解码、建计划、逐带渲染和原子写盘的结果持久记录到沙盒，失败时返回非零。正式渲染和编码代码未改。用同一份共享引擎在 macOS 回放了全尺寸的浮点样张，全部 6336 行通过。随后在同一台 iPhone 上使用新版诊断 App，顺序跑完高光恢复、默认显影、再次高光恢复。下表取相邻且解码耗时接近的后两次，两份输出均从设备读回并确认为 9504 × 6336 sRGB JPEG。

| 同一版本真机对照 | 默认显影 | −1 EV / 高光 −50 |
| --- | ---: | ---: |
| RAW 解码与 Float32 位图生成 | 8.17 秒 | 8.01 秒 |
| CXO 渲染（含任务准备） | 10.17 秒 | 12.33 秒 |
| JPEG 编码与写盘 | 0.31 秒 | 0.24 秒 |
| 总耗时 | **18.64 秒** | **20.58 秒** |
| App 物理内存峰值 | **597.7 MiB** | **605.8 MiB** |
| JPEG 大小 | 15.60 MiB | 10.63 MiB |
| 编码前任一通道 ≥254 | 0.8180% (492,595) | 0.4555% (274,296) |
| 编码前三通道均 ≥254 | 0.0921% (55,436) | 0.0190% (11,420) |
| 最终 JPEG 任一通道 ≥254 | **0.8062%** (485,457) | **0.3857%** (232,261) |
| 最终 JPEG 三通道均 ≥254 | **0.0844%** (50,831) | **0.0151%** (9,064) |

进程峰值分别为 626,740,624 和 635,177,568 字节。高光恢复在这组相邻测量中总耗时多 1.94 秒，CXO 渲染阶段多 2.17 秒。首次高光恢复的 RAW 解码花了 16.28 秒，端到端 29.61 秒，峰值 584.3 MiB。两次高光恢复的编码前高光计数完全一致。

| JPEG 最大 RGB 通道值 | 250 | 251 | 252 | 253 | 254 | 255 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 默认显影 | 83,777 | 80,329 | 78,730 | 79,659 | 88,355 | 397,102 |
| −1 EV / 高光 −50 | 4,048 | 6,053 | 9,551 | 17,233 | 36,640 | 195,621 |

这里的高光裁切率采用最终 SDR 输出的 ≥254 观测口径。第 3 节的 RAW 入口裁切率使用线性缓冲。

### ANE 硬件证据

设备记录的 `CIRAWFilter.supportedDecoderVersions` 为 7、8、9，本样张实际选择 **9**。另一次单独录制使用 Instruments 的 Core ML 模板加 Neural Engine instrument。导出的 `ane-hw-intervals` 表记录了 Core Image `CIEspressoWrapper` 下 `bayer_quarter_res_model.mil` 与 `bayer_model.mil` 各 **330 次** `Apple Neural Engine` 硬件预测，共 **660 次**，区间时长合计 **3.27 秒**。Apple 说明 RAW 9 的 Bayer Core ML 模型合并了去马赛克与降噪，硬件记录确认该模型在本次真机 RAW 解码上实际由 ANE 执行。3.27 秒是预测区间时长之和。 [Apple RAW 9 技术说明](https://developer.apple.com/videos/play/wwdc2026/305/)

### IPA 复检

本轮签名诊断 App 与发布包分开构建。对现有 `CXOFilmPack.ipa` 复检 ZIP 完整性、包条目和包内可执行文件。包内没有 `CxoRaw` 或 `Assets/raw/`，可执行文件中没有 LibRaw 动态依赖或 `cxo_raw_*`、`libraw_*` 符号。本轮未改写发布 IPA。

## 8. 正式版 App 连续导出验收

2026-12-10，在 iPhone 16 Pro Max（iOS 27.2.1，24B156）上安装现有 `CXOFilmPack.ipa` 的正式 Release 1.1（构建 1）。从 IPA 提取后仅对安装副本做开发签名。通过首页「从文件选取（含 RAW）」导入本地 `DSC01791.ARW`，设置曝光 −1.00 EV、高光 −50，使用 Agfa Precisa 100、JPEG 原尺寸。用户在同一会话内从「渲染并导出」及「重新渲染」连续执行三次，三次均显示「导出成功」。

| 次数 | 设备文件写入时间（纽约时间） | 渲染至写入（约） | App 物理内存采样峰值 |
| --- | --- | ---: | ---: |
| 1 | 23:43:23 | 20.8 秒 | 1142.1 MiB |
| 2 | 23:43:56 | 19.5 秒 | 1148.6 MiB |
| 3 | 23:44:21 | 22.7 秒 | 1139.4 MiB |

**本轮成功率为 3/3（100%）**。设备导出目录从 0 份 JPEG 增至 3 份，文件名中的 UUID 各异，回读文件的 SHA-256 一致。每张均为 9504 × 6336（60,217,344 像素）、sRGB IEC61966-2.1、10,365,444 字节。解码后，最大 RGB 通道 ≥254 的像素占 0.3827%（230,453 个），三通道均 ≥254 的像素占 0.0073%（4,395 个）。本轮使用 Agfa Precisa 100，第 7 节诊断 App 的 Portra 400 数据保留各自的测试条件。

通过 USB 用 Instruments Activity Monitor 录制 23:42:43–23:44:53，并按正式 App 的同一进程筛选 `activity-monitor-process-live`。从持续 CPU 活跃的首个采样点起，计到累积写入量增加约 10.37 MB 的采样点，并用对应的 JPEG 文件修改时间核对结束点。两端采样间隔约 1 秒，耗时为渲染开始至文件写入的估算值。内存为对应区间内 App 进程的 `memory-physical-footprint` 最大采样值，包含编辑器和预览占用。首次导出前约 647.8 MiB，追踪结束前约 646.6 MiB。

现有发布 IPA 已复检。ZIP 完整性通过，包内没有 `CxoRaw` 或 `Assets/raw/`，可执行文件没有 LibRaw 动态依赖或 `cxo_raw_*`、`libraw_*` 符号。发布 IPA 的 SHA-256 仍为 `a7319c043fe6998f28b8cb7031732274db57b8113cfa078138bb1f171760d42a`。

## 9. 正式版 60MP 导出内存优化

### 内存差异定位

第 8 节正式版首次导出前的进程物理内存为 647.8 MiB，最高采样为 1148.6 MiB。第 7 节独立诊断 App 的暖机恢复测试从 26.8 MiB 开始，内核进程峰值为 605.8 MiB。诊断 App 直接从文件进入导出队列，正式版先经过导入、RAW 预览和胶片预览。两轮所用胶片和内存统计口径各有差异。约 621 MiB 的导出前差距说明主要差异在进程进入全尺寸导出前就已存在。

本轮第一阶段将 Core Image RAW 图和 Swift/Kotlin 分带桥接放进短生命周期的自动释放池，RAW 图释放后清理 Core Image 上下文缓存，并在 JPEG 编码前释放解码输入和渲染计划。 [Apple CIContext 缓存回收说明](https://developer.apple.com/documentation/coreimage/cicontext/clearcaches%28%29)

正式版同设置三连测的 JPEG 均与第 8 节逐字节相同。后半段胶片渲染的内存下降，三次峰值分别为 965.1、1154.8、1041.1 MiB。第二次在前一份 JPEG 写入后约 3 秒进入下一轮 RAW 解码，进程从 917.6 MiB 升到 1154.8 MiB，最高点移到了下一次解码初期。这是进程级采样，暂无法把当时的驻留字节逐项分配给 Core Image、桥接或 UI。

60.2 MP 的 RGBA Float32 输入容量为 918.8 MiB，已由文件映射缓冲承载。RGBA8 整图输出容量另有 229.7 MiB。第二阶段复用临时文件映射来承载大型 Float32 RAW 导出的 RGBA8 输出，使系统可回收文件页。临时文件在映射时解除目录链接，映射随结果释放。无法为输出建立映射时仍可用原先的内存缓冲。RAW 9 解码参数、分带像素处理和 ImageIO 编码沿用同一实现。

### 最终版真机复测

2026-12-11，在同一台 iPhone 16 Pro Max（iOS 27.2.1，24B156）上安装最终 Release IPA 的开发签名副本。从正式界面重新导入 DSC01791.ARW，使用曝光 −1.00 EV、高光 −50、Agfa Precisa 100、JPEG 质量 98、原尺寸、无水印。三次均显示「导出成功」。回读的三份 JPEG 均为 9504 × 6336、sRGB、10,365,444 字节，与第 8 节基准逐字节一致，共用 SHA-256 `a078657824de04d8a202239dc55d452be19cc65eea6c81301c8186824e73c2a0`。

| 次数 | 基准峰值 | 最终峰值 | 基准耗时 | 最终耗时 |
| --- | ---: | ---: | ---: | ---: |
| 1 | 1142.1 MiB | 1061.6 MiB | 20.8 秒 | 20.6 秒 |
| 2 | 1148.6 MiB | 1039.7 MiB | 19.5 秒 | 19.5 秒 |
| 3 | 1139.4 MiB | 1053.2 MiB | 22.7 秒 | 19.7 秒 |

三次最高采样峰值从 **1148.6 MiB 降到 1061.6 MiB**（−87.0 MiB，−7.6%）。中位耗时从 20.8 秒降到 19.7 秒。JPEG 刚写完时，采样从第 8 节的 920.2～927.9 MiB 降到 676.6～678.9 MiB，差约 241～250 MiB，与转移到文件映射的 229.7 MiB RGBA8 整图输出同量级。最终三次最高点均出现在 RAW 解码初期。最终版启动后、导入前约 26.6 MiB，首次导出前的预览阶段最后一个采样为 663.1 MiB，与诊断 App 的差距仍集中在导入和预览之后、导出之前。该段是进程级占用，当前未按分配类别细分。

新旧使用同一 USB Instruments Activity Monitor 口径。最终写盘时间为纽约时间 00:15:58、00:16:27、00:16:51。耗时按约 1 秒间隔的采样估算，从进入全尺寸解码到 JPEG 写入，以进程磁盘写入增量及设备文件修改时间对齐。峰值是对应窗口内正式 App 进程的最大 `memory-physical-footprint` 采样值。

最终版通过 iOS 设备 Release 和模拟器 Debug 构建。IPA 的 401 个文件条目中仅 App 可执行文件相对第 8 节发生变化。ZIP 完整性、包条目、动态依赖和链接符号检查通过，IPA 内无 `CxoRaw`、`Assets/raw/` 或 LibRaw 依赖和符号。最终 IPA SHA-256 为 `342d99044fe7845dc27ea532a3e0a176d51df516f7a9b3a59a55c4a59fb0e828`。

## 10. 导入到首次导出之间的内存分析

本节复用第 9 节的正式版 Instruments Activity Monitor 追踪和同一进程（PID 53631）。按要求只做离线分析，没有改动 App 源码或重跑真机导出。第 9 节保留三次峰值、耗时和 JPEG 字节对照。

| 纽约时间 | 进程物理内存 | 采样状态 |
| --- | ---: | --- |
| 00:15:04.344 | 26.6 MiB | 导入前，CPU 3.1% |
| 00:15:10.526 | 567.0 MiB | 首轮导入和预览活动期间，CPU 49.3% |
| 00:15:15.646 | 298.4 MiB | 这段写盘活动结束，CPU 112.5% |
| 00:15:36.132 | 663.1 MiB | 首次全尺寸解码前最后一个采样，CPU 100.8% |
| 00:15:37.190 | 950.3 MiB | 首次全尺寸解码窗口首个采样 |
| 00:17:12.063 | 667.4 MiB | 第三次 JPEG 写入后约 20 秒，采样 CPU 0% |

00:15:15.646 至 00:15:36.132 没有新增进程磁盘写入，物理内存净增 364.7 MiB。663.1 MiB 发生在进程仍忙的采样点。第三次导出后的空闲采样仍接近同一物理占用，当时进程压缩内存列为 570.3 MiB，而首次导出前为 34.8 MiB。两列各有统计口径，不能相加或用差值推算某个缓存。现存追踪只有进程计数器，缺少分配栈、VM 区域和 App 阶段标记。离线导出的进程账本也只有进程级 CPU 和磁盘统计，因此无法把这段占用准确分摊给 RAW 9、图形界面或 Kotlin/Native。

### 可定位的持有关系

以下为按 9504 × 6336 样张的纵横比估算的像素容量，不代表 Instruments 实测的驻留字节。

| 预览数据 | 估计容量 | 持有位置 |
| --- | ---: | --- |
| 2000 长边线性 RGBA Float32 输入 | 约 40.7 MiB | `SourceImage.linearBuffers` 与当前 `previewBuffer` 共享同一份 `Data` |
| 360、180 长边线性输入和 256 长边分析样本 | 合计约 2.3 MiB | `SourceImage`，360 输入也由 `Photo.thumb` 共享 |
| 2000 长边原图及当前胶片预览 RGBA8 | 合计约 20.3 MiB | `EditorModel.original`、`result` 对应的图像提供者 |
| 180 长边胶片卡片及 360 长边照片条 | 每项约 0.08 MiB 和 0.33 MiB | 卡片由模型与可见视图持有，照片条由 `Photo` 持有 |

对一张照片，三组主要可见像素约 **63 MiB**，另有胶片卡片、导出面板和图形界面自身的开销。单清缩略图或只删 `SourceImage` 字典项，解释不了几百 MiB 的差距。清 2000 缓冲时还需放掉模型和旧预览任务持有的同一份输入，否则像素内存仍被引用。

### 优化位置

- 优先减少预览分带临时分配。当前每 16 行会复制 Swift 输入段，再新建 Kotlin RGB 输入、色彩输出、ARGB 和编码桥接缓冲。2000 长边单个预览约 84 个分带，原图、胶片图和滑块更新都会走这条路。可先在预览任务内按带宽复用这些缓冲。保留相同的数值运算、行坐标和胶片处理，避免把调整扩展到 JPEG 路径。已有的分带自动释放池处理 Swift／Objective-C 临时对象，追踪未能量出 Kotlin 堆对此次波动的贡献。
- 在渲染队列上为 2000 长边 Float32 输入设置保留策略。当前照片编辑时保留热输入，切图或收到内存警告时淘汰非当前照片的 2000 长边条目，并取消已过时的预览请求。可见的 RGBA8 原图和效果图可继续显示。单张样张清掉该输入最多对应约 40.7 MiB 像素容量，实际回落取决于引用和系统账本。360 缩略图和 256 色彩意图样本体积较小，保留可避免反复触发 RAW 9。
- 给胶片卡片缓存设数量或字节上限，并合并同键的待执行请求。预览解码已使用短生命周期的 RAW filter、`cacheIntermediates: false`，结束后也会调用 `clearCaches()`。现有轨迹不足以决定是否值得重建 Core Image 上下文或改变预览解码尺寸。

现有 IPA 的 SHA-256 与第 9 节相同，沿用该节已验证的无 LibRaw 发布产物。上述优化尚未实施，因此没有新增峰值、耗时或 JPEG 对照结果。
