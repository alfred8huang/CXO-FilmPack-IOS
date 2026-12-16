<div align="center">

# CXO FilmPack for iOS & iPadOS

### 从 RAW 开始，把照片留在胶片里。

**基于 [CXO FilmPack](https://github.com/Macchen666816/CXO-FilmPack) 核心引擎深度移植与 iOS / iPadOS 原生重构**  
真相机 RAW（120 MP）· ProRAW / Indigo DNG · 153 款胶片显影 · PixelCake 级人像精修 · 物理光学虚化 · 5000 万像素 AI 超分 · 香槟金 Liquid Glass 工作台

[![Release](https://img.shields.io/github/v/release/alfred8huang/CXO-FilmPack-IOS?color=c5a572&label=版本)](https://github.com/alfred8huang/CXO-FilmPack-IOS/releases)
![Platform](https://img.shields.io/badge/iOS%20%7C%20iPadOS-SwiftUI%20%2B%20Liquid%20Glass-c5a572)
![Core](https://img.shields.io/badge/Core-Kotlin%20Multiplatform%20%2B%20Metal%20%2B%20Core%20ML-729678)
![IPA](https://img.shields.io/badge/主包瘦身-%2B0%20MB%20外置模型架构-5f7f9e)
[![License](https://img.shields.io/badge/许可-禁止商用-a57762)](LICENSE)

[English](README.en.md) · [v1.1.2 更新说明](docs/v1.1.2-更新说明.md) · [前后端接入契约](docs/FRONTEND_HANDOFF_CONTRACT.md) · [LibRaw 接入说明](docs/RAW-LibRaw-接入.md) · [iOS 性能优化总规划](docs/iOS-性能优化总规划.md) · [Releases](https://github.com/alfred8huang/CXO-FilmPack-IOS/releases) · [反馈问题](https://github.com/alfred8huang/CXO-FilmPack-IOS/issues)

</div>

---

<table>
  <tr>
    <td align="center" width="29%">
      <img src="docs/images/iphone-workbench.jpg" alt="CXO FilmPack iPhone 5 键香槟金 Liquid Glass 工作台" />
      <br /><sub><b>iPhone 5 键工作台</b> · 胶片（胶片/颗粒/边缘）· 影调 · 人像 · 光学 · 构图</sub>
    </td>
    <td align="center" width="71%">
      <img src="docs/images/ipad-workbench.jpg" alt="CXO FilmPack iPad 4 Tab 香槟金 Liquid Glass 工作台" />
      <br /><sub><b>iPad 4 Tab 暗房</b> · 胶片 · 影调 · 人像与光学（人像/虚化/降噪/超分）· 照片</sub>
    </td>
  </tr>
</table>

> **完全本地离线运行**：本项目完整移植自 **Macchen666816 的 CXO FilmPack 1.1.0** 核心显影引擎（Kotlin Multiplatform + Metal GPU 计算管线），面向 iPhone 与 iPad 彻底重写原生 SwiftUI 暗房交互与 Core ML / Metal 端侧流水线。无论是 102 MP 哈苏 `.3fr`、61 MP 索尼 `.arw`、Apple ProRAW、Project Indigo Linear DNG，还是日常 HEIC / JPEG，所有显影、降噪、人像、光学虚化与 AI 超分均在设备端离线完成，零云端上传。

---

## 核心亮点一览

<table>
  <tr>
    <td width="50%" valign="top">
      <h3>🎞️ 真实胶片显影 · 颗粒 · 漏光</h3>
      完整移植 CXO FilmPack 1.1.0 引擎，内置 <b>153 项胶片与风格</b>、<b>99 种原生真实胶片颗粒</b>与经典边缘漏光素材。融合式 Metal GPU 管线 + 双缓冲零 CoW 流水线 + 分层 LRU 缓存，102 MP 大 RAW 滑块调色预览低至 <b>~4 ms</b>。
    </td>
    <td width="50%" valign="top">
      <h3>📷 双轨 RAW 引擎（最高 120 MP）</h3>
      <b>标准相机 RAW</b> 走 LibRaw（LLVM OpenMP 并行）+ 原生机身标定，实测支持哈苏 X2D II 100C（105 MP）、索尼 A7R V（61 MP）；<b>Apple ProRAW / Project Indigo DNG</b> 支持线性直通（保留高光宽容度）与 Adobe 原厂色彩（SDR）双模式。
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <h3>✨ PixelCake 级人像精修</h3>
      4 组 20+ 项精细参数（祛瑕 / 磨皮肤色 / 面部 / 瘦身）：Metal 中性灰（Dodge & Burn）与高低频磨皮保留真实毛孔；新增<b>强侧光 3D 闭口偶极子检测</b>与可选<b>48MP 低频残差外置 AI 祛痘</b>；骨骼驱动全身瘦身 + 背景防拉歪外推，门框瓷砖绝不扭曲。
    </td>
    <td width="50%" valign="top">
      <h3>🔭 物理光学虚化 · AI 降噪 · 50MP 超分</h3>
      6 款经典镜头预设（徕卡 Summilux / 夜神 / 蔡司旋焦 / Planar / 泡泡焦外 / 标准多边形），在 16-bit 线性空间模拟口径蚀猫眼、旋焦、轴向色散与防漏色；集成 <b>DRUNet / NAFNet RAW 降噪</b>与 <b>Real-ESRGAN 5000 万像素封顶 AI 超分</b>。
    </td>
  </tr>
</table>

---

## 统一 6 阶段端侧无损渲染管线

为保证高光宽容度、皮肤毛孔质感与胶片颗粒的物理真实性，全格式严格按以下顺序执行：

```text
① 外置 AI 降噪（仅相机 RAW，DRUNet / NAFNet 线性对数域分块）
   ↓
② 物理光学镜头虚化（16-bit 线性空间，三路深度估计 + 56-tap 黄金螺旋散景核）
   ↓
③ 胶片显影 & 几何透视（153 款胶片色彩 + LSD 自动透视矫正与无损裁切）
   ↓
④ PixelCake 级人像精修（3D 闭口 Metal 补强 + 48MP 低频残差 AI 祛痘 + 中性灰/高低频 + 骨骼瘦身）
   ↓
⑤ 5000 万像素 AI 超分（仅导出执行，Real-ESRGAN 2×/4× Raised-Cosine 羽化分块 + Lanczos-3 细节融合）
   ↓
⑥ 胶片颗粒 & 边缘漏光（在最终 50MP 分辨率上原生合成，颗粒自然覆于皮肤与焦外之上）
```

---

## 全新 Liquid Glass 双端工作台

遵循 Apple HIG **≥44pt 触控热区**与 iOS 26 原生 **Liquid Glass**（旧版系统自动回退毛玻璃）设计语言，精简层级、单手可达：

- **iPhone 5 键工作台**（底部 4 主模块 + 独立全屏构图入口）：
  1. **胶片**（`film.stack`）：面板顶部 3 格 44pt Liquid Glass 二级胶囊切换 `胶片 | 颗粒 | 边缘`，修改状态统一聚合提示。
  2. **影调**（`slider.horizontal.3`）：专注纯粹调色，保留 `光效 | 颜色 | 曲线` + 重置，进入自动显示实时 RGB 直方图。
  3. **人像**（`face.smiling`）：`祛瑕 | 磨皮肤色 | 面部 | 瘦身` 四组全能精修，安装 AI 祛痘模型后顶部自动显示 `AI 祛痘已就绪`。
  4. **光学**（`camera.aperture`）：面板顶部 3 格 44pt Liquid Glass 二级胶囊切换 `光学虚化 | AI 降噪 | AI 超分`，支持主画布 200% 双指放大盯细节与点击对焦。
  5. **构图**（`crop.rotate`）：一键进入全屏构图模式，支持 12 种画幅预设（含 `XPan 65:24`、`2.39:1`、`6:7`）、9×9 建筑校准网格、`-45° ~ +45°` 吸附拨盘与自动透视矫正。
- **iPad 4 Tab 暗房工作台**（右侧 340pt 可收起悬浮检查器 + 顶栏 `crop.rotate` 构图键）：
  1. **胶片**：胶片强度 + 3 格胶囊切换 `胶片 | 颗粒 | 边缘`。
  2. **影调**：纯粹 `光效 + 颜色 + 边框/水印`，切换即自动唤出实时 RGB 直方图。
  3. **人像与光学**：顶部 4 格 44pt Liquid Glass 分段胶囊切换 `人像 | 光学虚化 | AI 降噪 | AI 超分`。
  4. **照片**：支持多选批量复制/粘贴/同步设置、批量导出与多图胶片索引图（Contact Sheet）制作。

---

## 外置 AI 模型架构（主包 +0 MB，LiveContainer 友好）

自瘦身架构启用以来，官方打包脚本 `./build-ipa.command` 默认不将大体积 `.mlpackage` 编入主包，将主 IPA 严格控制在 **~220 MB 以下**，彻底解决 LiveContainer / 自签工具重签名与安装阶段 OOM 闪退问题。

- **零依赖开箱即用**：不安装任何外置模型时，全部 153 款胶片、RAW/ProRAW/Indigo 显影、全屏构图、增强版 Metal 人像（含 3D 侧光闭口修复）与硬件视差/人像分割光学虚化均可正常使用。
- **App 内一键下载 / 本地导入**：前往 **设置 → AI 模型**（或各功能面板空状态提示卡片），支持一键流式下载并自动解压至 `Documents/Models/`（内置 Apple `Compression` 解压，零第三方依赖），亦支持通过「文件」App 导入 `.mlpackage` / `.mlmodelc` / `.zip` 或单模型删除释放空间。

| 模型 ID | 分类 | 用途与说明 | 转换脚本 |
| --- | --- | --- | --- |
| `drunet_rgb_512.mlpackage` | AI 降噪 | DRUNet 相机 RAW 线性域降噪，支持 Auto ISO / Sigma | `scripts/export_denoise_models.py` |
| `nafnet_rgb_512.mlpackage` | AI 降噪 | NAFNet 相机 RAW 线性域降噪 | `scripts/export_denoise_models.py` |
| `DepthAnythingV2SmallF16.mlpackage` | 光学深度 | Depth Anything V2 通用全场景深度估计，解锁风景/静物/RAW 完整物理虚化 | — |
| `face_parsing_512.mlpackage` | 人脸分割 | BiSeNet 19 类语义人脸分割，发丝/眼镜框级精确皮肤与唇部保护 | — |
| `skin_retouch_512.mlpackage` | 人像祛痘 | ModelScope 肤质精修，采用 48MP 低频残差回填保护原始毛孔 | `tools/convert_skin_retouch_coreml.py` |
| `sr_x2_512.mlpackage` | AI 超分 | Real-ESRGAN 2×/4× 导出超分（上限 5000 万像素防 OOM，自动旁路 ≥50MP 原图） | `tools/convert_realesrgan_x2_coreml.py` |

> 如需在真机直装或 TrollStore 环境下将 `Assets/` 内模型全部打入单一 IPA，可执行 `CXO_EMBED_AI_MODELS=1 ./build-ipa.command`。

---

## 真实 RAW 胶片效果展示

以下对照均由 CXO 实际 RAW 显影管线生成。每组使用同一张相机 RAW，依次展示 **Original · Kodak Portra 400 · Kodak Elite Color 400**（强度 100%，未叠加颗粒或后处理）：

### Panasonic RAW · `P1176257.RW2`
![RAW 风光：Original、Portra 400、Elite Color 400](docs/images/raw-landscape.jpg)

### Nikon RAW · `DSC_3271.NEF`
![Nikon RAW：Original、Portra 400、Elite Color 400](docs/images/raw-city.jpg)

### Sony RAW · `DSC07319.ARW`
![Sony RAW：Original、Portra 400、Elite Color 400](docs/images/raw-sony.jpg)

---

## 格式与兼容性

| 输入格式 | 显影管线 | 外置 AI 降噪 | 人像 / 光学虚化 / AI 超分 | 自动透视与构图 |
| --- | --- | --- | --- | --- |
| **标准相机 RAW**（ARW / NEF / RW2 / CR2 / 3FR / DNG，最高 120 MP） | LibRaw + 机身标定 | 支持（线性域） | 完整支持 | 支持 |
| **Apple ProRAW / Project Indigo DNG（RAW 9）** | Core Image 线性浮点 / `IndigoRender` Metal 双模式 | 端侧直通旁路 | 完整支持 | 支持 |
| **JPEG / PNG / HEIC** | 原生 sRGB 渲染管线 | 旁路 | 完整支持 | 支持 |

导出支持 JPEG（质量 1–100）与 8 位无压缩 RGB TIFF，支持原尺寸或长边限制，导出页实时估算含 AI 超分后的输出分辨率与像素数。

---

## 构建与项目结构

项目采用 **SwiftUI（iOS / iPadOS 17+）**、**Kotlin Multiplatform（共享显影核心）**、**Metal** 与 **Core ML**。

```sh
# 1. 编译 Kotlin Multiplatform 共享框架（CxoShared）
./build-shared.command

# 2. 刷新 Xcode 工程配置（增删 Swift / Metal 文件后执行）
python3 iOS/gen_project.py

# 3. 编译 iOS 模拟器版本（无需签名）
./build-ios.command

# 4. 打包无签名真机 IPA（默认外置 AI 模型，输出至 outputs/IPA/CXOFilmPack.ipa）
./build-ipa.command

# 5. 运行自动化回归测试
bash tests/run.sh
bash tests/metal-pipeline-regression.sh
bash tests/indigo-regression.sh
bash tests/v112-ipad-regression.sh
bash tests/photo-library-regression.sh
bash tests/raw-regression.sh
```

| 目录 | 说明 |
| --- | --- |
| `iOS/` | SwiftUI 双端工作台、全屏构图、人像精修（`PortraitRetouch`）、物理光学虚化（`LensBokeh`）、50MP 超分（`SuperRes`）、Metal/Core ML 后端与 `gen_project.py` |
| `shared/` | Kotlin Multiplatform 共享核心（CXO FilmPack 1.1.0 胶片、RAW、颗粒、色彩管理与 `PhotoHooks` 桥接） |
| `native/` | LibRaw 0.22.3 + LLVM OpenMP C/C++ 原生桥接源码 |
| `Assets/` | 胶片曲线、机身 RAW 标定数据、漏光/边缘素材、内置开源许可与 `models_manifest.json` |
| `tools/` | Real-ESRGAN 2× 与 ModelScope 祛痘模型 FP16 CoreML 转换脚本及回归工具 |
| `scripts/` | 降噪模型导出脚本（`export_denoise_models.py`）与 LLVM OpenMP 构建脚本 |
| `tests/` | Metal 流水线、Indigo 双模式、iPad 内存导出、照片库持久化（18 项）与 LibRaw 回归测试 |
| `docs/` | 架构规划、更新说明、前后端契约与界面/效果展示图 |

---

## 协议与致谢

- 本项目基于 [Macchen666816/CXO-FilmPack](https://github.com/Macchen666816/CXO-FilmPack) 深度移植与重写（已获原作者同意），原创代码与材料遵循[非商业使用协议](LICENSE)，**禁止未经授权的商业使用**；再分发时请保留本声明。
- 胶片边框与索引图的片基、齿孔及边字比例参照 `film-index-generator`（MIT 许可，Copyright (c) 2026 Judian99，ohsobrkn 的 fork），以 Core Graphics 原生重新实现。
- CXO FilmPack 与 DxO 无隶属关系，胶片名称、商标及第三方资源归各自权利人所有。第三方依赖与开源许可详见 [THIRD_PARTY_NOTICES](THIRD_PARTY_NOTICES)（含 LLVM OpenMP 19.1.7 Apache 2.0 with LLVM Exceptions、LibRaw CDDL 1.0、Adobe DNG SDK、libjpeg-turbo、Little CMS）。This software is based in part on the work of the Independent JPEG Group.
