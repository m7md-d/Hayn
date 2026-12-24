"""Export QuickSRNet-Small x2 as Core ML FP16 and LiteRT FP32."""
import argparse
import hashlib
from pathlib import Path
import subprocess

import numpy as np
import torch
from torch import nn

ROOT = Path(__file__).resolve().parents[2]
SIDE = 512
SHA256 = "d95d70f1d2366cb9c28d99f8c7aa5bb07e1ffeaf5d7e30d9c66ab0fa28c6d0f8"


class IgnoreOptimizer:
    pass


def empty_mapping(*_):
    return {}


class QuickSRNet(nn.Module):
    def __init__(self):
        super().__init__()
        self.cnn = nn.Sequential(
            nn.Conv2d(3, 32, 3, padding=1), nn.Hardtanh(0.0, 1.0),
            nn.Conv2d(32, 32, 3, padding=1), nn.Hardtanh(0.0, 1.0),
            nn.Conv2d(32, 32, 3, padding=1), nn.Hardtanh(0.0, 1.0),
        )
        self.conv_last = nn.Conv2d(32, 12, 3, padding=1)
        self.shuffle = nn.PixelShuffle(2)

    def forward(self, frame):
        return self.shuffle(self.conv_last(self.cnn(frame)).clamp(0.0, 1.0))


class AndroidSubpixels(nn.Module):
    def __init__(self, model):
        super().__init__()
        # Represent the same activations in [0, 6] so mobile delegates can
        # fuse RELU6. The first convolution scales pixels; each bias follows
        # the activation scale. Subsequent convolution weights stay intact.
        self.layers = nn.ModuleList([model.cnn[i] for i in (0, 2, 4)] + [model.conv_last])
        with torch.no_grad():
            self.layers[0].weight.mul_(6)
            for layer in self.layers:
                layer.bias.mul_(6)

    def forward(self, frame):
        x = frame.permute(0, 3, 1, 2)
        for layer in self.layers:
            x = torch.nn.functional.relu6(layer(x))
        # Keep the twelve subpixel channels in the tensor. Packing them
        # into RGB is part of the GL effect's existing copy to the video.
        return (x / 6).permute(0, 2, 3, 1)


def export(checkpoint, scratch, android_only, ios_only):
    if hashlib.sha256(checkpoint.read_bytes()).hexdigest() != SHA256:
        raise ValueError("Unexpected QuickSRNet-Small x2 checkpoint")
    safe = [(IgnoreOptimizer, "torch.optim.adam.Adam"),
            (empty_mapping, "collections.defaultdict"), dict]
    with torch.serialization.safe_globals(safe):
        weights = torch.load(checkpoint, map_location="cpu", weights_only=True)
    model = QuickSRNet().eval()
    model.load_state_dict(weights["state_dict"], strict=True)

    if not android_only:
        import coremltools as ct

        shape = (1, 3, SIDE, SIDE)
        result = ct.convert(
            torch.jit.trace(model, torch.zeros(shape)), convert_to="mlprogram",
            inputs=[ct.TensorType(name="frame", shape=shape, dtype=np.float32)],
            outputs=[ct.TensorType(name="upscaled", dtype=np.float32)],
            minimum_deployment_target=ct.target.iOS15,
            compute_precision=ct.precision.FLOAT16, skip_model_load=True,
        )
        scratch.mkdir(parents=True, exist_ok=True)
        package = scratch / "quicksrnet_x2.mlpackage"
        result.save(str(package))
        ios_dir = ROOT / "ios/Runner/Models/QuickSRNet"
        ios_dir.mkdir(parents=True, exist_ok=True)
        subprocess.run(["xcrun", "coremlcompiler", "compile", str(package), str(ios_dir)], check=True)

    if not ios_only:
        import litert_torch

        path = ROOT / "android/app/src/main/assets/models/quicksrnet_x2.tflite"
        path.parent.mkdir(parents=True, exist_ok=True)
        litert_torch.convert(AndroidSubpixels(model).eval(), (torch.zeros(1, SIDE, SIDE, 3),)).export(str(path))


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("checkpoint", type=Path)
    parser.add_argument("--scratch", type=Path, default=ROOT / "test-data/quicksrnet-video/export")
    target = parser.add_mutually_exclusive_group()
    target.add_argument("--android-only", action="store_true")
    target.add_argument("--ios-only", action="store_true")
    args = parser.parse_args()
    torch.set_num_threads(4)
    export(args.checkpoint, args.scratch, args.android_only, args.ios_only)
