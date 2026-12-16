#!/usr/bin/env python3
"""Convert ModelScope cv_unet_skin-retouching (PyTorch weights, ONNX, or TorchScript) to FP16 CoreML + zip.

Usage:
    pip install torch coremltools numpy
    # Option A (recommended — direct from ModelScope damo/cv_unet_skin-retouching pytorch_model.pt):
    python3 tools/convert_skin_retouch_coreml.py \
        --weights /path/to/pytorch_model.pt \
        --output-dir ./build_models

    # Option B (from ONNX):
    python3 tools/convert_skin_retouch_coreml.py \
        --onnx /path/to/skin_retouching.onnx \
        --output-dir ./build_models

    # Option C (from TorchScript .pt):
    python3 tools/convert_skin_retouch_coreml.py \
        --torchscript /path/to/skin_retouching_traced.pt \
        --output-dir ./build_models

Outputs:
    <output-dir>/skin_retouch_512.mlpackage       (input: [1, 3, 512, 512] -> output: [1, 3, 512, 512], FP32 I/O, FP16 compute)
    <output-dir>/skin_retouch_512.mlpackage.zip   (ready for GitHub Releases / Files app Documents/Models/)
"""

import argparse
import os
import zipfile
from pathlib import Path

import coremltools as ct
import numpy as np
import torch
import torch.nn as nn


# ---------------------------------------------------------------------------
# Standalone ModelScope cv_unet_skin-retouching UNet(3, 3) architecture
# Input: [-1, 1] normalized RGB; Output: [0, 1] adjustment map (0.5 is neutral), not a photo
# ---------------------------------------------------------------------------


class _DoubleConv(nn.Module):
    def __init__(self, in_ch: int, out_ch: int):
        super().__init__()
        self.conv = nn.Sequential(
            nn.Conv2d(in_ch, out_ch, 3, padding=1),
            nn.BatchNorm2d(out_ch),
            nn.ReLU(inplace=True),
            nn.Conv2d(out_ch, out_ch, 3, padding=1),
            nn.BatchNorm2d(out_ch),
            nn.ReLU(inplace=True),
        )

    def forward(self, x: torch.Tensor) -> torch.Tensor:
        return self.conv(x)


class _InConv(nn.Module):
    def __init__(self, in_ch: int, out_ch: int):
        super().__init__()
        self.conv = _DoubleConv(in_ch, out_ch)

    def forward(self, x: torch.Tensor) -> torch.Tensor:
        return self.conv(x)


class _Down(nn.Module):
    def __init__(self, in_ch: int, out_ch: int):
        super().__init__()
        self.mpconv = nn.Sequential(nn.MaxPool2d(2), _DoubleConv(in_ch, out_ch))

    def forward(self, x: torch.Tensor) -> torch.Tensor:
        return self.mpconv(x)


class _Up(nn.Module):
    def __init__(self, in_ch: int, out_ch: int):
        super().__init__()
        self.up = nn.Upsample(scale_factor=2, mode="bilinear", align_corners=True)
        self.conv = _DoubleConv(in_ch, out_ch)

    def forward(self, x1: torch.Tensor, x2: torch.Tensor) -> torch.Tensor:
        x1 = self.up(x1)
        return self.conv(torch.cat([x2, x1], dim=1))


class _OutConv(nn.Module):
    def __init__(self, in_ch: int, out_ch: int):
        super().__init__()
        self.conv = nn.Conv2d(in_ch, out_ch, 1)

    def forward(self, x: torch.Tensor) -> torch.Tensor:
        return self.conv(x)


class SkinRetouchUNet(nn.Module):
    def __init__(self, n_channels: int = 3, n_classes: int = 3):
        super().__init__()
        self.inc = _InConv(n_channels, 64)
        self.down1 = _Down(64, 128)
        self.down2 = _Down(128, 256)
        self.down3 = _Down(256, 512)
        self.down4 = _Down(512, 512)
        self.up1 = _Up(1024, 256)
        self.up2 = _Up(512, 128)
        self.up3 = _Up(256, 64)
        self.up4 = _Up(128, 64)
        self.outc = _OutConv(64, n_classes)
        self.sigmoid = nn.Sigmoid()

    def forward(self, x: torch.Tensor) -> torch.Tensor:
        x1 = self.inc(x)
        x2 = self.down1(x1)
        x3 = self.down2(x2)
        x4 = self.down3(x3)
        x5 = self.down4(x4)
        y = self.up1(x5, x4)
        y = self.up2(y, x3)
        y = self.up3(y, x2)
        y = self.up4(y, x1)
        return self.sigmoid(self.outc(y))


class NormalizedWrapper(nn.Module):
    """Wraps a skin-retouching model so CXO-FilmPack-iOS passes [0, 1] RGB and receives [0, 1] RGB."""

    def __init__(self, core: nn.Module, input_range: str = "neg_one_one", output_range: str = "zero_one",
                 output_kind: str = "map", bgr: bool = False):
        super().__init__()
        self.output_kind = output_kind
        self.bgr = bgr
        self.core = core
        self.input_range = input_range
        self.output_range = output_range

    def forward(self, x: torch.Tensor) -> torch.Tensor:
        if self.input_range == "neg_one_one":
            inp = x * 2.0 - 1.0
        elif self.input_range == "0_255":
            inp = x * 255.0
        else:
            inp = x

        out = self.core(inp.flip(1) if self.bgr else inp)
        if isinstance(out, (tuple, list)):
            out = out[0]

        if self.output_range == "neg_one_one":
            out = (out + 1.0) * 0.5
        elif self.output_range == "0_255":
            out = out / 255.0
        if self.bgr:
            out = out.flip(1)
        out = out.clamp(0.0, 1.0)
        if self.output_kind == "map":
            # ModelScope SkinRetouchingPipeline.predict_roi, degree=1.
            # The input is display RGB. A neutral map must reproduce it exactly.
            out = x + (2.0 * out - 1.0) * x * (1.0 - x)
        return out.clamp(0.0, 1.0)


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


def load_source_module(weights_path: Path | None, onnx_path: Path | None, torchscript_path: Path | None) -> nn.Module:
    if weights_path is not None:
        print(f"[1/4] Loading ModelScope UNet weights from {weights_path} ...")
        ckpt = torch.load(weights_path, map_location="cpu", weights_only=True)
        state = ckpt["generator"] if isinstance(ckpt, dict) and "generator" in ckpt else ckpt
        model = SkinRetouchUNet(3, 3)
        # Ignore only the training-only deep supervision heads.
        state = {k: v for k, v in state.items() if not k.startswith("dsoutc")}
        model.load_state_dict(state, strict=True)
        model.eval()
        return model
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
    raise SystemExit("Provide --weights, --onnx, or --torchscript.")


def main() -> None:
    parser = argparse.ArgumentParser(
        description="Convert ModelScope cv_unet_skin-retouching to FP16 CoreML .mlpackage + .zip"
    )
    src = parser.add_mutually_exclusive_group(required=True)
    src.add_argument("--weights", type=Path, help="Path to ModelScope pytorch_model.pt checkpoint")
    src.add_argument("--onnx", type=Path, help="Path to exported cv_unet_skin-retouching ONNX file")
    src.add_argument("--torchscript", type=Path, help="Path to TorchScript .pt/.pth file")
    parser.add_argument("--output-dir", default=Path("build_models"), type=Path, help="Output directory")
    parser.add_argument("--size", default=512, type=int, help="Square input/output resolution (default: 512)")
    parser.add_argument(
        "--input-range",
        choices=["zero_one", "neg_one_one", "0_255"],
        default="neg_one_one",
        help="Model internal input range (ModelScope UNet expects [-1, 1] -> neg_one_one)",
    )
    parser.add_argument(
        "--output-range",
        choices=["zero_one", "neg_one_one", "0_255"],
        default="zero_one",
        help="Model internal output range (ModelScope UNet ends with Sigmoid [0, 1] -> zero_one)",
    )
    parser.add_argument("--output-kind", choices=["map", "rgb"], default="map",
                        help="Use rgb only for graphs that already return the composited image")
    parser.add_argument("--bgr", action="store_true", help="Source graph uses BGR input and output")
    args = parser.parse_args()
    if args.weights and (args.bgr or args.output_kind != "map" or
                         args.input_range != "neg_one_one" or args.output_range != "zero_one"):
        parser.error("ModelScope weights require normalized RGB input and a sigmoid adjustment map")

    args.output_dir.mkdir(parents=True, exist_ok=True)
    mlpackage_path = args.output_dir / f"skin_retouch_{args.size}.mlpackage"
    zip_path = args.output_dir / f"skin_retouch_{args.size}.mlpackage.zip"

    core = load_source_module(args.weights, args.onnx, args.torchscript)
    wrapped = NormalizedWrapper(core, input_range=args.input_range, output_range=args.output_range,
                                output_kind=args.output_kind, bgr=args.bgr).eval()

    print(f"[2/4] Tracing model at [1, 3, {args.size}, {args.size}] ...")
    dummy = torch.rand(1, 3, args.size, args.size, dtype=torch.float32)
    with torch.no_grad():
        traced = torch.jit.trace(wrapped, dummy)

    print("[3/4] Converting to FP16 CoreML MLProgram (iOS 17+) ...")
    mlmodel = ct.convert(
        traced,
        convert_to="mlprogram",
        inputs=[ct.TensorType(name="input", shape=dummy.shape, dtype=np.float32)],
        outputs=[ct.TensorType(name="output", dtype=np.float32)],
        compute_precision=ct.precision.FLOAT16,
        minimum_deployment_target=ct.target.iOS17,
    )
    mlmodel.short_description = "CXO skin retouch: composited sRGB [0,1], NCHW"
    mlmodel.save(str(mlpackage_path))
    print(f"      Saved {mlpackage_path}")

    print(f"[4/4] Packaging {zip_path} ...")
    zip_mlpackage(mlpackage_path, zip_path)
    size_mb = zip_path.stat().st_size / (1024 * 1024)
    print(f"Done! {zip_path} ({size_mb:.1f} MB)")


if __name__ == "__main__":
    main()
