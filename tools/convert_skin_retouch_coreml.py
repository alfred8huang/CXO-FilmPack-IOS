#!/usr/bin/env python3
"""Convert ModelScope cv_unet_skin-retouching (ONNX or PyTorch) to FP16 CoreML (skin_retouch_512.mlpackage) + zip.

Usage:
    pip install torch coremltools onnx onnx2torch numpy
    # Option A (from ONNX exported from ModelScope damo/cv_unet_skin-retouching):
    python3 tools/convert_skin_retouch_coreml.py \
        --onnx /path/to/skin_retouching.onnx \
        --output-dir ./build_models

    # Option B (from TorchScript .pt / .pth traced at [1, 3, 512, 512]):
    python3 tools/convert_skin_retouch_coreml.py \
        --torchscript /path/to/skin_retouching_traced.pt \
        --output-dir ./build_models

Outputs:
    <output-dir>/skin_retouch_512.mlpackage       (input: [1, 3, 512, 512] -> output: [1, 3, 512, 512], FP16)
    <output-dir>/skin_retouch_512.mlpackage.zip   (ready for GitHub Releases / Files app Documents/Models/)
"""

import argparse
import os
import zipfile
from pathlib import Path

import coremltools as ct
import torch
import torch.nn as nn


class NormalizedWrapper(nn.Module):
    """Wraps a skin-retouching model so CXO-FilmPack-iOS passes [0, 1] RGB and receives [0, 1] RGB."""

    def __init__(self, core: nn.Module, input_range: str = "zero_one"):
        super().__init__()
        self.core = core
        self.input_range = input_range

    def forward(self, x: torch.Tensor) -> torch.Tensor:
        if self.input_range == "neg_one_one":
            inp = x * 2.0 - 1.0
        elif self.input_range == "0_255":
            inp = x * 255.0
        else:
            inp = x

        out = self.core(inp)
        if isinstance(out, (tuple, list)):
            out = out[0]

        if self.input_range == "neg_one_one":
            out = (out + 1.0) * 0.5
        elif self.input_range == "0_255":
            out = out / 255.0
        return torch.clamp(out, 0.0, 1.0)


def zip_mlpackage(mlpackage_path: Path, zip_path: Path) -> None:
    with zipfile.ZipFile(zip_path, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=6) as zf:
        root_name = mlpackage_path.name
        for dirpath, _, filenames in os.walk(mlpackage_path):
            for fname in sorted(filenames):
                if fname.startswith("._") or fname == ".DS_Store":
                    continue
                full = Path(dirpath) / fname
                rel = full.relative_to(mlpackage_path)
                zf.write(full, arcname=str(Path(root_name) / rel))


def load_source_module(onnx_path: Path | None, torchscript_path: Path | None) -> nn.Module:
    if onnx_path is not None:
        try:
            import onnx2torch
        except ImportError as exc:
            raise SystemExit("Please install onnx2torch: pip install onnx onnx2torch") from exc
        print(f"[1/4] Loading ONNX graph via onnx2torch from {onnx_path} ...")
        module = onnx2torch.convert(str(onnx_path))
        module.eval()
        return module
    if torchscript_path is not None:
        print(f"[1/4] Loading TorchScript module from {torchscript_path} ...")
        module = torch.jit.load(str(torchscript_path), map_location="cpu")
        module.eval()
        return module
    raise SystemExit("Provide either --onnx or --torchscript.")


def main() -> None:
    parser = argparse.ArgumentParser(
        description="Convert ModelScope cv_unet_skin-retouching to FP16 CoreML .mlpackage + .zip"
    )
    src = parser.add_mutually_exclusive_group(required=True)
    src.add_argument("--onnx", type=Path, help="Path to exported cv_unet_skin-retouching ONNX file")
    src.add_argument("--torchscript", type=Path, help="Path to TorchScript .pt/.pth file")
    parser.add_argument("--output-dir", default=Path("build_models"), type=Path, help="Output directory")
    parser.add_argument("--size", default=512, type=int, help="Square input/output resolution (default: 512)")
    parser.add_argument(
        "--input-range",
        choices=["zero_one", "neg_one_one", "0_255"],
        default="neg_one_one",
        help="Model internal I/O normalization (ModelScope cv_unet_skin-retouching uses [-1, 1] -> neg_one_one)",
    )
    args = parser.parse_args()

    args.output_dir.mkdir(parents=True, exist_ok=True)
    mlpackage_path = args.output_dir / f"skin_retouch_{args.size}.mlpackage"
    zip_path = args.output_dir / f"skin_retouch_{args.size}.mlpackage.zip"

    core = load_source_module(args.onnx, args.torchscript)
    wrapped = NormalizedWrapper(core, input_range=args.input_range).eval()

    print(f"[2/4] Tracing model at [1, 3, {args.size}, {args.size}] ...")
    dummy = torch.rand(1, 3, args.size, args.size, dtype=torch.float32)
    with torch.no_grad():
        traced = torch.jit.trace(wrapped, dummy)

    print("[3/4] Converting to FP16 CoreML MLProgram (iOS 17+) ...")
    mlmodel = ct.convert(
        traced,
        convert_to="mlprogram",
        inputs=[ct.TensorType(name="input", shape=dummy.shape, dtype=float)],
        outputs=[ct.TensorType(name="output", dtype=float)],
        compute_precision=ct.precision.FLOAT16,
        minimum_deployment_target=ct.target.iOS17,
    )
    mlmodel.short_description = "ModelScope cv_unet_skin-retouching FP16 512x512 for CXO-FilmPack-iOS"
    mlmodel.save(str(mlpackage_path))
    print(f"      Saved {mlpackage_path}")

    print(f"[4/4] Packaging {zip_path} ...")
    zip_mlpackage(mlpackage_path, zip_path)
    size_mb = zip_path.stat().st_size / (1024 * 1024)
    print(f"Done! {zip_path} ({size_mb:.1f} MB)")


if __name__ == "__main__":
    main()
