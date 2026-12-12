# CXO FilmPack iOS — ProRAW / Indigo DNG 线性直通与 DPReview 色卡标定方案

> 创建时间：2026-12-11
> 目标：保留 584 款相机 Bayer RAW 走原版 **LibRaw + DxO 单机身标定 JSON**（100% 原版色彩）；将 **Apple ProRAW** 与 **Project Indigo DNG** 接入已验证的 **Float32 线性 ProPhoto（ROMM）RGB 直通管线**，并通过 **DPReview Studio Scene 24 色卡离线标定 + 亮部保护 3×3 矩阵**，将其色彩基准精准对齐到原版 CXO 线性工作空间，实现全链路共用同一套 CXO 后端胶片算法。

---

## 1. 最终管线分工架构

| 输入类型 | 前端解码与色彩空间 | 机身标定 / 对齐方式 | 后端 CXO 管线 |
| --- | --- | --- | --- |
| **已收录 584 款相机 Bayer RAW** | LibRaw（`CxoRaw`）线性 RGB16 | 原版 `Assets/raw` 单机身 DxO JSON | 原版 `RawEngine` 线性显影 → 胶片核心 → `FixedWideGamutToSrgb` |
| **Apple ProRAW（Linear DNG）** | `CIRAWFilter`（−2 EV 预压，`.RGBAf` Float32 线性 ProPhoto RGB） | **DPReview 24 色卡拟合的 ProRAW 专属 `exposureBiasEv` + 带亮部保护 3×3 矩阵** | `RawEngine.transformLinear`（×4 还原）→ 同一套 CXO 线性显影与胶片核心 → `FixedWideGamutToSrgb` |
| **Project Indigo DNG（DNG 1.7）** | `IndigoRender`（保留 Adobe `GainMap` + `RGBTables`，输出改为 Float32 线性 ProPhoto RGB） | **Indigo DNG 专属 `exposureBiasEv` + 带亮部保护 3×3 矩阵**（离线对照拟合） | `RawEngine.transformLinear` → 同一套 CXO 线性显影与胶片核心 → `FixedWideGamutToSrgb` |
| **未收录新相机 / 压缩 RAW（Nikon `HE/HE*`、Fuji 压缩 `.RAF` 等）** | Apple RAW 9（ANE 降噪，−2 EV 预压，`.RGBAf` Float32 线性 ProPhoto） | 默认 ROMM → 工作空间矩阵（并在 UI 明确标注苹果机身色彩映射） | `RawEngine.transformLinear`（×4 还原）→ 同一套 CXO 线性显影与胶片核心 → `FixedWideGamutToSrgb` |

> **关键原则**：
> 1. 所有 RAW 类型（Bayer / ProRAW / Indigo DNG）的高光恢复、曝光、白平衡、动态网格烘焙与胶片曲线，**全部在转为 sRGB 之前的线性宽色域浮点空间完成**。
> 2. 彻底消除旧版 ProRAW / Indigo DNG 先输出 sRGB `.RGBA16` 造成的 65535 高光硬截断与 sRGB 后调色问题。

---

## 2. DPReview Studio Scene 离线色卡标定流程

### 2.1 样张准备
1. 从 DPReview Studio Shot Comparison 下载**同一棚拍标准日光光源**下的两张 RAW：
   - **目标机身**：Apple iPhone ProRAW（如 iPhone 16 Pro / 17 Pro 48MP/12MP ProRAW `.DNG`）。
   - **参考机身**：CXO 已收录的基准全画幅机身（如 Sony A7R V `.ARW`，对应 `Assets/raw` 中已标定配置）。
2. 如需同步标定 Project Indigo DNG，另备一组同一场景实拍的 **参考机 Bayer RAW + Indigo DNG** 对照样张（建议包含 24 色卡或人像肤色、蓝天、高光灯源）。

### 2.2 双边线性工作空间采样
1. **参考侧（基准真值）**：参考机 RAW 走原版 `LibRaw + 单机身 DxO JSON`，在进入胶片核心之前（`RawSensorToWorking` 输出的线性工作空间 RGB）导出线性浮点图。
2. **目标侧（ProRAW / Indigo）**：ProRAW 走 `CIRAWFilter`（`baselineExposure = 0`、`boostAmount = 0`、`boostShadowAmount = 0`、`localToneMapAmount = 0`、`extendedDynamicRangeAmount = 0`、`exposure = -2.0`、`.RGBAf` 线性 ProPhoto RGB，进引擎 `×4` 还原），提取进入胶片核心前的线性 RGB。
3. 在两张图上对齐并采样 **ColorChecker 24 色块 + 灰阶条 + 肤色区**（剔除近黑与过曝块）。

### 2.3 拟合目标与亮部保护策略
1. **净曝光偏置 `exposureBiasEv`**：以灰阶中灰块（线性 $Y \in [0.10, 0.70]$）最小化 $\log_2(Y_\text{target} / Y_\text{ref})$，求得 ProRAW 专属 `exposureBiasEv`。
2. **稳健 3×3 残差矩阵 $M_\text{cal}$**：在线性域对 24 色块 + 肤色块用稳健加权最小二乘（IRLS / Huber）拟合 $M_\text{cal}$，使 $M_\text{cal} \cdot \text{RGB}_\text{ROMM} \approx \text{RGB}_\text{CXO\_ref}$。
3. **亮部保护（Highlight Protection）**：
   - 经 `DSC01791.ARW` 实测验证，纯全局 3×3 矩阵在过曝高亮区容易导致灯芯/高光偏色；因此在高亮度区按线性通道峰值 $L = \max(R, G, B)$ 做平滑权重退回默认 ROMM 矩阵：
     $$w(L) = 1 - \text{smoothstep}(L_\text{start}, L_\text{end}, L)$$
     （参考区间 $L_\text{start} \approx 0.65\text{–}0.75,\; L_\text{end} \approx 1.1\text{–}1.4$），实际矩阵混合为 $M(L) = w(L)\,M_\text{cal} + (1 - w(L))\,I$。
4. **验收指标**：
   - 24 色卡平均 $\Delta E_{76} < 2.0$，肤色色块（Light Skin / Dark Skin）无明显偏绿或偏红；
   - 中间调曝光差 $|\Delta \text{EV}| < 0.03\text{ EV}$；
   - 高光灯芯/过曝区色差不恶化，三通道近白裁切率不劣于默认 ROMM 矩阵。

---

## 3. 代码改造清单

1. **`iOS/CXOFilmPack/Core/Pixels.swift`**
   - 解除 `linearRawBuffer` 对 Apple ProRAW 的跳过限制，新增 ProRAW 专属线性分支（采用 DPReview 拟合得到的 `exposureBiasEv` 与校准配置标识）。
   - 将 Indigo DNG 路径对接到 Float32 线性 ProPhoto 缓冲（不再调用 `renderCIImageTo16Bit` 落入 sRGB）。
   - 保留 `LibRaw`（`#if canImport(CxoRaw)`）处理 584 款已标定相机 Bayer RAW；未收录或 LibRaw 不支持的压缩 RAW 自动回退 `linearRawBuffer`。
2. **`iOS/CXOFilmPack/Core/IndigoRender.swift`**
   - 审查 `IndigoRender.render(...)` 的色彩管线出口，支持输出 **线性 ProPhoto Float32 `CIImage`**（保留 Adobe `GainMap` 与 `RGBTables` 色彩修正，但跳过末端 sRGB gamma 编码与 `[0, 1]` 截断）。
3. **`shared/src/commonMain/kotlin/dev/cxo/filmpack/engine/RawEngine.kt` & `IosBridge.kt`**
   - 在 `transformLinear` 中支持可选的 **带亮部保护 3×3 校准矩阵**（针对 `ProRAW` / `Indigo` 配置自动启用，普通未校准新机默认走单位阵）。
4. **`iOS/CXOFilmPack/UI/ControlViews.swift` & `iOS/gen_project.py`**
   - 支持双构建目标或构建开关：
     - **LibRaw 完整版 IPA**：内置 `CxoRaw` + `Assets/raw`（584 机身原版 DxO 色彩）+ ProRAW/Indigo 标定线性直通 + 新机 RAW 9 自动兜底；
     - **RAW 9 瘦身版 IPA**：剥离 `CxoRaw` + `Assets/raw`，全量走 RAW 9 Float32 线性直通 + ProRAW/Indigo 标定。

---

## 4. 可直接执行的代码改造 Prompt

```markdown
请在 `/Users/alfred/Desktop/CXO-FilmPack-iOS` 项目中按 `docs/ProRAW-Indigo-线性直通与色卡标定方案.md` 完成以下工作：

### 阶段 A：离线 DPReview 色卡标定脚本与参数拟合
1. 编写一个离线标定脚本（放在仓库外或 `outputs/` 临时目录，不打进 App），输入为同光源下的参考机 Bayer RAW（经 `native/` LibRaw + 单机身 DxO JSON）与 Apple ProRAW `.DNG`（经 Core Image Float32 线性 ProPhoto、−2 EV 预压、×4 还原）。
2. 在进入胶片核心前的线性工作空间上采样 24 色卡 + 灰阶 + 肤色区，拟合 ProRAW 专属的：
   - 净曝光偏置 `exposureBiasEv`
   - 稳健 3×3 残差校准矩阵 `M_proRaw`
   - 亮部保护退回区间 `[L_start, L_end]`（高光平滑退回默认 ROMM 矩阵）
3. 输出留出测试报告：24 色平均 ΔE76、肤色色差、中间调 ΔEV、高光区色差与三通道近白占比。

### 阶段 B：接入 ProRAW 与 Indigo DNG 线性直通管线
1. **`shared/src/commonMain/kotlin/dev/cxo/filmpack/engine/RawEngine.kt` & `IosBridge.kt`**：
   - 在 `transformLinear` 中实现「带亮部保护的 3×3 线性校准矩阵」混合逻辑（按线性通道峰值平滑退回默认 ROMM 矩阵），内置拟合验证通过的 ProRAW（及 Indigo）标定参数。
2. **`iOS/CXOFilmPack/Core/Pixels.swift` & `IndigoRender.swift`**：
   - 将 Apple ProRAW 从旧版 sRGB `.RGBA16` 切换为 Float32 线性 ProPhoto 直通（−2 EV 预压 + ProRAW 专属 `exposureBiasEv` 与亮部保护矩阵）。
   - 将 `IndigoRender.render(...)` 的输出升级为 Float32 线性 ProPhoto（保留 Adobe DNG 1.7 `GainMap` / `RGBTables`），送入 `RawEngine.transformLinear`，消除转 sRGB 后处理和 65535 高光截断。
3. **验证与构建**：
   - 确认 ProRAW、Indigo DNG、以及 Sony 60MP Bayer RAW 三条路径在真机预览与全分辨率导出下均正常、无内存回归、且所有后处理都在 `FixedWideGamutToSrgb` 之前完成。
   - 分别验证 LibRaw 完整版与 RAW 9 瘦身版构建通过，并更新交接文档。
```
