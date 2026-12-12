"""Export local NAFNet/KAIR checkpoints on macOS with torch, numpy and coremltools."""
import argparse
import json
from pathlib import Path
import sys
import tempfile

ASSETS = Path(__file__).resolve().parents[1] / "Assets"


def main():
    specs = {s["id"]: s for s in json.loads((ASSETS / "models_manifest.json").read_text())}
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("id", choices=specs)
    p.add_argument("weights", type=Path)
    p.add_argument("--repo", type=Path, required=True, help="Trusted NAFNet or KAIR checkout")
    p.add_argument("--out", type=Path, default=ASSETS)
    p.add_argument("--naf-config", type=Path, help="JSON constructor kwargs for a custom NAFNet")
    args = p.parse_args()
    spec = specs[args.id]
    args.out.mkdir(parents=True, exist_ok=True)
    dest = args.out / spec["file"]
    if dest.exists():
        p.error(f"refusing to overwrite {dest}")
    import torch
    import numpy as np
    import coremltools as ct
    sys.path.insert(0, str(args.repo.resolve()))
    state = torch.load(args.weights, map_location="cpu", weights_only=True)
    for key in ("params_ema", "params", "state_dict"):
        if key in state:
            state = state[key]
            break
    state = {k.removeprefix("module."): v for k, v in state.items()}
    if spec["channels"] == 3:
        from basicsr.models.archs.NAFNet_arch import NAFNet
        kwargs = dict(img_channel=3, width=state["intro.weight"].shape[0],
                      middle_blk_num=12, enc_blk_nums=[2, 2, 4, 8], dec_blk_nums=[2, 2, 2, 2])
        model = NAFNet(**(json.loads(args.naf_config.read_text()) if args.naf_config else kwargs))
    else:
        from models.network_unet import UNetRes
        model = UNetRes(in_nc=4, out_nc=3, nc=[64, 128, 256, 512], nb=4,
                        act_mode="R", downsample_mode="strideconv", upsample_mode="convtranspose")
    model.load_state_dict(state, strict=True)
    model.eval()
    torch.manual_seed(177)
    shape = (1, spec["channels"], 512, 512)
    probes = [torch.rand(shape), torch.linspace(0, 1, 512).expand(shape).contiguous()]
    if shape[1] == 4:
        for i, x in enumerate(probes):
            x[:, 3] = [0.01, 0.08][i]
    with torch.no_grad():
        refs = [model(x).numpy() for x in probes]
        # NAFNet's custom autograd Function is not portable to TorchScript.
        def norm(self, x):
            d = x - x.mean(dim=1, keepdim=True)
            y = d / torch.sqrt((d*d).mean(dim=1, keepdim=True) + self.eps)
            return y*self.weight.view(1, -1, 1, 1) + self.bias.view(1, -1, 1, 1)
        for layer in model.modules():
            if type(layer).__name__ == "LayerNorm2d":
                layer.forward = norm.__get__(layer)
        traced = torch.jit.trace(model, probes[0], strict=True)
        for x, ref in zip(probes, refs):
            np.testing.assert_allclose(traced(x).numpy(), ref, atol=2e-5, rtol=2e-5)
    package = ct.convert(traced, convert_to="mlprogram", minimum_deployment_target=ct.target.iOS17,
                         compute_precision=ct.precision.FLOAT32,
                         inputs=[ct.TensorType(name="input", shape=shape, dtype=np.float32)],
                         outputs=[ct.TensorType(name="output", dtype=np.float32)])
    with tempfile.TemporaryDirectory(dir=args.out) as tmp:
        candidate = Path(tmp) / dest.name
        package.save(str(candidate))
        verified = ct.models.MLModel(str(candidate), compute_units=ct.ComputeUnit.CPU_ONLY)
        for x, ref in zip(probes, refs):
            out = verified.predict({"input": x.numpy()})["output"]
            if out.shape != (1, 3, 512, 512) or not np.isfinite(out).all():
                raise ValueError("invalid output")
            np.testing.assert_allclose(out, ref, rtol=1e-3, atol=5e-4, equal_nan=False)
        candidate.rename(dest)
    print("Verified", dest)


if __name__ == "__main__":
    main()
