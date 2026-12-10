# 相机 RAW 接入原版管线（LibRaw + 机身标定）

目标：相机 RAW（不含 Apple ProRAW / Linear DNG）走安卓版同一条管线，颜色与安卓版一致。ProRAW 继续固定用苹果 Core Image 解码。

## 原版结构（Macchen666816/CXO-FilmPack）

LibRaw 解码 → 相机线性 RGB16 → 机身标定 → 胶片 → 宽色域 Q15 → 颗粒 → 输出 CMM → 后期

- `app/src/main/cpp/raw_bridge.cpp`：只做解码，产品路径用 `decodeCamera`（不是 `decode`）。
  - 参数：`output_color=0`、`output_bps=16`、`gamm={1,1}`、`use_camera_wb=1`、`use_auto_wb=0`、`no_auto_bright=1`、`bright=1`、`highlight=0`、`user_qual=3`、`half_size=0`、`max_raw_memory_mb=768`，Panasonic `raw_inset_crops[0]` 裁切。
  - 只接受拜耳（`idata.filters != 0`），≤ 60MP。
  - 输出：无头 RGB16LE 缓存 + 元数据 `width/height/rawBps/black/maximumAfterProcess(color.maximum)/dataMaximum/camMul[4]/preMul[4]/model/make`。
- `app/src/main/cpp/entry.cpp` 与 RAW 无关（RGB 胶片加速器），不用移植。
- 需要移植的安卓 Kotlin（依赖 Android）：
  - `app/src/main/java/dev/cxo/filmpack/app/RawRenderPipeline.kt`（365 行）
  - `RawCameraProfiles.kt`（95 行）、`RawCameraBwCatalog.kt`（66 行）
- 已在 `shared/src/commonMain/kotlin/dev/cxo/filmpack/core` 原样编译通过、无需改动：`RawCameraNormalization`、`RawSensorToWorking`、`RawNegativeProviderCatalog`、`RawColorIntentEstimator`、`RawRgbFilmRenderer`、`RawRgbGridBaker`、`RawRgbContext`、`RawHsvFilmRenderer`、`RawOriginalTone`、`RawWhiteBalance`、`RawFidelityProfile`、`RawTargetFidelityProfile`、`RawCameraBwProvider` 等。
- 资源已在 `Assets/`：`raw/cameras.json`（3 台）+ `raw/batch-generated/cameras.json`（581 台）= 584；`raw-negative-providers`、`raw-static-providers`、`raw-special-providers`、`raw-films/curves`、`raw-camera-bw`。
- LibRaw 源码：原版仓库 `app/src/main/cpp/vendor/libraw`（0.22.3），许可选 CDDL 1.0（`THIRD_PARTY_NOTICES/LibRaw-*`）。

## iOS 方案

1. **LibRaw 编成 XCFramework**：新增 `build-libraw.command`（双击运行，日志写 `build-libraw.log`，缓存在 `/Volumes/Alfred-T5/DevCache` 存在时放那里）。
   - `xcrun -sdk iphoneos clang++ -arch arm64 -O3 -std=c++17` 与 `-sdk iphonesimulator`，编 `src/**/*.cpp`（排除 `*_ph.cpp`）+ C 接口文件，`libtool -static` 后 `xcodebuild -create-xcframework`，输出 `native/build/CxoRaw.xcframework`，带 `module.modulemap`（module `CxoRaw`）。
   - 宏：`LIBRAW_NODLL LIBRAW_USE_AUTOPTR USE_ZLIB`；工程已链接 `-lz -lc++`。
   - 不要把 LibRaw 源码直接加进 Xcode 工程：Debug 是 `-O0`，去马赛克极慢。
   - `iOS/gen_project.py` 加入该 XCFramework 引用后重新生成 `project.pbxproj`。
2. **C 接口**（`native/cxo_raw.h/.cpp`）：
   - `int cxo_raw_probe(const char *path)`
   - `int cxo_raw_decode_camera(const char *in, const char *outCache, cxo_raw_info *info, char *err, int errLen)`：参数与 `decodeCamera` 完全一致，**唯一区别：不设 `user_flip=0`**，让 `get_mem_image_format/copy_mem_image` 按 EXIF 转成显示方向（色彩逐像素，不受影响），之后全链路方向 = 1。
   - `int cxo_raw_load_scaled(const char *cache, int w, int h, int maxEdge, uint16_t *outRGBA16, int *outW, int *outH)`：全图展开或均值缩小为 RGBA16（alpha=65535）。缩放放在 C 里（-O3）。
3. **Kotlin**（`shared/commonMain/engine/RawEngine.kt`，草稿见 `docs/RawEngine.draft.kt.txt`，未编译）：
   - 移植 `RawCameraProfiles`（JSON 用 `MiniJson.parse`，WB 资产 `CXOWBG01` 小端手动读）、`RawCameraBwCatalog`、`RawRenderPipeline` 的 `transform / colorIntent / renderingIntent / sampleFor`。
   - `RawSource(path, width, height, model, make, rawBps, maximumAfterProcess, camMul[4])`，`readRows` 用 `openFileSource` 从缓存按行读（意图采样要读全图，按路径缓存）。
   - `transform` 返回与 RGB 路径相同签名 `(ShortArray, FloatArray, Int, Int) -> Unit`：输入相机线性 RGB16，输出 `encoded/32767f`，直接塞进现有 `RenderJob`，复用颗粒 / 输出 CMM / 后期。
   - `FilmEngine` 持有 `val raw by lazy { RawFilmPipeline(assets) }`，新增 `prepareRaw(...)`。
4. **IosBridge**：`rawSupportsCamera(engine, model, make)`、`prepareRawJob(engine, path, fullW, fullH, model, make, rawBps, maximumAfterProcess, camMul0..3, width, height, film, intensity, grain, post, loadTexture)`。逐带渲染复用现有 `renderBand16`（RGBA16 去 alpha 即相机线性 short）。
5. **Swift**：
   - `SourceImage`：相机 RAW（非 ProRAW/Linear DNG）且设置为原版管线时，在渲染队列里用 LibRaw 解码到临时目录缓存（只做一次）；机身不在 584 台内 → 自动回退苹果解码。
   - `PixelBuffer` 增加"相机线性 + RawSource 信息"标记，`Renderer.prepare` 见到就走 `prepareRawJob`；缩略图、照片条、胶片缩略图也走 RAW 管线。
   - 设置页恢复「相机 RAW：原版管线（默认）/ 苹果 RAW」。
   - 原版的报错文案（缺少机身标定 / 该相机暂不支持某胶片）要显示给用户。
6. **许可**：第三方声明和设置页「关于」加 LibRaw（CDDL 1.0）。

## 注意

- 24MP 缓存约 144MB，全图 RGBA16 约 192MB；导出尽量按行从缓存读。
- 渲染必须继续走现有单一串行 `RenderQueue`，不要并行。
- 验证：同一张相机 RAW、同一胶片、同一强度，安卓版与 iOS 版各导一张对比；原版 `app/src/androidTest/.../RawRoutingAuditTest.kt` 和 `local-data/raw-*` golden 可对照。
