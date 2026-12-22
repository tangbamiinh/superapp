#!/usr/bin/env python3
"""Build the SuperApp v2 launcher icons and lockup from the chosen Eden AI render.

Reads the raw render in candidates/ and writes final/superapp-icon-v2-*.png,
final/superapp-icon-v2-light-1024.png and final/superapp-lockup-v2.png.
Run before apply_brand.py.
"""
import os
import numpy as np
from PIL import Image, ImageDraw, ImageFont, ImageFilter

HERE = os.path.dirname(os.path.abspath(__file__))
CAND = os.path.join(HERE, "candidates")
OUT = os.path.join(HERE, "final")
FONT = "/workspace/andrewframes/assets/fonts/InterDisplay-Bold.ttf"

DARK = os.path.join(CAND, "f2-ribbon-refined.png")
LIGHT = os.path.join(CAND, "f2-light.png")
PLATE_DARK = (3, 15, 36)
PLATE_LIGHT = (243, 246, 250)


def rounded_mask(size, radius, ss=4):
    w, h = size
    big = Image.new("L", (w * ss, h * ss), 0)
    ImageDraw.Draw(big).rounded_rectangle((0, 0, w * ss - 1, h * ss - 1), radius=radius * ss, fill=255)
    return big.resize((w, h), Image.LANCZOS)


def make_icon(path, radius, plate_color, erode=3):
    """Cut the plate out with a clean rounded edge (no white fringe from the raw render)."""
    art = np.array(Image.open(path).convert("RGB"))
    alpha = rounded_mask((art.shape[1], art.shape[0]), radius)
    solid = (np.array(rounded_mask((art.shape[1], art.shape[0]), radius)) > 250).astype(np.uint8) * 255
    inner = np.array(Image.fromarray(solid, "L").filter(ImageFilter.MinFilter(2 * erode + 1))) > 250
    art = art.copy()
    art[~inner] = plate_color
    out = Image.fromarray(art, "RGB")
    out.putalpha(alpha)
    return out


def main():
    os.makedirs(OUT, exist_ok=True)
    dark = make_icon(DARK, 150, PLATE_DARK)
    light = make_icon(LIGHT, 151, PLATE_LIGHT)

    for s in (1024, 512, 192, 144, 96, 72, 48):
        dark.resize((s, s), Image.LANCZOS).save(os.path.join(OUT, f"superapp-icon-v2-{s}.png"))
    light.resize((1024, 1024), Image.LANCZOS).save(os.path.join(OUT, "superapp-icon-v2-light-1024.png"))

    # Horizontal lockup 960x360 on dark plate
    SW, SH = 960, 360
    bg = Image.new("RGB", (SW, SH), (5, 8, 14))
    mark = dark.resize((248, 248), Image.LANCZOS)
    bg.paste(mark, (72, (SH - 248) // 2), mark)
    d = ImageDraw.Draw(bg)
    text = "SuperApp"
    tx = 72 + 248 + 44
    avail = SW - tx - 56
    size = 132
    while size > 40:
        font = ImageFont.truetype(FONT, size)
        bbox = d.textbbox((0, 0), text, font=font)
        if bbox[2] - bbox[0] <= avail:
            break
        size -= 2
    th = bbox[3] - bbox[1]
    d.text((tx, (SH - th) // 2 - bbox[1]), text, font=font, fill=(242, 246, 251))
    bg.save(os.path.join(OUT, "superapp-lockup-v2.png"))

    print("built final icons in", OUT)


if __name__ == "__main__":
    raise SystemExit(main())
