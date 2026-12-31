"""Turns SigLIP 2 into two Core ML models, one for pictures and one for text, and makes them small enough for a phone.

    convert.py <folder with model.safetensors, config.json and tokenizer.json> <words.txt> <target folder>

Only the pieces in words.txt keep their numbers, everyday German and English need no more of the 256000.
"""
import json
import sys
from pathlib import Path

import coremltools as ct
import coremltools.optimize.coreml as smaller
import numpy as np
import torch
from PIL import Image
from transformers import SiglipConfig, SiglipModel

LENGTH, SIDE = 64, 224


class Pictures(torch.nn.Module):
    def __init__(self, model):
        super().__init__()
        self.model = model.vision_model

    def forward(self, picture):
        return torch.nn.functional.normalize(self.model(pixel_values=picture).pooler_output, dim=-1)


class Texts(torch.nn.Module):
    def __init__(self, model):
        super().__init__()
        self.model = model.text_model

    def forward(self, text):
        return torch.nn.functional.normalize(self.model(input_ids=text).pooler_output, dim=-1)


def shrink(model, bits, special=None):
    def config(bits):
        return smaller.OpPalettizerConfig(nbits=bits, mode="kmeans", granularity="per_grouped_channel", group_size=16) if bits < 16 else None

    names = {name: config(special[1]) for name in smaller.get_weights_metadata(model) if special and special[0] in name}
    return smaller.palettize_weights(model, smaller.OptimizationConfig(global_config=config(bits), op_name_configs=names))


def convert(network, example, inputs):
    with torch.no_grad():
        traced = torch.jit.trace(network, example)
    return ct.convert(
        traced, convert_to="mlprogram", inputs=inputs, outputs=[ct.TensorType(name="meaning", dtype=np.float32)],
        minimum_deployment_target=ct.target.iOS18, compute_precision=ct.precision.FLOAT16,
    )


def load(source, words):
    model = SiglipModel.from_pretrained(source, config=SiglipConfig.from_pretrained(source), attn_implementation="eager", torch_dtype=torch.float32).eval()
    places = json.loads((source / "tokenizer.json").read_text())["model"]["vocab"]
    kept = [places.get(word, places["<unk>"]) for word in words.read_text().split("\n")[:-1]]
    # Only whole groups of 16 can be made smaller.
    kept += [places["<unk>"]] * (-len(kept) % 16)
    table = model.text_model.embeddings.token_embedding
    table.weight = torch.nn.Parameter(table.weight[kept].clone(), requires_grad=False)
    table.num_embeddings = len(kept)
    return model


def likeness(one, other):
    one, other = one.ravel(), other.ravel()
    return float(one @ other / np.linalg.norm(one) / np.linalg.norm(other))


def main(source, words, target):
    source, target = Path(source), Path(target)
    model = load(source, Path(words))
    pictures, texts = Pictures(model).eval(), Texts(model).eval()

    text = torch.zeros(1, LENGTH, dtype=torch.int32)
    text[0, :4] = torch.tensor([5000, 6000, 7000, 1])
    small = shrink(convert(texts, text, [ct.TensorType(name="text", shape=(1, LENGTH), dtype=np.int32)]), TEXT_BITS, ("token_embedding", WORD_BITS))
    small.save(target / "MeaningTexts.mlpackage")
    same = likeness(small.predict({"text": text.numpy()})["meaning"], texts(text).detach().numpy())
    print(f"Text, likeness to the original {same:.4f}")

    pixels = (np.indices((SIDE, SIDE)).sum(0)[..., None] * np.array([1, 2, 3]) % 256).astype(np.uint8)
    example = torch.from_numpy(pixels).permute(2, 0, 1)[None].float() / 127.5 - 1
    small = shrink(convert(pictures, example, [ct.ImageType(name="picture", shape=(1, 3, SIDE, SIDE), scale=1 / 127.5, bias=[-1, -1, -1], color_layout=ct.colorlayout.RGB)]), PICTURE_BITS)
    small.save(target / "MeaningPictures.mlpackage")
    other = likeness(small.predict({"picture": Image.fromarray(pixels)})["meaning"], pictures(example).detach().numpy())
    print(f"Pictures, likeness to the original {other:.4f}")
    if min(same, other) < 0.9:
        raise SystemExit("The converted models answer differently")


PICTURE_BITS, TEXT_BITS, WORD_BITS = 6, 6, 4
if __name__ == "__main__":
    main(*sys.argv[1:])
