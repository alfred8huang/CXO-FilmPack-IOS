#!/usr/bin/env python3
"""Convert RealESRGAN_x2plus.pth to FP16 CoreML (sr_x2_512.mlpackage) and zip for CXO-FilmPack-iOS.

Usage:
    pip install torch coremltools numpy
    # Download RealESRGAN_x2plus.pth from:
    # https://github.com/xinntao/Real-ESRGAN/releases/download/v0.2.1/RealESRGAN_x2plus.pth
    python3 tools/convert_realesrgan_x2_coreml.py \
        --weights /path/to/RealESRGAN_x2plus.pth \
        --output-dir ./build_models

Outputs:
    <output-dir>/sr_x2_512.mlpackage       (input: [1, 3, 512, 512] -> output: [1, 3, 1024, 1024], FP16)
    <output-dir>/sr_x2_512.mlpackage.zip   (ready for GitHub Releases / Files app Documents/Models/)
"""

import argparse
import os
import zipfile
from pathlib import Path

import coremltools as ct
import torch
import torch.nn as nn
import torch.nn.functional as F


# ---------------------------------------------------------------------------
# Standalone RRDBNet (matches official RealESRGAN_x2plus architecture)
# ---------------------------------------------------------------------------


def make_layer(basic_block, num_basic_block, **kwarg):
    layers = []
    for _ in range(num_basic_block):
        layers.append(basic_block(**kwarg))
    return nn.Sequential(*layers)


class ResidualDenseBlock(nn.Module):
    def __init__(self, num_feat=64, num_grow_ch=32):
        super().__init__()
        self.conv1 = nn.Conv2d(num_feat, num_grow_ch, 3, 1, 1)
        self.conv2 = nn.Conv2d(num_feat + num_grow_ch, num_grow_ch, 3, 1, 1)
        self.conv3 = nn.Conv2d(num_feat + 2 * num_grow_ch, num_grow_ch, 3, 1, 1)
        self.conv4 = nn.Conv2d(num_feat + 3 * num_grow_ch, num_grow_ch, 3, 1, 1)
        self.conv5 = nn.Conv2d(num_feat + 4 * num_grow_ch, num_feat, 3, 1, 1)
        self.lrelu = nn.LeakyReLU(negative_slope=0.2, inplace=True)

    def forward(self, x):
        x1 = self.lrelu(self.conv1(x))
        x2 = self.lrelu(self.conv2(torch.cat((x, x1), 1)))
        x3 = self.lrelu(self.conv3(torch.cat((x, x1, x2), 1)))
        x4 = self.lrelu(self.conv4(torch.cat((x, x1, x2, x3), 1)))
        x5 = self.conv5(torch.cat((x, x1, x2, x3, x4), 1))
        return x5 * 0.2 + x


class RRDB(nn.Module):
    def __init__(self, num_feat, num_grow_ch=32):
        super().__init__()
        self.rdb1 = ResidualDenseBlock(num_feat, num_grow_ch)
        self.rdb2 = ResidualDenseBlock(num_feat, num_grow_ch)
        self.rdb3 = ResidualDenseBlock(num_feat, num_grow_ch)

    def forward(self, x):
        out = self.rdb1(x)
        out = self.rdb2(out)
        out = self.rdb3(out)
        return out * 0.2 + x


class RRDBNetX2(nn.Module):
    """RealESRGAN_x2plus uses scale=2 pixel_unshuffle at input (3 -> 12 ch) + two 2× upsamples."""

    def __init__(self, num_in_ch=3, num_out_ch=3, scale=2, num_feat=64, num_block=23, num_grow_ch=32):
        super().__init__()
        self.scale = scale
        if scale == 2:
            num_in_ch = num_in_ch * 4
        elif scale == 1:
            num_in_ch = num_in_ch * 16
        self.conv_first = nn.Conv2d(num_in_ch, num_feat, 3, 1, 1)
        self.body = make_layer(RRDB, num_block, num_feat=num_feat, num_grow_ch=num_grow_ch)
        self.conv_body = nn.Conv2d(num_feat, num_feat, 3, 1, 1)
        self.conv_up1 = nn.Conv2d(num_feat, num_feat, 3, 1, 1)
        self.conv_up2 = nn.Conv2d(num_feat, num_feat, 3, 1, 1)
        self.conv_hr = nn.Conv2d(num_feat, num_feat, 3, 1, 1)
        self.conv_last = nn.Conv2d(num_feat, num_out_ch, 3, 1, 1)
        self.lrelu = nn.LeakyReLU(negative_slope=0.2, inplace=True)

    def forward(self, x):
        if self.scale == 2:
            feat = F.pixel_unshuffle(x, 2)
        elif self.scale == 1:
            feat = F.pixel_unshuffle(x, 4)
        else:
            feat = x
        feat = self.conv_first(feat)
        body_feat = self.conv_body(self.body(feat))
        feat = feat + body_feat
        feat = self.lrelu(self.conv_up1(F.interpolate(feat, scale_factor=2.0, mode="nearest")))
        feat = self.lrelu(self.conv_up2(F.interpolate(feat, scale_factor=2.0, mode="nearest")))
        out = self.conv_last(self.lrelu(self.conv_hr(feat)))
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


def main() -> None:
    parser = argparse.ArgumentParser(description="Convert RealESRGAN_x2plus.pth to FP16 CoreML .mlpackage + .zip")
    parser.add_argument("--weights", required=True, type=Path, help="Path to RealESRGAN_x2plus.pth")
    parser.add_argument("--output-dir", default=Path("build_models"), type=Path, help="Output directory")
    parser.add_argument("--tile-size", default=512, type=int, help="Input tile size (default: 512 -> 1024 output)")
    args = parser.parse_args()

    args.output_dir.mkdir(parents=True, exist_ok=True)
    mlpackage_path = args.output_dir / f"sr_x2_{args.tile_size}.mlpackage"
    zip_path = args.output_dir / f"sr_x2_{args.tile_size}.mlpackage.zip"

    print(f"[1/4] Loading weights from {args.weights} ...")
    ckpt = torch.load(args.weights, map_location="cpu")
    if isinstance(ckpt, dict):
        state = ckpt.get("params_ema") or ckpt.get("params") or ckpt.get("state_dict") or ckpt
    else:
        state = ckpt

    model = RRDBNetX2(num_in_ch=3, num_out_ch=3, scale=2, num_feat=64, num_block=23, num_grow_ch=32)
    model.load_state_dict(state, strict=True)
    model.eval()

    print(f"[2/4] Tracing PyTorch model at [1, 3, {args.tile_size}, {args.tile_size}] ...")
    dummy = torch.rand(1, 3, args.tile_size, args.tile_size, dtype=torch.float32)
    with torch.no_grad():
        traced = torch.jit.trace(model, dummy)

    print("[3/4] Converting to FP16 CoreML MLProgram (iOS 17+) ...")
    mlmodel = ct.convert(
        traced,
        convert_to="mlprogram",
        inputs=[ct.TensorType(name="input", shape=dummy.shape, dtype=float)],
        outputs=[ct.TensorType(name="output", dtype=float)],
        compute_precision=ct.precision.FLOAT16,
        minimum_deployment_target=ct.target.iOS17,
    )
    mlmodel.short_description = "Real-ESRGAN x2plus FP16 2x Super-Resolution for CXO-FilmPack-iOS"
    mlmodel.save(str(mlpackage_path))
    print(f"      Saved {mlpackage_path}")

    print(f"[4/4] Packaging {zip_path} ...")
    zip_mlpackage(mlpackage_path, zip_path)
    size_mb = zip_path.stat().st_size / (1024 * 1024)
    print(f"Done! {zip_path} ({size_mb:.1f} MB)")


if __name__ == "__main__":
    main()
