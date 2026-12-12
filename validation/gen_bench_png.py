#!/usr/bin/env python3
"""Generates a realistic benchmark corpus: a photo-like 4000x3000 image
(gradients + structured noise + repeated text-like patches) as 8-bit PNG,
16-bit PNG and PNM for the before/after comparison."""

import os
import random
import math

from PIL import Image, ImageDraw

WORK = "/tmp/pngbench"
os.makedirs(WORK, exist_ok=True)
W, H = 4000, 3000


def value(x, y):
    """Photo-like content: low-frequency gradients, mid-frequency
    structure, high-frequency noise."""
    v = (
        110
        + 60 * math.sin(x / 631.0) * math.cos(y / 499.0)
        + 40 * math.sin((x + y) / 211.0)
        + 18 * math.sin(x / 31.0) * math.sin(y / 27.0)
    )
    # a few sharp edges
    if (x // 500 + y // 500) % 3 == 0:
        v += 45
    return v


random.seed(42)


def build_text_layer(draw, xs, ys):
    draw.rectangle([xs, ys, xs + 420, ys + 120], fill=(240, 240, 240))
    draw.text((xs + 24, ys + 28), "JPEG XL benchmark corpus 0123456789", fill=(10, 10, 10))
    draw.text((xs + 24, ys + 64), "The quick brown fox jumps over the lazy dog!", fill=(10, 10, 10))
    draw.text((xs + 24, ys + 92), "patch patch patch patch patch patch patch", fill=(10, 10, 10))


def main():
    im8 = Image.new("RGB", (W, H))
    px8 = im8.load()
    noise = [random.randint(-7, 7) for _ in range(256)]
    for y in range(H):
        for x in range(W):
            n = noise[(x * 7 + y * 13) & 255]
            base = value(x, y)
            g = base * 0.8 + 30 * math.sin(y / 173.0)
            b = base * 0.6 + 25 * math.cos(x / 97.0)
            px8[x, y] = (
                max(0, min(255, int(base + n))),
                max(0, min(255, int(g + n))),
                max(0, min(255, int(b - n // 2))),
            )
    # repeated text-like patches (exercises the reference-patch search)
    draw = ImageDraw.Draw(im8)
    for ys in range(400, H - 300, 600):
        for xs in range(300, W - 500, 900):
            build_text_layer(draw, xs, ys)
    im8.save(os.path.join(WORK, "bench_rgb8.png"), optimize=False)
    print("wrote bench_rgb8.png")

    im16 = None
    # PIL cannot write 16-bit RGB; a P6 PNM with maxval 65535 carries the
    # 16-bit samples exactly (the jxltool PNM path reads big-endian).
    with open(os.path.join(WORK, "bench_rgb16.pnm"), "wb") as f:
        f.write(f"P6\n{W} {H}\n65535\n".encode())
        for y in range(H):
            row = bytearray()
            for x in range(W):
                r, g, b = px8[x, y]
                for v8 in (r, g, b):
                    v16 = v8 * 257
                    row.append(v16 >> 8)
                    row.append(v16 & 0xFF)
            f.write(bytes(row))
    print("wrote bench_rgb16.pnm")

    # 8-bit PNM for the PNM-path comparison.
    im8.save(os.path.join(WORK, "bench_rgb8.pnm"))
    print("wrote bench_rgb8.pnm")


if __name__ == "__main__":
    main()
