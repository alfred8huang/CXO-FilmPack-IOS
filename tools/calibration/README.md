# CXO 手机 RAW 离线标定

需要 Python 3 和 NumPy。工具只读线性像素，不修改 App、IPA 或手机配置。

## 输入

每个光照场景需要一对同场景、同照明的 ColorChecker Classic 24 色卡照片。手机用待标定的拍摄模式和机型，参考机使用 CXO 已支持的 Bayer RAW。选择一致的中性白平衡，并避免灰阶剪裁。拍摄第二个独立场景作验证。ProRAW 与 Indigo 分开处理。

- 手机输入为 Pixels.swift 输出的 RGBAf 小端文件，线性 ROMM，尚未进入 Kotlin。脚本为 ProRAW 补偿 ×4。Indigo 在进入 Adobe 表之前已经恢复曝光，无需再次补偿。
- 参考输入为 LibRaw 加机身配置经过 RawSensorToWorking 输出、胶片前 Q15 除以 32767 的小端 Float32 RGB。关闭创意调整。
- 不接受嵌入式 JPEG、显示空间 RGB 或原始 DNG 直接作为像素输入。当前版本没有在正式 App 内提供上述缓冲导出按钮。

## 使用

用 sample.py 为每对照片生成 CSV。坐标分别取每张图上六列四行色块网格的左上、右上、右下、左下外边界，按色卡标准方向，首块为深肤色。脚本以透视变换取每块中心 36% 边长的中位数。下列尺寸与坐标仅作格式示例。

```sh
python3 sample.py proraw "iPhone 16 Pro Max" day1 --mobile phone.bin --mobile-size 2000 1500 --mobile-corners 200 200 1400 200 1400 1000 200 1000 --reference sony.bin --reference-size 2000 1333 --reference-corners 250 150 1450 150 1450 950 250 950 > day1.csv
python3 fit.py day1.csv --holdout day2.csv
python3 test_fit.py
```

fit.py 从灰阶估计曝光，再稳健拟合线性 ROMM 残差。输出候选参数，不自动发布。亮部保护以恢复曝光后的峰值为准，0.60 开始，0.80 完全退回单位矩阵。保护区间属于实验设置，尚未在手机上验证。建议独立测试平均色差小于 2，中间调曝光差绝对值小于 0.03 EV，检查两块肤色及真实灯芯。报告的近白率来自胶片前的样本，不代表成片的像素裁切率。

## Sony 管线回放

replay.py 接收昨天的缓存目录作为参数，读取三组 DSC01791、DSC01841、DSC01842 的 -new-2000x1334.bin、-new-working.bin 和 -lib-working.bin。该测试锁定已有净偏置 +0.94 EV，三轮各用两张拟合，一张检查，按 8×8 像素块算胶片前 ΔE76。guarded.json 是当前结果。调参看过所有三张图，不能视为独立验收。DSC01791 参考高亮块的平均色差略有恶化，不能发布该矩阵。Sony 数据只用于检验计算，不参与手机配置。
