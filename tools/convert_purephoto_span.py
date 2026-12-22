#!/usr/bin/env python3
"""
将 4x-PurePhoto-SPAN（.pth / .safetensors）转换为 CXO FilmPack 专用的 CoreML FP16 MLMultiArray 模型。

特点：
- 使用 FP16 MLMultiArray 输入 [1, 3, T, T]、输出 [1, 3, 4T, 4T]，配合 SuperRes.swift 的 16-bit 线性亮度细节回贴管线，
  全程无 8-bit 量化，原生直通 Display P3 与高位深导出。
- 输出到 Assets/PurePhoto_SPAN_x4.mlpackage（约 1.5–2.5 MB），放入 App Bundle 的 Assets/ 或 iPhone 的
  「文件 → CXO FilmPack → Models/」（Documents/Models/）即可被 SuperRes 自动优先识别。

依赖安装（建议在独立 venv 中运行，Python 3.10–3.12）：
  pip install torch spandrel coremltools numpy

用法示例：
  python3 Tools/convert_purephoto_span.py /path/to/4x-PurePhoto-span.pth
  python3 Tools/convert_purephoto_span.py /path/to/4x-PurePhoto-span.pth --tile 512 --output Assets/PurePhoto_SPAN_x4.mlpackage
"""

import argparse
from pathlib import Path
import sys


def main() -> int:
    parser = argparse.ArgumentParser(description="Convert PurePhoto-SPAN to CoreML FP16 .mlpackage for CXO FilmPack")
    parser.add_argument("weights", type=Path, help="Path to 4x-PurePhoto-span.pth / .safetensors")
    parser.add_argument("--tile", type=int, default=512, help="Input tile size (default: 512)")
    parser.add_argument(
        "--output",
        type=Path,
        default=Path(__file__).resolve().parent.parent / "Assets" / "PurePhoto_SPAN_x4.mlpackage",
        help="Output .mlpackage path",
    )
    args = parser.parse_args()

    if args.tile <= 8:
        parser.error("--tile must exceed 8 pixels to leave room for padding")
    if args.output.suffix != ".mlpackage":
        parser.error("--output must end in .mlpackage")
    if not args.weights.is_file():
        print(f"Error: weights file not found: {args.weights}", file=sys.stderr)
        return 1

    try:
        import coremltools as ct
        import numpy as np
        import spandrel
        import torch
    except ImportError as exc:
        print(
            f"Missing dependency ({exc}). Install with:\n"
            "  pip install torch spandrel coremltools numpy",
            file=sys.stderr,
        )
        return 1

    print(f"[1/5] Loading weights via spandrel: {args.weights}")
    descriptor = spandrel.ModelLoader().load_from_file(str(args.weights))
    model = descriptor.model.eval().cpu().float()
    print(f"      Architecture: {descriptor.architecture.name}, scale: {descriptor.scale}x")

    print(f"[2/5] Tracing TorchScript with shape (1, 3, {args.tile}, {args.tile})...")
    example = torch.rand(1, 3, args.tile, args.tile, dtype=torch.float32)
    with torch.no_grad():
        traced = torch.jit.trace(model, example)
        ref_out = traced(example)
    print(f"      Output shape: {tuple(ref_out.shape)}")

    if tuple(ref_out.shape) != (1, 3, args.tile * 4, args.tile * 4):
        parser.error("expected a 4x RGB model with NCHW output")

    print("[3/5] Converting to CoreML MLProgram (FP16 MLMultiArray, iOS 16+)...")
    mlmodel = ct.convert(
        traced,
        convert_to="mlprogram",
        minimum_deployment_target=ct.target.iOS16,
        compute_precision=ct.precision.FLOAT16,
        inputs=[
            ct.TensorType(
                name="input",
                shape=(1, 3, args.tile, args.tile),
                dtype=np.float16,
            )
        ],
        outputs=[
            ct.TensorType(
                name="output",
                dtype=np.float16,
            )
        ],
    )

    mlmodel.user_defined_metadata["CXO.outputMax"] = "1"
    mlmodel.user_defined_metadata["FilmEdit.outputMax"] = "1"
    mlmodel.author = "CXO FilmPack (PurePhoto-SPAN)"
    mlmodel.short_description = (
        f"PurePhoto-SPAN {descriptor.scale}x FP16 super-resolution model "
        "(MLMultiArray input/output for 16-bit linear / Display P3 pipeline)"
    )

    args.output.parent.mkdir(parents=True, exist_ok=True)
    mlmodel.save(str(args.output))
    print(f"[4/5] Saved: {args.output}")

    # Verify CoreML FP16 output against PyTorch FP32 reference (on macOS with CoreML runtime)
    print("[5/5] Verifying CoreML FP16 vs. PyTorch FP32 numerical accuracy...")
    try:
        loaded = ct.models.MLModel(str(args.output))
        test_np = example.numpy().astype(np.float16)
        pred = loaded.predict({"input": test_np})["output"].astype(np.float32)
        ref_np = ref_out.numpy().astype(np.float32)
        if pred.shape != ref_np.shape:
            print(f"Unexpected CoreML output shape: {pred.shape}", file=sys.stderr)
            return 2
        if not np.all(np.isfinite(pred)):
            print("      ERROR: CoreML FP16 output contains NaN/Inf! Consider FLOAT32 fallback.", file=sys.stderr)
            return 2
        diff = np.abs(pred - ref_np)
        max_abs = float(diff.max())
        mse = float(np.mean((pred - ref_np) ** 2))
        psnr = float("inf") if mse == 0.0 else 10.0 * np.log10(1.0 / mse)
        print(f"      FP16 vs FP32: PSNR = {psnr:.2f} dB, max_abs_diff = {max_abs:.6f}")
        if psnr < 38.0:
            print(
                "      WARNING: PSNR < 38 dB indicates noticeable FP16 drift; "
                "inspect visual output or test ct.precision.FLOAT32.",
                file=sys.stderr,
            )
    except Exception as exc:
        print(f"      Runtime verification failed ({exc}).", file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
