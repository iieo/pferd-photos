#!/usr/bin/env -S uv run --script
# /// script
# dependencies = ["pillow==12.3.0"]
# ///
"""Puts screenshots into a plain phone frame for the README.

    scripts/readme-pictures.py <folder with the pictures of ReadmePictures.swift>
"""
import pathlib
import sys

from PIL import Image, ImageDraw

NAMES = ["photos", "photos-dark", "memories", "edit", "share", "search", "map", "menu"]
target = pathlib.Path(__file__).parent.parent / "docs/screenshots"
WIDTH, BORDER, EDGE, SCALE = 560, 14, 2, 3


def rounded(size, radius):
    mask = Image.new("L", (size[0] * SCALE, size[1] * SCALE), 0)
    ImageDraw.Draw(mask).rounded_rectangle((0, 0, mask.width - 1, mask.height - 1), radius * SCALE, fill=255)
    return mask.resize(size, Image.LANCZOS)


for name in NAMES:
    shot = Image.open(pathlib.Path(sys.argv[1]) / f"{name}.png").convert("RGB")
    shot = shot.resize((WIDTH, round(shot.height * WIDTH / shot.width)), Image.LANCZOS)
    size = (WIDTH + 2 * (BORDER + EDGE), shot.height + 2 * (BORDER + EDGE))
    phone = Image.new("RGBA", size, (0, 0, 0, 0))
    # A light rim, so the phone also stands out on the dark page of GitHub.
    phone.paste((128, 132, 140), (0, 0), rounded(size, 86))
    inner = (size[0] - 2 * EDGE, size[1] - 2 * EDGE)
    phone.paste((12, 13, 15), (EDGE, EDGE), rounded(inner, 84))
    phone.paste(shot, (BORDER + EDGE, BORDER + EDGE), rounded(shot.size, 70))
    island = Image.new("RGB", (158, 46), (0, 0, 0))
    phone.paste(island, ((size[0] - 158) // 2, BORDER + EDGE + 18), rounded(island.size, 23))
    phone.save(target / f"{name}.webp", quality=88, method=6)
