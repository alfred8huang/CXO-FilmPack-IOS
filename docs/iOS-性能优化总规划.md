# CXO-FilmPack-iOS 全链路性能优化总规划（修订定稿）

本文档整合 `CXO-FilmPack-iOS` **前半段（LibRaw / CPU 解码与导入，已完成）** 与 **后半段（Metal GPU 渲染与调度，下一阶段执行）** 的完整技术状态、红线约束、分阶段实施顺序、全图色彩回归矩阵与量化验收门禁，已吸收源码交叉审查的全部 P0/P1/P2 修订意见，可直接作为工程落地基线。

---

## 一、全链路进度总览

| 处理阶段 | 核心位置 | 当前进度 | 说明 |
| :--- | :--- | :--- | :--- |
| RAW 文件导入与增量调度 | `RootView.swift`、`EditorModel.swift`、`Pixels.swift` | ✅ 已完成 | 单路增量复制、ImageIO 内嵌图占位、选中优先、三级尺寸探测 |
| LibRaw 解压与去马赛克 | `build-libraw.command`、`scripts/build-libomp.sh`、`native/cxo_raw.cpp` | ✅ 已完成 | 静态链接 LLVM OpenMP 19.1.7，默认 3 线程（`LIBRAW_FORCE_OPENMP`） |
| RGB16 缓存写入 | `native/cxo_raw.cpp` | ✅ 已完成 | 恒等曲线解耦 + 仿射步长 + NEON 向量化（`≤ 1 MiB` 流式分带） |
| 竖拍矩阵转置 | `native/cxo_raw.cpp` | ✅ 已完成 | 竖拍恒等曲线 `8×8` NEON 块内转置 |
| 预览图缩放 | `native/cxo_raw.cpp` | ✅ 已完成 | 1:1 NEON 快路径 + 32 位盒均值 + `min(dh, 32)` 条带并行 + `madvise` |
| JSON 机身标定及色彩算法 | `shared/`、`Assets/` | 🔒 保持不变 | 全程零改动，严守 0-bit 色彩一致性 |
| GPU 胶片渲染 | `Renderer.swift`、`MetalOutput.swift`、`Noise.swift` | ✅ 已完成（待真机实测） | Phase 1 分阶段计时（`gpuStartTime`/`gpuEndTime` vs CPU 阻塞）+ 四类回退统计 + Phase 3 降噪 GPU 管线单例复用 |
| CPU / GPU 协同调度 | `Renderer.swift`、`MetalOutput.swift` | ✅ 已完成（待真机实测） | Phase 2 预览开放双缓冲 + Phase 6 跨 `step()` 2-slot 连续流水线（四退出路径 + 抢占排空 + `nextInput` 12B/px 防越界）+ Phase 7 经审计的 Display-RGB 有界并行（RAW 路径保持严格串行） |
| GPU 缓存及内存拷贝 | `Renderer.swift`、`MetalOutput.swift`、`MetalBufferCache.swift`、`RenderTelemetry.swift` | ✅ 已完成（待真机实测） | Phase 4 分层独立 Key LRU 缓存（RGB ≤ 24 MiB / HSV ≤ 6 MiB / Grain ≤ 16 MiB / 总稳态 ≤ 48 MiB / 去重总峰值 ≤ 64 MiB + 内存警告立即释放）+ Phase 5 空闲后台轻量预热；Phase 8 零拷贝开关默认关闭待真机数据决定 |

---

## 二、核心约束与不可触碰红线

1. **色彩计算零改动**：以下全部保持原样，不因性能优化引入任何公式或精度变化：
   - JSON 机身标定与胶片配置；
   - LibRaw `dcraw_process()` 参数（`output_color=0`、`output_bps=16`、`gamm={1,1}`、`use_camera_wb=1`、`no_auto_bright=1`、`user_qual=3`）；
   - 65³ RGB 胶片 LUT、HSV 曲线及插值算法；
   - Q15 精度与舍入规则、LCMS 输出色彩转换（`widegamut-to-srgb.lcmsbin`）；
   - 颗粒生成算法与坐标映射。
2. **完整保留现有 Metal 准入与 CPU 回退边界（暂不冒险改 Shader）**：
   - 实际能否走 Metal 由三层条件共同决定：
     1. `FilmEngine.kt:42`：`supportsMetalOutput = !bypassCmm && post == null && (grain == null || grain.sourceExifOrientation == 1)`（其中 `post` 仅指边缘缺陷/漏光纹理 `PostEditingRenderer`/`EdgeDefects`，曝光/对比度/色温等基础调色 `post.development` 仍走 Metal；同时注意 RAW 路径 `intensity == 0` 走无胶片变换，不等同于普通 RGB 路径的 `bypassCmm`）；
     2. `IosBridge.kt:243`：`canUseMetal(job) = job.supportsMetalOutput && (!job.displayInput || job.metalGrain != null || job.rgbTables() != null)`；
     3. `Renderer.swift:124–134`：像素数 `>= 250,000`、`rawInput || !src.isFloat`、`MetalOutput.shared?.available == true`、`prepareMetal()` 参数与缓冲准备成功，以及运行时第 0 块首块校验通过。
   - **本阶段不放宽以上任何条件**，确保零色彩回归风险；仅增加四类只读统计埋点（资格不满足 / 初始化失败 / 运行时失败 / 首块校验失败），为后续决策提供准确覆盖率数据。
3. **并发调度与安全红线**：
   - 以现有串行调度为对照，允许按「低风险 → 高风险」顺序引入双缓冲、连续流水线、有界同图分块并行及受控跨任务调度；**只有最终输出与串行基线逐像素 0-bit 一致且真机实测达标的方案才默认启用**。
   - **同图分块并行前置门禁**：必须先完成整条渲染调用链的完整可变状态审计（不仅限于 `RenderJob` 自身工作区，还覆盖 `apply`/`applyLinear` 闭包捕获状态、`PostEditingRenderer` 临时缓冲、LCMS 转换对象及内部缓存、颗粒与颜色变换缓存、Swift `Data` 输出缓冲独占访问规则），确认线程安全隔离后方可启用，并永久保留串行对照开关。
   - **取消与抢占安全**：取消或高优先级抢占后，必须等待已提交的在途 GPU/CPU 分块安全完成后再复用或释放对应 slot 与工作区，禁止指针逃逸（如 `withUnsafeMutableBytes` 跨异步逃逸）与数据串写。
4. **iOS 内存硬上限与内存警告语义**：
   - 61MP RAW 在 LibRaw 内部占用约 488 MB；`native/vendor/libraw` 源码保持无修改状态。
   - **新增 Metal 只读缓存稳态硬上限**：总计 `≤ 48 MiB`（胶片参数与颗粒分层计数，留足替换瞬时余量，单层上限详见 Phase 4）。
   - **实际驻留与总峰值预算（按 `MTLBuffer` 指针去重统计）**：
     - 考虑到被抢占的导出任务仍可能长期持有 `parameters` / `grainBuffer`（`Renderer.swift:274–276`），必须按实际 Buffer 去重统计四项内存：`residentCacheBytes`（缓存池驻留）、`evictedButRetainedBytes`（已淘汰但仍被在途命令或被抢占任务持有）、`temporaryBufferBytes`（未入池临时大缓冲）与 `cpuWorkspaceBytes`（CPU 并行工作区）；
     - 设定**总峰值硬预算**（如以上四项去重合计 `≤ 64 MiB`，真机实测后校准）：超限时直接跳过新条目入池或动态降低并行度，避免稳态达标但实际物理内存明显上涨；
     - 单个颗粒缓冲超过单层上限（`> 16 MiB`）时直接跳过入池（计入 `temporaryBufferBytes`，任务结束即释放）；
     - 淘汰替换采用**先淘汰腾出配额、再写入新条目**，避免新旧同时驻留翻倍；
     - Metal 后台预热避开 RAW 解码高峰（或在内存压力下延迟），避免与 61MP 解码峰值叠加。
   - **内存警告响应策略**：监听 `UIApplication.didReceiveMemoryWarningNotification`，触发后**立即移除缓存持有的全部引用、暂停新增缓存写入，并等待在途任务安全完成后释放其持有的资源**。

---

## 三、前半段完成记录（LibRaw & CPU，已封口）

已落地并在 Mac 完成自动化 0-bit 回归与出包（当前在工作区，待提交与真机实测）：

1. **iPhone 尺寸探测修复**：`SourceImage.init` 改为 `ImageIO → EXIF → cxo_raw_probe_size`（仅 `open_file()` + `get_mem_image_format()`，不重复翻转方向）。两张 Sony ILCE-7RM5 ARW（`9504×6336`）探测与正式缓存一致。
2. **原生层 NEON 优化**：`writeCameraCache()` 恒等曲线解耦 + 竖拍 `8×8` NEON 转置；`cxo_raw_load_scaled()` 1:1 NEON + 32 位盒均值 + `min(dh, 32)` 条带并行 + `madvise`。
3. **LibRaw OpenMP 三线程**：`scripts/build-libomp.sh` 静态构建 LLVM OpenMP 19.1.7 合入真机/模拟器双切片，默认 3 线程（`omp_set_dynamic(0)`），支持 `CXO_OPENMP=0` 构建对照版。`nm` 校验双切片均包含 `___kmpc_fork_call` 引用与定义，许可证已放进 `THIRD_PARTY_NOTICES/LLVM-OpenMP.txt` 与 `Assets/licenses/LLVM-OpenMP.txt`。
4. **增量导入调度**：单路增量复制、ImageIO 内嵌预览占位（严格隔离 `photo.thumb`）、串行解码与选中优先。
5. **回归命令与验证口径**：
   - 仅运行 `bash tests/raw-regression.sh` 只覆盖合成图（16 组缓存 + 24 组缩放）；**完整覆盖真实 RAW 的串行 vs OpenMP 三线程逐字节回归必须显式传入固定样本路径**（并记录样本 SHA256 以防基线漂移）：
     ```bash
     bash tests/raw-regression.sh \
       "/path/to/sample1.ARW" \
       "/path/to/sample2.ARW"
     ```
   - Mac 回归记录中两张 Sony A7R5 ARW 解码到缓存：单线程 `1.679s / 1.799s` → 三线程约 `1.04s`（逐字节一致，含同期构建负载，仅作回归记录，不替代真机数据）；
   - 真机 Release 与未签名 `CXOFilmPack.ipa` 已构建（待重签后真机安装验证）。
6. **待真机补验项**：iPhone 原始报错样本导入、61MP 峰值物理内存、连续导入 20 张温升与释放、安卓同图导出色彩比对。

---

## 四、后半段执行规划（按低风险 → 高风险分步推进）

采用**每步可独立测量、独立回归、独立回滚**的 8 步递进顺序，先把低风险高收益项吃满，再做高风险调度与并发改造：

| 顺序 | 阶段 | 优化内容 | 风险 | 预期价值 |
| :---: | :--- | :--- | :---: | :---: |
| 1 | Phase 1 | 分阶段计时（区分 GPU 执行与 CPU 等待）+ 四类回退统计 + 全图回归基线 | 低 | 极高 |
| 2 | Phase 2 | 编辑预览开放现有双缓冲（保持原有 `step()` 抢占调度结构不变） | 低 | 高 |
| 3 | Phase 3 | AI 降噪 GPU 管线单例复用（`Noise.swift`） | 低 | 中 |
| 4 | Phase 4 | 胶片 LUT / HSV / 颗粒分层 LRU 缓存（独立 Key + 命中率统计） | 中 | 高 |
| 5 | Phase 5 | Metal 后台轻量预热（避开解码峰值） | 低 | 中 |
| 6 | Phase 6 | 跨 `step()` 连续双缓冲流水线（含输入缓冲步长统一与异常/抢占专项验证） | 中高 | 高 |
| 7 | Phase 7 | CPU 同图有界多线程分块（全调用链可变状态审计后方可启用） | 高 | 待实测 |
| 8 | Phase 8 | GPU 导出输出零拷贝（端到端改善 `≥ 5%` 方保留）+ 全量回归与打包 | 高 | 待实测 |

---

### 各阶段详细设计

#### Phase 1：分阶段计时 + 四类回退统计 + 全图逐像素回归基线
- **涉及文件**：`Renderer.swift`、`MetalOutput.swift`、新增独立全图像素回归测试脚本/目标。
- **具体工作**：
  1. **区分 GPU 实际耗时与 CPU 阻塞耗时**：复用 `Renderer.swift` 已有 `os_signpost`，在 `MetalOutput.swift` 拆分记录：
     - CPU `rawTile` 准备耗时；
     - **GPU 实际执行耗时**（通过 `MTLCommandBuffer.gpuStartTime` / `gpuEndTime` 采集，避免把 `waitUntilCompleted()` 的 CPU 阻塞时间误判为 GPU 算力或空转）；
     - CPU `waitUntilCompleted()` 阻塞等待耗时；
     - 输出 `memcpy` 耗时。
  2. **全口径回退与执行模式统计**（只读计数，不改逻辑，消除静默漏报）：
     - 每个实际渲染任务必须记录**唯一的最终执行结果**：`全程 CPU` / `全程 GPU` / `GPU 中途回退 CPU`；
     - 四类回退原因完整归类（覆盖 `prepareMetal()` 内 `Renderer.swift:150–170` 所有静默 `return`，不得只靠 `catch` 埋点）：
       - ① 资格不满足（细分 `bypassCmm` / `post != null` 边缘缺陷 / `grainOrientation != 1` / `pixels < 250_000` / `canUseMetal == false` / `isFloat`）；
       - ② 初始化失败（`MetalOutput.shared == nil`、`MetalOutput.shared?.available == false`、`prepareMetal()` 任一 `guard ... else { return }` 静默返回或抛出异常）；
       - ③ 运行时失败（`makeCommandBuffer` 失败、`makeComputeCommandEncoder` 失败、`command.status != .completed`）；
       - ④ 首块校验失败（`Renderer.swift:199–208` 超过 `±1` 误差）。
  3. **全图逐像素 0-bit 回归基线**：以编码前最终像素缓冲为比对对象，固定输入样本（含 SHA256）、参数、颗粒种子与运行环境，覆盖下方「第五章回归矩阵」全部 10 个维度。保留 `Renderer.swift:199–208` 运行时首块校验作安全保险丝。

#### Phase 2：编辑预览开放现有双缓冲（零调度结构改动）
- **涉及文件**：`Renderer.swift`、`MetalOutput.swift`。
- **具体工作**：
  - 解除 `Renderer.swift:175` 的 `priority == .export` 限制，使 `.preview`（2000px，约 11 块）与 `.export` 同样使用现有的单 `step()` 双缓冲机制；
  - 保持现有 `RenderQueue.loop()` 每次 `step()` 返回后重新择优抢占与取消的调度模型不变，确保风险最低、可立刻独立测得预览 P50/P95 收益。

#### Phase 3：AI 降噪 GPU 管线单例复用
- **涉及文件**：`Noise.swift`。
- **具体工作**：
  - 将 `NoiseGPU.mix()`（`Noise.swift:222–228`）每次调用重建的 `MTLDevice`、`MTLCommandQueue`、`cxoNoiseMix` `MTLComputePipelineState` 抽为进程级懒加载单例（线程安全初始化）；
  - 不改变 `64 MiB` 页对齐阈值、混合公式与失败回退逻辑。

#### Phase 4：胶片与颗粒分层只读 LRU 缓存
- **涉及文件**：`Renderer.swift`、`MetalOutput.swift`（必要时在 `IosBridge.kt` 暴露只读缓存 Key 所需元数据）。
- **具体工作**：
  1. **梳理每种 Buffer 生成依赖，严格拆分独立 Key**（杜绝两层共用一个大 Key 导致分层失效）：

| 缓存层 | 缓存对象 | 独立 Key 设计原则 | 容量上限 |
| :--- | :--- | :--- | :--- |
| RGB LUT 层 | 65³ RGB 胶片 `MTLBuffer`（~4.4 MB/份） | 仅包含决定 RGB LUT 实际内容的参数（如胶片 ID/资源版本、强度、白平衡/标定相关参数，不含颗粒字段） | ≤ 24 MiB（约 4–5 份） |
| HSV 参数层 | HSV 胶片参数 `MTLBuffer` | 仅包含决定 HSV 上传参数与资源版本的字段（不含颗粒字段） | ≤ 6 MiB |
| Grain 层 | 颗粒纹理 `MTLBuffer` | 颗粒 ID、强度、画幅、手动尺寸、种子、目标宽度、方向与颜色/中和标志（不含胶片 LUT 细节）；单条 `> 16 MiB` 不入池 | ≤ 16 MiB（约 2–3 份） |
| Pipeline 层 | Metal Device / Shader / ComputePipelineState | Metal 设备、Shader 库与管线配置（进程级单例） | 常驻极小 |

  2. **可观测指标**：统计各层缓存命中率、实际节省上传字节数、淘汰次数，以及按 Buffer 去重的 `residentCacheBytes` / `evictedButRetainedBytes` / `temporaryBufferBytes`，结合总峰值预算（`≤ 64 MiB`）实测验证每层缓存是否值得保留。
  3. **内存警告策略**：收到 `didReceiveMemoryWarningNotification` 时立即移除缓存字典引用、暂停新增入池，等待在途任务完成后安全释放其持有的 `MTLBuffer`。

#### Phase 5：Metal 轻量后台预热
- **涉及文件**：`MetalOutput.swift`、`EditorModel.swift`（或 App 启动空闲入口）。
- **具体工作**：
  - App 启动进入空闲且当前无 RAW 解码任务时，在低优先级后台队列预触发 `MetalOutput.shared` 初始化与 `verifyKernel()`，避免首次打开照片时同步阻塞；
  - 若启动时已在高内存负载或收到内存警告，则跳过预热，延后至实际渲染时按需初始化。

#### Phase 6：跨 `step()` 连续双缓冲流水线（拆分为 3 个子步骤）
- **涉及文件**：`Renderer.swift`、`MetalOutput.swift`。
- **前置注意（防越界）**：`MetalOutput.swift:15` 中 `nextInput` 当前按 `Self.limit * 6`（仅够 RGB16 / `preFilm`）分配，而 `input` 按 `Self.limit * 12`（够 Float32 / `wide`）分配。统一流水线前**必须按输入格式区分步长或统一按安全容量分配**，杜绝 `wide` 路径写入 `nextInput` 越界。
- **子步骤**：
  - **6A（完整状态机与四条退出路径设计）**：
    - 明确 slot 0 / slot 1 的完整状态机：`idle → filling → inFlight → completed → copying → idle`；
    - 每个 slot 必须记录：**所属任务标识、起始行、行数、输出偏移量与 command 完成状态**，严禁 Swift `withUnsafeMutableBytes` 借用指针跨 `step()` 逃逸；
    - 针对 `Renderer.swift:357–379` 统一收口**四条退出路径**（① 正常完成、② 用户取消、③ 高优先级抢占、④ 异常退出）：所有路径都必须先完成在途 GPU 命令的等待/排空（或安全标记丢弃），**再**调用 `releaseBuffers()` 或恢复 continuation。
  - **6B（跨 `step()` 连续流水线 + 抢占协作）**：在 61MP 导出期间，每次 `step()` 边界仍允许高优先级 `.preview` 抢占——抢占前先将导出任务的 `inFlight`/`completed` slot 安全排空并拷贝到目标行区间，再将 Metal 交予预览任务；单任务连续推进时保持 2-slot 持续重叠，消除每 2 块一次的 GPU 空转气泡。
  - **6C（异常/取消/抢占专项验证）**：单独构造并验证 GPU `command.status != .completed` 回退、第 0 块校验失败回退、高优先级预览打断 61MP 导出、连续快速取消 100 次等场景，确保无分块遗漏、无重复计算、无花屏与 continuation 泄漏。

#### Phase 7：CPU 同图有界多线程分块（高风险，先审计后实施）
- **涉及文件**：`FilmEngine.kt`、`IosBridge.kt`、`Renderer.swift`（及审计涉及的 Kotlin 渲染组件）。
- **前置门禁（必须先出审计清单）**：
  - 审计整条渲染调用链的所有可变状态：
    1. `RenderJob` 实例共享的 `raw16`、`rawFloat`、`working` 及 `RawMetalStage.capture / pixels`（`FilmEngine.kt:49–82`）；
    2. `apply`、`applyLinear` 闭包捕获的所有可变状态（如 `FixedSrgbRgbFilmPipeline`、`FixedSrgbFilmPipeline`、`PostProcessTransform` 内部临时数组）；
    3. `PostEditingRenderer` 临时缓冲；
    4. LCMS 转换对象（`FixedWideGamutToSrgb`）及其内部缓存；
    5. 颗粒纹理与颜色变换缓存的并发访问安全；
    6. Swift `Data` 输出缓冲的独占访问规则（各 worker 仅写互不重叠的行区间指针，避免 CoW 触发或并发写竞态）。
- **实施与开关**：
  - 完成审计并隔离全部可变状态后，按有界并发度（`2～3` worker，兼顾 LibRaw 已占 3 线程与 61MP 峰值内存）实现同图分块并行；
  - 永久保留串行对照开关，仅当与串行基线全图 **0-bit 一致**且真机实测达标时才默认启用；
  - 跨任务并发仅在 Phase 1～7 完成后批处理吞吐仍有瓶颈时再另行立项评估。

#### Phase 8：GPU 导出输出零拷贝（按数据决策）+ 全量回归与打包
- **涉及文件**：`MetalOutput.swift`、`Renderer.swift`。
- **具体工作**：
  1. 仅当 Phase 1/6 实测确认 `memcpy` 在 24MP/61MP 导出中占比显著，且零拷贝方案（如对页对齐 `fileBackedBitmap` 使用 `makeBuffer(bytesNoCopy:...)`）带来 **端到端导出耗时改善 `≥ 5%`** 且无对齐/生命周期风险时才保留，否则直接放弃；
  2. 执行全量回归：
     - Metal 全图 10 维色彩回归矩阵（与 Phase 1 基线逐像素 **0-bit 偏差**）；
     - 前半段 RAW 回归：先执行 `shasum -a 256 -c tests/raw-samples.sha256`（校验失败直接终止，防止样本漂移），再运行 `bash tests/raw-regression.sh "<sample1.ARW>" "<sample2.ARW>"` 验证串行与 OpenMP 3 线程逐字节一致；
  3. 打包与真机验收拆分：
     - **构建验收**：真机 Release 编译通过、`./build-ipa.command` 生成未签名 `CXOFilmPack.ipa` 且包完整性通过，同时比对仓库 `THIRD_PARTY_NOTICES/LLVM-OpenMP.txt` 与 IPA 包内 `Payload/CXOFilmPack.app/Assets/licenses/LLVM-OpenMP.txt` 内容完全一致；
     - **真机验收**：重签名后安装到目标 iPhone，完成冷/热启动、30 次重复基准测试、导出期间预览抢占延迟测试、100 次连续快速切胶片与 61MP 导出内存/温升实测。

---

## 五、全图色彩回归矩阵（比对编码前最终像素缓冲）

所有测试均固定输入文件（记录 SHA256）、渲染参数、颗粒种子与运行环境，优化前后全图逐像素偏差必须严格为 **0**：

1. **输入类型**：Camera RAW、Linear RAW（ProRAW/Indigo）、普通 RGB（JPEG/HEIC/PNG）；
2. **胶片模型**：65³ RGB LUT、HSV 胶片、无胶片；
3. **胶片强度**：`0`、`50`、`100`（覆盖 RAW 强度 0 与 RGB `bypassCmm` 差异）；
4. **基础调色（`post.development`）**：关闭 vs 开启（曝光、对比度、色温、高光阴影、曲线）；
5. **颗粒设置**：关闭、开启（`orientation == 1` 与非 `1` 方向）；
6. **边缘缺陷（`EdgeDefects`）**：开启后触发 CPU 回退；
7. **几何与分块边界**：横拍、竖拍、奇数宽高、末尾不足一块的剩余行；
8. **异常回退**：强制注入 GPU 失败后的 CPU 回退（验证整图无缺块/重块）；
9. **缓存状态**：冷启动未命中、热缓存命中、LRU 淘汰/内存警告清空后重新加载；
10. **执行模式**：串行基线、双缓冲/连续流水线、CPU 同图多线程三种模式两两逐像素一致。

---

## 六、量化验收门禁（真机基线前初始目标，实测后校准）

同一真机、同一 Release 配置、同图同参数对照串行与优化路径，区分冷启动与热缓存，每组性能测试至少执行 **30 次** 记录 P50 / P95。**注**：下表中「热预览改善 ≥ 15%」与「61MP 导出改善 ≥ 10%」为**多阶段累加的整体目标**；单个局部阶段（如 Phase 3 降噪管线复用、Phase 4 分层缓存、Phase 5 后台预热）按各自专项指标（降噪混合耗时、缓存命中率与节省上传字节、首次冷启动延迟）独立验收，避免因局部收益未达整体目标而误回滚。

| 指标 | 验收门禁 |
| :--- | :--- |
| 全图逐像素差异（10 维回归矩阵） | **0**（0-bit 偏差） |
| 2000px 热预览耗时 P50（整体目标） | 改善 **≥ 15%** |
| 2000px 热预览耗时 P95（整体目标） | **不劣化** |
| 61MP 导出耗时（整体目标） | 改善 **≥ 10%** |
| 导出期间预览抢占延迟 | 单独记录 P50 / P95，确保导出提速不引起编辑抢占卡顿 |
| 预览取消响应 P95 | **≤ 100 ms** |
| 61MP 导出峰值物理内存 | 对照优化前真机基线，新增物理内存峰值 **≤ +48 MiB**（或 ≤ +8%，以实测基线校准） |
| 新增 Metal 缓存与工作区预算 | 缓存稳态 **≤ 48 MiB**，四项去重总峰值（`residentCacheBytes` + `evictedButRetainedBytes` + `temporaryBufferBytes` + `cpuWorkspaceBytes`）**≤ 64 MiB** |
| 单组基准重复次数 | **≥ 30 次**（区分冷/热缓存，同时记录 GPU 执行耗时、CPU 阻塞耗时、峰值内存与温升） |
| 稳定性压测 | 连续快速切换胶片 **100 次** 无卡死、无花屏、无 slot 串写、无 continuation 泄漏 |
| 导出零拷贝（Phase 8）启用条件 | 端到端导出耗时改善 **≥ 5%**，否则回滚跳过 |
| RAW 回归门禁 | 先跑 `shasum -a 256 -c tests/raw-samples.sha256`，再显式传参运行 `tests/raw-regression.sh`，0-bit 一致 |
| 打包与安装验收 | 分别验收「未签名 `CXOFilmPack.ipa` 构建 + 仓库与包内 `Payload/CXOFilmPack.app/Assets/licenses/LLVM-OpenMP.txt` 逐字节一致」与「重签名后真机安装运行通过」 |

---

## 七、后半段实施完成记录与 Phase 7 可变状态审计结论

1. **已完成实施与 Mac 自动化回归**（`bash tests/metal-pipeline-regression.sh`、`bash tests/run.sh`、`bash tests/raw-regression.sh` 全绿）：
   - **Phase 1**：新增 `RenderTelemetry.swift`，拆分 `cpuPrepare` / `gpuExecution`（`gpuStartTime`/`gpuEndTime`）/ `cpuWait` / `outputCopy` 耗时，记录每个渲染任务的唯一最终模式（`fullCPU` / `fullGPU` / `gpuFallbackToCPU`）及四类回退原因（覆盖 `prepareMetal()` 所有 `guard` 静默返回）；
   - **Phase 2 & Phase 6**：`MetalOutput.swift` 统一双 slot 输入缓冲为 `Self.limit * 12` 字节（兼顾 `preFilm` 6B/px 与 `wide` 12B/px，消除越界风险），实现 `idle → filling → inFlight → completed → copying → idle` 显式状态机与跨 `step()` 连续双缓冲流水线，收口正常完成 / 取消 / 高优先级抢占（`pauseForPreemption` 保进度排空）/ 异常回退四条退出路径，并永久保留 `RenderPerfConfig.enableContinuousPipeline = false` 串行对照开关；
   - **Phase 3**：`Noise.swift` 的 `NoiseGPU` 抽为进程级懒加载单例 `PipelineState`，保持 64 MiB 页对齐阈值与混合公式零改动；
   - **Phase 4**：新增 `MetalBufferCache.swift`，RGB LUT（≤ 24 MiB）/ HSV 参数（≤ 6 MiB）/ Grain（≤ 16 MiB，单条 > 16 MiB 不入池）严格拆分为独立 Key、先淘汰再写入、总稳态 ≤ 48 MiB、四项去重峰值 ≤ 64 MiB，并监听 `UIApplication.didReceiveMemoryWarningNotification` 立即清空缓存引用并暂缓写入；
   - **Phase 5**：App 启动空闲 0.5s 后若无导入/解码/渲染/导出且非严重过热/内存警告，后台 `.utility` 队列触发 `MetalOutput.prewarmBackground()`；
   - **Phase 8**：保留 `RenderPerfConfig.enableExportZeroCopy = false` 开关（待真机实测 `memcpy` 占比及端到端改善 ≥ 5% 后决定是否开启）。
2. **Phase 7 全调用链可变状态审计结论**：
   - ✅ **Display RGB CPU 路径线程安全**：`FixedSrgbFilmPipeline`、`FixedSrgbRgbFilmPipeline`、`PostProcessTransform.applyRgb16InPlace`、`NativeGrain8Patch`、`FixedWideGamutToSrgb`（`LcmsOptimizedQ15Transform`）与 `EdgeDefects` 均为不可变查找表 + 调用内局部变量；已在 `Renderer.swift` 对 Display RGB CPU 路径启用有界并行（默认 `2` worker，上限 `3`，受 `64 MiB` 总峰值预算约束，永久保留 `RenderPerfConfig.cpuParallelWorkers = 1` 串行对照开关）。
   - ⚠️ **Camera RAW / Linear RAW CPU 路径暂保持严格串行**：审计确认 `RenderJob`（`FilmEngine.kt:49–51`）共享可变数组 `raw16` / `rawFloat` / `working` 与 `RawMetalStage.capture / pixels`，且 `RawEngine.kt:341`（`normalized`/`working`/`encoded`）与 `RawEngine.kt:452`（`developed`/`working`/`encoded`）闭包捕获可变复用数组、`PostProcessTransform.kt:60` 存在懒写入 `scaledGains`；在 Kotlin 侧消除以上共享可变状态并重编 `CxoShared.xcframework` 前，RAW CPU 路径保持严格串行以确保零竞态。

