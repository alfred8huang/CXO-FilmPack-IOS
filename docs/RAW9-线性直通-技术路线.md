# Apple RAW 9 线性直通 CXO 胶片核心 · 技术路线

## 一、核心思路

传统的手机胶片滤镜大多作用于已被压平的 sRGB 图像；而纯 CPU 版 LibRaw 虽然能输出传感器线性数据，但缺少硬件加速与高感 AI 降噪，且受限于逐机身 Profile 收录列表。

**RAW 9 线性直通方案**结合了两者的优势：

- **前端（解码与降噪）**：利用 Apple `CIRAWFilter`（RAW 9）的 Apple Silicon GPU + ANE 硬件加速去马赛克与 AI 高感降噪，同时关闭苹果默认的局部提亮、全局 S 曲线、EDR 与机身隐式曝光偏置，输出纯净的 **16-bit 线性 ProPhoto RGB（Linear ROMM RGB, D50）**。
- **中后端（胶片显影）**：复用 `CxoShared` 的 Linear DNG / ProPhoto 线性入口，完整保留 **线性工作空间显影、场景统计自适应高光肩部、色温动态烘焙 HSV 网格（S17×H91×V12）、32769 点 Q15 曲线与 99 种真实扫描颗粒**。

---

## 二、三条 RAW 解码管线对比总览

```mermaid
flowchart LR
    RAW["相机 RAW 文件<br/>(ARW · NEF · RW2 · CR2)"]

    LIB["原版 LibRaw (.original)<br/>传感器线性 RGB16"]
    RAW9["Apple RAW 9 线性 (.appleLinear)<br/>ANE AI 降噪 · 16-bit 线性 ROMM"]
    APPLE["苹果 RAW sRGB (.apple)<br/>默认提亮与 Gamma 压缩"]

    CORE["CXO 线性胶片核心<br/>场景高光肩部 · 动态 HSV 网格 · Q15 曲线"]
    SRGB["sRGB 胶片入口<br/>静态色彩映射 · 无高光统计"]

    RAW --> LIB
    RAW ==> RAW9
    RAW --> APPLE

    LIB --> CORE
    RAW9 ==> CORE
    APPLE --> SRGB
```

---

## 三、RAW 9 线性直通内部数据链路（方案 B 基准）

```mermaid
flowchart LR
    A["1. CIRAWFilter 解码<br/>(RAW 9 · 硬件加速 · ANE AI 降噪)<br/>As-Shot 白平衡"]
    B["2. 线性 ROMM 16-bit 渲染<br/>(boost / localToneMap / EDR = 0)<br/>baselineExposure = 0"]
    C["3. 色彩矩阵与曝光对齐<br/>(Linear ProPhoto → Working)<br/>exposureBiasEv = +0.94 EV"]
    D["4. 场景统计与网格烘焙<br/>(256px 线性样图估算高光肩部)<br/>neutralTemperature 驱动色温烘焙"]
    E["5. 线性胶片显影<br/>(HSV S17×H91×V12 / 65³ RGB 网格)<br/>32769 点 Q15 曲线 · 线性强度混合"]
    F["6. 颗粒与色彩管理输出<br/>(99 种原分辨率真实颗粒)<br/>宽色域 → sRGB (JPEG / RGB8 TIFF)"]

    A ==> B ==> C ==> D ==> E ==> F
```

---

## 四、关键色彩空间与参数契约

| 阶段 | 参数 / 接口 | 设定值与作用 |
| --- | --- | --- |
| **解码器版本** | `CIRAWFilter.decoderVersion` | 优先取 `supportedDecoderVersions` 最高版本（含 RAW 9），启用 ANE AI 降噪与细节重建 |
| **关闭数码曲线** | `boostAmount` / `boostShadowAmount` / `localToneMapAmount` / `extendedDynamicRangeAmount` | 全部设为 `0`，避免苹果默认提亮与高光压缩破坏线性动态范围 |
| **防止 16-bit 预裁切** | `filter.baselineExposure` | 显式归零（`0`），消除各机身私加的隐式曝光增益，避免在量化至 `[0, 65535]` 前削平高光 |
| **线性输出色域** | `CGColorSpaceCreateLinearized(CGColorSpace.rommrgb)` | 无 Gamma 编码的 Linear ProPhoto RGB（D50），与 `DngRenderingProfile.sensorToWorking()` 严格对齐 |
| **16-bit 映射** | `.RGBA16`（小端无符号 `0...65535`） | 以 `sourceScale = 1.0 / 65535.0` 线性映射至 DxO Q15（`0...32767`） |
| **曝光偏置对齐** | `LinearRawMeta.exposureBiasEv` | **推荐 `+0.94`（方案 B）**（理论中性为 `0.84`，`+0.94` 对齐机身标定实测亮度） |
| **白平衡与色温** | `filter.neutralTemperature` → `temperatureKelvin` | 仅用于动态烘焙胶片 HSV/RGB 网格与高光色域控制，不二次乘白平衡系数 |
| **场景高光统计** | 256px 线性样图 | 供 `RawColorIntentEstimator` 评估整图亮度分布与高光肩部滚落 |

---

## 五、Sony A7R V（60MP）全分辨率 AB 实测摘要

基于 3 张 Sony ILCE-7RM5（9504×6336，ISO 100）实测对比（`outputs/raw9-ab-compare/report.md`）：

- **暗部降噪收益显著**：即便在 ISO 100 下，RAW 9 ANE AI 降噪使暗部**色度噪点下降 40.7%–67.9%**，亮度噪点下降 11.1%–23.7%。
- **消除双重曝光后高度对齐**：采用方案 B（`baselineExposure = 0` + `exposureBiasEv = 0.94`）后：
  - `DSC01841` / `DSC01842` 中间调曝光差归零（`+0.008 ~ +0.020 EV`），平均色差 $\Delta E_{76}$ 从 `7.25–7.86` 降至 **`2.88–2.90`**；
  - `DSC01791` 的 Portra 400 高光裁切从 `1.29%` 降至 `0.70%`，三张图综合平均曝光偏差仅约 `-0.05 EV`。

---

## 六、涉及核心代码模块

- **Kotlin Shared（`CxoShared.xcframework`）**：`RawEngine.kt`（`transformLinear` / `sampleForLinear`）、`FilmEngine.kt`（`prepareLinearRaw`）、`IosBridge.kt`（`prepareLinearRawJob`）
- **iOS 端**：`Pixels.swift`（`LinearRawMeta` / `linearRawBuffer`）、`Renderer.swift`（`prepareLinearRawJob` 接入）、`Look.swift`（`RawPipeline.appleLinear`）、`ControlViews.swift`（设置页三选一）、`EditorModel.swift`（全链路透传）
