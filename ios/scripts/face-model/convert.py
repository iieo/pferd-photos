"""Turns the face model from ONNX into Core ML. Core ML cannot read ONNX, so the few layers are put together in PyTorch first.

    convert.py <model.onnx> <FaceModel.mlpackage>
"""
import sys

import coremltools as ct
import numpy as np
import onnx
import torch
from onnx import numpy_helper
from PIL import Image
from torch.nn import functional as F

SIDE = 112


class Network(torch.nn.Module):
    def __init__(self, path):
        super().__init__()
        graph = onnx.load(path).graph
        self.fixed = {part.name: torch.from_numpy(numpy_helper.to_array(part).copy()) for part in graph.initializer}
        self.steps = [
            (node.op_type, list(node.input), node.output[0], {part.name: onnx.helper.get_attribute_value(part) for part in node.attribute})
            for node in graph.node
        ]
        self.first = next(part.name for part in graph.input if part.name not in self.fixed)
        self.last = graph.output[0].name

    def forward(self, picture):
        known = {**self.fixed, self.first: picture}
        for kind, inputs, output, options in self.steps:
            x, *rest = (known[name] for name in inputs)
            match kind:
                case "Conv":
                    pads = options.get("pads", [0, 0, 0, 0])
                    assert pads[:2] == pads[2:]
                    bias = rest[1] if len(rest) > 1 else None
                    x = F.conv2d(x, rest[0], bias, options.get("strides", 1), pads[:2], options.get("dilations", 1), options.get("group", 1))
                case "BatchNormalization":
                    scale, shift, mean, variance = rest
                    x = F.batch_norm(x, mean, variance, scale, shift, False, 0.1, options.get("epsilon", 1e-5))
                case "PRelu":
                    x = F.prelu(x, rest[0].flatten())
                case "Sub":
                    x = x - float(rest[0])
                case "Mul":
                    x = x * float(rest[0])
                case "Flatten":
                    x = torch.flatten(x, 1)
                case "Gemm":
                    assert options.get("transB") == 1
                    x = F.linear(x, *rest)
                case "Dropout":
                    pass
                case _:
                    raise SystemExit(f"Unknown layer {kind}")
            known[output] = x
        result = known[self.last]
        return result / torch.linalg.vector_norm(result, dim=1, keepdim=True)


def main(source, target):
    network = Network(source).eval()
    with torch.no_grad():
        traced = torch.jit.trace(network, torch.rand(1, 3, SIDE, SIDE) * 255)
        model = ct.convert(
            traced,
            convert_to="mlprogram",
            inputs=[ct.ImageType(name="face", shape=(1, 3, SIDE, SIDE), color_layout=ct.colorlayout.RGB)],
            outputs=[ct.TensorType(name="print", dtype=np.float32)],
            minimum_deployment_target=ct.target.iOS18,
            compute_precision=ct.precision.FLOAT16,
        )
        pixels = np.random.default_rng(1).integers(0, 256, (SIDE, SIDE, 3), dtype=np.uint8)
        expected = network(torch.from_numpy(pixels).permute(2, 0, 1)[None].float()).numpy().ravel()
    model.save(target)
    got = model.predict({"face": Image.fromarray(pixels)})["print"].ravel()
    likeness = float(expected @ got / np.linalg.norm(got))
    if likeness < 0.999:
        raise SystemExit(f"The converted model answers differently ({likeness})")
    print(f"Converted, likeness to the original {likeness:.6f}")


main(*sys.argv[1:])
