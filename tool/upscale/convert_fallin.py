#!/usr/bin/env python3
"""Fallin Soft ×2 for the phones' accelerators (Hayn UI-36).

From the published ONNX (renarchi, CC BY 4.0) to:
  * ios/Runner/Models/fallin/fallin_x2_608.mlmodelc   Core ML, FP16, iOS 15+ (the app's minimum)
  * android/app/src/main/assets/models/fallin/fallin_x2_608.tflite   LiteRT

Both take one fixed tile: [1, 3, 608, 608] float32 in [0, 1] (512 pixels and
48 of context on each side, DarkLib's upscale geometry) and return
[1, 3, 1216, 1216]. Each is checked against ONNX Runtime on the original
model and the run fails below the thresholds. The check also writes the
device test's fixtures (u8 tile and ONNX Runtime's result) to --fixtures.

Setup (Python 3.12):
  uv venv -p 3.12 .venv && VIRTUAL_ENV=.venv uv pip install -r tool/upscale/requirements.txt
Run from the repository root:
  .venv/bin/python tool/upscale/convert_fallin.py 2x_Fallin_soft_renarchi_fp32.onnx
"""

from __future__ import annotations

import argparse
import json
import shutil
import subprocess
import tempfile
from hashlib import sha256
from pathlib import Path

import numpy as np
import onnx
import onnxruntime as ort
import torch
import torch.nn.functional as F
from onnx import TensorProto, helper, numpy_helper
from onnx.reference import ReferenceEvaluator
from PIL import Image

SOURCE_SHA256 = "487792c65406a6851a6bd48d5cbdcee75317fdc3e241f02fe7054936b9914d15"
SIDE = 608  # DarkLib: TILE 512 + 2 × HALO 48
ROOT = Path(__file__).resolve().parents[2]
IOS_OUT = ROOT / "ios/Runner/Models/fallin/fallin_x2_608.mlmodelc"
ANDROID_OUT = ROOT / "android/app/src/main/assets/models/fallin/fallin_x2_608.tflite"
# FP16 on the accelerator (Neural Engine, GPU) differs from FP32 by at most a
# couple of 8-bit steps; FP32 paths must match to rounding.
MIN_PSNR_FP16 = 60.0
MIN_PSNR_FP32 = 120.0


def rewrite_crops(model: onnx.ModelProto) -> onnx.ModelProto:
    """Five constant negative Pads only crop; Core ML refuses negative pads,
    so each becomes the equivalent Slice. The weights are unchanged."""
    crop_nodes = [
        node for node in model.graph.node
        if node.op_type == "Pad" and node.name in {f"/Pad_{i}" for i in range(1, 6)}
    ]
    if len(crop_nodes) != 5:
        raise ValueError("Expected five crop-only Pad nodes.")
    outputs = [node.input[1] for node in crop_nodes]
    model.graph.value_info.extend(
        helper.make_tensor_value_info(name, TensorProto.INT64, [8]) for name in outputs
    )
    constants = onnx.utils.Extractor(model).extract_model([], outputs)
    for node, borders in zip(crop_nodes, ReferenceEvaluator(constants).run(None, {})):
        if not (borders <= 0).all():
            raise ValueError(f"{node.name} mixes positive padding with cropping.")
        leading, trailing = np.split(borders, 2)
        axes = np.flatnonzero((leading < 0) | (trailing < 0))
        starts = -leading[axes]
        ends = np.where(trailing[axes] < 0, trailing[axes], np.iinfo(np.int32).max)
        slice_inputs = []
        for label, value in zip(("starts", "ends", "axes"), (starts, ends, axes)):
            name = f"{node.name}/{label}"
            model.graph.initializer.append(numpy_helper.from_array(value.astype(np.int64), name))
            slice_inputs.append(name)
        data = node.input[0]
        node.op_type = "Slice"
        del node.attribute[:]
        node.input[:] = [data, *slice_inputs]
    return onnx.utils.Extractor(model).extract_model(
        [v.name for v in model.graph.input], [v.name for v in model.graph.output]
    )


def static_graph(model: onnx.ModelProto) -> onnx.ModelProto:
    """Fix the input to one tile and fold every shape computation; constants
    become initializers so the PyTorch import sees fixed values."""
    import onnxsim

    model, ok = onnxsim.simplify(
        model, overwrite_input_shapes={model.graph.input[0].name: [1, 3, SIDE, SIDE]}
    )
    if not ok:
        raise RuntimeError("onnxsim could not verify the fixed-size graph.")
    kept = []
    for node in model.graph.node:
        if node.op_type == "Constant":
            tensor = helper.get_attribute_value(node.attribute[0])
            tensor.name = node.output[0]
            model.graph.initializer.append(tensor)
        else:
            kept.append(node)
    del model.graph.node[:]
    model.graph.node.extend(kept)
    onnx.checker.check_model(model)
    return model


class _Fixed(torch.nn.Module):
    def __init__(self, fn):
        super().__init__()
        self.fn = fn

    def forward(self, x, *_, **__):
        return self.fn(x)


class _SpaceToDepth(torch.nn.Module):
    """pixel_unshuffle(x, 2) as a stride-2 convolution with 0/1 weights:
    exact, and in Core ML's iOS 15 opset (pixel_unshuffle is iOS 16+)."""

    def __init__(self, channels: int = 3):
        super().__init__()
        weight = torch.zeros(channels * 4, channels, 2, 2)
        for c in range(channels):
            for i in range(2):
                for j in range(2):
                    weight[c * 4 + i * 2 + j, c, i, j] = 1
        self.register_buffer("weight", weight)

    def forward(self, x, *_, **__):
        return F.conv2d(x, self.weight, stride=2)


class _ConvTranspose(torch.nn.Module):
    """A stride-2 ConvTranspose2d in 4-D ops the LiteRT GPU delegate takes."""

    def __init__(self, ct: torch.nn.ConvTranspose2d):
        super().__init__()
        if ct.stride != (2, 2) or ct.groups != 1 or ct.dilation != (1, 1) or ct.output_padding != (0, 0):
            raise ValueError("Unexpected ConvTranspose2d.")
        k, p = ct.kernel_size[0], ct.padding[0]
        cin, cout = ct.in_channels, ct.out_channels
        w = ct.weight.detach()  # [cin, cout, k, k]
        self.bias = None if ct.bias is None else torch.nn.Parameter(ct.bias.detach().clone())
        if k == 2 and p == 0:
            # Output phase (a, b) is a 1×1 conv with w[:, :, a, b];
            # pixel_shuffle reads channel c·4 + a·2 + b.
            self.phases = True
            self.weight = torch.nn.Parameter(w.permute(1, 2, 3, 0).reshape(cout * 4, cin, 1, 1).contiguous())
        else:
            # Zeros between pixels (a fixed 1×1 conv puts x in channel c·4,
            # pixel_shuffle spreads it), then a plain conv with the kernel
            # flipped and its channel axes swapped.
            self.phases = False
            self.pad = k - 1 - p
            if self.pad < 0:
                raise ValueError("Unexpected ConvTranspose2d padding.")
            spread = torch.zeros(cin * 4, cin, 1, 1)
            for c in range(cin):
                spread[c * 4, c] = 1
            self.register_buffer("spread", spread)
            self.weight = torch.nn.Parameter(w.flip(2, 3).transpose(0, 1).contiguous())

    def forward(self, x):
        if self.phases:
            y = F.pixel_shuffle(F.conv2d(x, self.weight), 2)
            return y if self.bias is None else y + self.bias.view(1, -1, 1, 1)
        # The last row and column of the spread are zeros past the input.
        z = F.pixel_shuffle(F.conv2d(x, self.spread), 2)[:, :, :-1, :-1]
        return F.conv2d(z, self.weight, self.bias, padding=self.pad)


def torch_module(model: onnx.ModelProto, x: np.ndarray) -> torch.nn.Module:
    """The fixed graph in PyTorch, every op one Core ML and the LiteRT GPU
    delegate accept: tensor-valued pads, reshapes, slices and the resize
    become fixed ones, the 6-D space-to-depth is _SpaceToDepth, CRD
    DepthToSpace is pixel_shuffle, the input Clip goes (inputs are already
    in [0, 1]) and ConvTranspose becomes _ConvTranspose."""
    from onnx2torch import convert
    from onnx2torch.node_converters.pad import (
        OnnxPadDynamic, _onnx_padding_to_torch, _torch_padding_to_mode_format)
    from onnx2torch.node_converters.reshape import OnnxReshape
    from onnx2torch.node_converters.slice import OnnxSlice

    net = convert(model).eval()

    def value(node):
        obj = net
        for part in node.target.split("."):
            obj = getattr(obj, part)
        return obj

    shapes = {}
    hooks = [
        m.register_forward_hook(lambda _m, _i, out, n=n: shapes.__setitem__(n, tuple(out.shape)))
        for n, m in net.named_modules()
        if isinstance(m, (OnnxReshape, OnnxSlice)) or type(m).__name__.startswith("OnnxResize")
    ]
    with torch.no_grad():
        net(torch.from_numpy(x))
    for h in hooks:
        h.remove()

    swaps = {
        "Clip": lambda x: x,
        "inv/Transpose": lambda x: x,
        "inv/Reshape_1": lambda x: x,
        "ps/DepthToSpace": lambda x: F.pixel_shuffle(x, 2),
    }
    for node in list(net.graph.nodes):
        if node.op != "call_module":
            continue
        mod = net.get_submodule(node.target)
        if node.target == "inv/Reshape":
            fixed = _SpaceToDepth()
        elif node.target in swaps:
            fixed = _Fixed(swaps[node.target])
        elif isinstance(mod, OnnxPadDynamic):
            pads = [int(v) for v in value(node.args[1]).tolist()]
            fill = float(value(node.args[2])) if len(node.args) > 2 and node.args[2] is not None else 0.0
            torch_pads = _torch_padding_to_mode_format(_onnx_padding_to_torch(pads), mod.mode)
            mode = mod.mode
            fixed = _Fixed(
                (lambda x, p=torch_pads, m=mode: F.pad(x, p, mode=m)) if mode != "constant"
                else (lambda x, p=torch_pads, v=fill: F.pad(x, p, value=v))
            )
        elif isinstance(mod, OnnxReshape):
            fixed = _Fixed(lambda x, s=shapes[node.target]: x.reshape(s))
        elif isinstance(mod, OnnxSlice):
            starts, ends = (value(a).tolist() for a in node.args[1:3])
            axes = value(node.args[3]).tolist() if len(node.args) > 3 else list(range(len(starts)))
            steps = value(node.args[4]).tolist() if len(node.args) > 4 else [1] * len(starts)
            index = [slice(None)] * 4
            for st, en, ax, sp in zip(starts, ends, axes, steps):
                index[ax] = slice(int(st), int(en) if abs(int(en)) < 2**31 else None, int(sp))
            fixed = _Fixed(lambda x, i=tuple(index): x[i])
        elif type(mod).__name__.startswith("OnnxResize"):
            # Nearest, asymmetric, floor: an integer nearest upsample.
            fixed = _Fixed(lambda x, s=shapes[node.target][2:]: F.interpolate(x, size=s, mode="nearest"))
        else:
            continue
        net.add_submodule(node.target, fixed)
        node.args = (node.args[0],)
        node.kwargs = {}
    for name, mod in list(net.named_modules()):
        if isinstance(mod, torch.nn.ConvTranspose2d):
            net.add_submodule(name, _ConvTranspose(mod))
    net.recompile()
    return net


def psnr(a: np.ndarray, b: np.ndarray) -> float:
    mse = float(np.mean((np.clip(a, 0, 1) - np.clip(b, 0, 1)) ** 2))
    return 99.0 if mse == 0 else 10 * np.log10(1 / mse)


def check(name: str, got: np.ndarray, ref: np.ndarray, minimum: float, report: dict):
    value = round(psnr(got, ref), 2)
    report[name] = value
    print(f"{name}: {value} dB (minimum {minimum})", flush=True)
    if value < minimum:
        raise SystemExit(f"{name} does not match ONNX Runtime: {value} dB < {minimum} dB")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("source", type=Path, help="2x_Fallin_soft_renarchi_fp32.onnx")
    parser.add_argument("--image", type=Path, default=ROOT / "tool/screenshots/photos/Cat.png",
                        help="real photo for the check (a 608×608 crop is used)")
    parser.add_argument("--fixtures", type=Path, default=ROOT / "test-data/upscale-fixtures")
    args = parser.parse_args()
    raw = args.source.read_bytes()
    if sha256(raw).hexdigest() != SOURCE_SHA256:
        raise SystemExit("The input does not match the published Fallin Soft model.")

    image = Image.open(args.image).convert("RGB")
    if min(image.size) < SIDE:
        raise SystemExit(f"The check image must be at least {SIDE} pixels on each side.")
    left, top = (image.width - SIDE) // 2, (image.height - SIDE) // 2
    tile_u8 = np.asarray(image.crop((left, top, left + SIDE, top + SIDE)), dtype=np.uint8)
    x = (tile_u8.astype(np.float32) / 255.0).transpose(2, 0, 1)[None].copy()

    session = ort.InferenceSession(raw, providers=["CPUExecutionProvider"])
    ref = session.run(None, {session.get_inputs()[0].name: x})[0]
    report = {"source_sha256": SOURCE_SHA256, "image": args.image.name, "side": SIDE}

    graph = static_graph(rewrite_crops(onnx.load_from_string(raw)))
    net = torch_module(graph, x)
    with torch.no_grad():
        check("pytorch", net(torch.from_numpy(x)).numpy(), ref, MIN_PSNR_FP32, report)

    import coremltools as ct

    traced = torch.jit.trace(net, torch.from_numpy(x))
    mlmodel = ct.convert(
        traced,
        convert_to="mlprogram",
        inputs=[ct.TensorType(name="input", shape=x.shape, dtype=np.float32)],
        outputs=[ct.TensorType(name="output", dtype=np.float32)],
        compute_precision=ct.precision.FLOAT16,
        minimum_deployment_target=ct.target.iOS15,
    )
    with tempfile.TemporaryDirectory() as temp:
        package = Path(temp) / "fallin_x2_608.mlpackage"
        mlmodel.save(str(package))
        for units in ("CPU_AND_NE", "CPU_AND_GPU"):
            y = ct.models.MLModel(str(package), compute_units=getattr(ct.ComputeUnit, units)).predict({"input": x})["output"]
            check(f"coreml_fp16_{units.lower()}", y, ref, MIN_PSNR_FP16, report)
        subprocess.run(["xcrun", "coremlcompiler", "compile", str(package), temp],
                       check=True, stdout=subprocess.DEVNULL)
        if IOS_OUT.exists():
            shutil.rmtree(IOS_OUT)
        IOS_OUT.parent.mkdir(parents=True, exist_ok=True)
        shutil.copytree(Path(temp) / "fallin_x2_608.mlmodelc", IOS_OUT)

    import litert_torch
    from ai_edge_litert.interpreter import Interpreter

    edge = litert_torch.convert(net, (torch.from_numpy(x),))
    ANDROID_OUT.parent.mkdir(parents=True, exist_ok=True)
    edge.export(str(ANDROID_OUT))
    interpreter = Interpreter(model_path=str(ANDROID_OUT))
    interpreter.allocate_tensors()
    interpreter.set_tensor(interpreter.get_input_details()[0]["index"], x)
    interpreter.invoke()
    y = interpreter.get_tensor(interpreter.get_output_details()[0]["index"])
    check("litert_cpu", y, ref, MIN_PSNR_FP32, report)

    args.fixtures.mkdir(parents=True, exist_ok=True)
    tile_u8.tofile(args.fixtures / "tile_608_rgb.bin")  # HWC, as Hayn sends it
    out_u8 = np.round(np.clip(ref[0].transpose(1, 2, 0), 0, 1) * 255).astype(np.uint8)
    out_u8.tofile(args.fixtures / "tile_608_onnxruntime_rgb.bin")
    report["ios_bytes"] = sum(f.stat().st_size for f in IOS_OUT.rglob("*") if f.is_file())
    report["android_bytes"] = ANDROID_OUT.stat().st_size
    (args.fixtures / "report.json").write_text(json.dumps(report, indent=2))
    print(json.dumps(report, indent=2))


if __name__ == "__main__":
    main()
