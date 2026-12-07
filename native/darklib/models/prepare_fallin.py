"""Convert the published Fallin Soft weights to the RTen graph DarkLib uses.

Run with onnx==1.23.2 and rten-convert==0.22.0.
"""

import argparse
from hashlib import sha256
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory

import numpy as np
import onnx
from onnx import TensorProto, helper, numpy_helper
from onnx.reference import ReferenceEvaluator

SOURCE_SHA256 = "487792c65406a6851a6bd48d5cbdcee75317fdc3e241f02fe7054936b9914d15"


def rewrite_crops(model):
    crop_nodes = [
        node for node in model.graph.node
        if node.op_type == "Pad" and node.name in {f"/Pad_{i}" for i in range(1, 6)}
    ]
    if len(crop_nodes) != 5:
        raise ValueError("Expected five crop-only Pad nodes.")
    outputs = [node.input[1] for node in crop_nodes]
    model.graph.value_info.extend(
        helper.make_tensor_value_info(name, TensorProto.INT64, [8])
        for name in outputs
    )
    # This subgraph has no image input. Evaluate the original constants.
    constants = onnx.utils.Extractor(model).extract_model([], outputs)
    for node, borders in zip(crop_nodes, ReferenceEvaluator(constants).run(None, {})):
        if not (borders <= 0).all():
            raise ValueError(f"{node.name} mixes positive padding with cropping.")
        leading, trailing = np.split(borders, 2)
        axes = np.flatnonzero((leading < 0) | (trailing < 0))
        starts = -leading[axes]
        ends = np.where(trailing[axes] < 0, trailing[axes], np.iinfo(np.int32).max)
        data = node.input[0]
        slice_inputs = []
        for label, value in zip(("starts", "ends", "axes"), (starts, ends, axes)):
            name = f"{node.name}/{label}"
            model.graph.initializer.append(
                numpy_helper.from_array(value.astype(np.int64), name)
            )
            slice_inputs.append(name)
        node.op_type = "Slice"
        del node.attribute[:]
        node.input[:] = [data, *slice_inputs]
    return onnx.utils.Extractor(model).extract_model(
        [value.name for value in model.graph.input],
        [value.name for value in model.graph.output],
    )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    if sha256(args.source.read_bytes()).hexdigest() != SOURCE_SHA256:
        raise ValueError("The input does not match the published Fallin Soft model.")
    converted = rewrite_crops(onnx.load(args.source))
    onnx.checker.check_model(converted)
    with TemporaryDirectory() as temp:
        path = Path(temp) / "fallin-soft-x2.onnx"
        onnx.save(converted, path)
        subprocess.run(["rten-convert", str(path)], check=True)
        args.output.write_bytes(path.with_suffix(".rten").read_bytes())


if __name__ == "__main__":
    main()
