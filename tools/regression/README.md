# CXO Metal Grain 版构建和回归记录

本次源码补丁以桌面 CXO-FilmPack-iOS 现有工作树为基准，包含 CXO-Backend 和 CXO-Metal 的修改，单独应用本补丁即可。对原目录运行 git apply --check 验证后，在独立副本重放并逐文件比对。工程副本已带 arm64 真机和模拟器框架。单独应用补丁后需要重建 CxoRaw 和 CxoShared，再构建 App。

## RGB 胶片与颗粒

Kodak EIR、Kodak HIE、Teal & Pink 在 RAW 与普通图片上使用同一套 65³ 网格采样实现，分别保留 RAW 和两类 sRGB 的传递函数。CPU 负责输入显影、白平衡和工作空间转换，按原来的种子、尺寸和强度准备颗粒。每个任务一次性上传表格和纹理，Metal 在同一遍计算中完成胶片查表、逐像素颗粒与 ICC 输出。普通图片使用 HSV 胶片时，胶片运算仍在 CPU，带颗粒时可将颗粒和 ICC 交给 Metal。第二个导出缓冲区的起点为首块起点加首块像素数。

Replay.kt 通过 Kotlin/Native 生成 CPU 参考图和 Metal 输入。Host.cpp 在 Mac CPU 上以 clang++ -O3 -ffp-contract=off -std=c++17 运行 Metal 共用的 FilmHSV.h 与 FilmRGB.h，并用整数 ICC 参考实现对照最终 RGB8。39 组共 279,780,000 个通道值，最大差值为 0。这里只验证共用算法，无法覆盖 GPU 驱动、Swift 缓冲区绑定和真机功耗。

| 输入 | 组数 | 检查内容 |
|---|---:|---|
| Sony DSC01791 的 LibRaw RGB16 缓存 | 13 | 原图、HSV、三款 RGB 胶片、彩色和黑白颗粒 |
| 同一张 Sony 样片的旧 RAW 9 浮点缓存 | 13 | 浮点入口的相同组合，仅用于复测，不代表手机 DNG 实测 |
| 样片衍生的 sRGB 8 位输入 | 8 | 三款 RGB 各测满强度无颗粒和 62 强度带颗粒，另测 Portra 400 与 Tri-X |
| 合成 sRGB 16 位输入 | 5 | 立方体顶点、灰阶、伪随机颜色，含显影调整、最高 200 颗粒强度及 0 胶片强度旁路检查 |

另核对两条 RAW 输入的无胶片和 Portra 400 满强度 CPU 输出，四组与已有参考图逐字节一致。程序每 128 行分块，末块包含余行。复测时在工程根目录创建 work/test，将 Replay.kt 与 shared/src 的公共和 Apple 源码一起编译为 macOS 可执行文件，传入含 DSC01791 缓存的目录。再将 work/test/*.params 交给编译后的 Host.cpp。测试缓存不随应用分发。

## 上一版 CXO-Metal 的 CPU 计时

Mac 本地，输入 DSC01791.ARW，9504 × 6336。对照为上一版 CXO-Backend。下表计时均不含相机 RAW 文件解压、去马赛克、JPEG 编码和写盘。缓存约 345 MiB，原版和新版完整 RGB16 文件逐字节一致。

| 步骤 | 上一版 | 本版 |
|---|---:|---:|
| 生成 180 长边 RGBA16 | 29.38 ms | 9.93 ms |
| 生成 360 长边 RGBA16 | 32.30 ms | 11.77 ms |
| 生成 2000 长边 RGBA16 | 37.03 ms | 13.24 ms |
| 全尺寸缓存分析及 Portra 400 渲染准备 | 358 ms | 210 ms |

Resize.cpp 使用同一缓存，交替执行原版和新版，首轮预热后取 7 次中位数。16、180、360、1025、2000、3840 长边的像素全部一致。Bench.kt 调用 prepareRaw 生成 2000 像素预览的计划，交替使用 0 和 −0.25 EV 触发重新分析。最后一次复测的 5 次耗时分别为 383、358、358、356、363 毫秒和 234、216、210、206、201 毫秒。该阶段没有执行 GPU 查表。

## 发布包与边界

本版为无签名 iOS Release。Kotlin/Native 静态框架已重建，两个着色器单独编译并链接为 default.metallib。已检查 IPA、584 套机身资源、三款 RGB 胶片、原始颗粒包和三个 Metal 入口。没有新增未经手机样片验证的 ProRAW 或 Indigo 校准参数。

首次启用 Metal 时检查 4096 项 ICC 输入。每个加速胶片或颗粒的任务抽查首块开头若干行，单通道差异超过 1 级时回退 CPU。抽查不能保证整张图完全一致。小于 25 万像素、启用边缘合成或普通图零强度旁路等任务继续用 CPU。

当前没有可用的 Metal 真机环境。可用 Instruments 的 Points of Interest 查看 Load pixels、Prepare render、Metal render tile、Metal setup fallback、Metal CPU fallback，配合 Metal System Trace 和 Energy Log，对同一张手机 DNG 分别关闭和开启颗粒，复测预览、导出和耗电。
