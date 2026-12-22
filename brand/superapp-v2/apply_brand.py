#!/usr/bin/env python3
"""Apply the SuperApp v2 brand pack (concept F) to the app resources.

Source art (generated with Eden AI):
  brand/superapp-v2/final/superapp-icon-v2-1024.png        dark plate icon
  brand/superapp-v2/final/superapp-icon-v2-light-1024.png  light plate icon

Run from the repo root:
  /workspace/.venv/bin/python brand/superapp-v2/apply_brand.py

Writes
  brand/superapp-v2/mark.png                       isolated mark (RGBA)
  brand/superapp-v2/apply_preview.png              contact sheet of the result
  android/app/src/main/res/mipmap-<dpi>/ic_launcher.png          48 dp legacy icon
  android/app/src/main/res/drawable-<dpi>/ic_launcher_foreground.png  108 dp adaptive foreground
  android/app/src/main/res/drawable-<dpi>/ic_launcher_monochrome.png  108 dp themed icon layer
  android/app/src/main/res/drawable-<dpi>/android12splash.png    288 dp splash, light (ink mark)
  android/app/src/main/res/drawable-night-<dpi>/android12splash.png 288 dp splash, dark (gradient mark)
  assets/app_icon*.png, assets/icon_mac.png       Flutter / iOS / macOS / Windows sources
  ios/Runner/Assets.xcassets/AppIcon.appiconset/*.png
  macos/Runner/Assets.xcassets/AppIcon.appiconset/*.png
  web/icons/*.png, web/favicon.png
  windows/runner/resources/app_icon.ico
"""
import os
import numpy as np
from PIL import Image, ImageFilter

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, "..", ".."))
RES = os.path.join(ROOT, "android", "app", "src", "main", "res")
FINAL = os.path.join(HERE, "final")

DARK_SRC = os.path.join(FINAL, "superapp-icon-v2-1024.png")
LIGHT_SRC = os.path.join(FINAL, "superapp-icon-v2-light-1024.png")

NAVY = (11, 19, 31)          # #0B131F brand ink (brand token)
PLATE_DARK = (3, 15, 36)     # #030F24 plate color of the dark render
PLATE_LIGHT = (243, 246, 250)  # #F3F6FA plate color of the light render
PAPER = (242, 246, 251)      # #F2F6FB
INK_TEAL = (14, 140, 124)    # #0E8C7C light-theme splash ribbon
INK_AZURE = (46, 123, 196)   # #2E7BC4 light-theme splash dot

DENSITY = {"mdpi": 1.0, "hdpi": 1.5, "xhdpi": 2.0, "xxhdpi": 3.0, "xxxhdpi": 4.0}

# Fraction of canvas allowed for the mark diagonal (safe zones).
FG_DIAG = 0.66     # adaptive icon 66-72 dp safe circle inside 108 dp
MASKABLE_DIAG = 0.78  # web maskable 80 % safe circle
ICON_FULL = 1.0

WRITTEN = []


def save(im, path):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    im.save(path)
    WRITTEN.append(path)


def resize_rgba(im, size):
    """Lanczos resize with premultiplied alpha. size is an int or (w, h)."""
    wh = (size, size) if isinstance(size, int) else size
    if im.size == wh:
        return im.copy()
    a = np.array(im.convert("RGBA")).astype(np.float32)
    a[..., :3] *= a[..., 3:4] / 255.0
    pre = Image.fromarray(np.clip(a, 0, 255).astype(np.uint8), "RGBA")
    out = np.array(pre.resize(wh, Image.LANCZOS)).astype(np.float32)
    al = np.clip(out[..., 3:4], 1e-3, 255)
    out[..., :3] = np.clip(out[..., :3] * 255.0 / al, 0, 255)
    return Image.fromarray(out.astype(np.uint8), "RGBA")


def extract_mark(icon_path):
    """Cut the ribbon + hub dot out of the dark plate (alpha key on luminance)."""
    src = Image.open(icon_path).convert("RGBA")
    rgb = np.array(src.convert("RGB")).astype(np.float32)
    plate_alpha = np.array(src)[..., 3]
    # erode the plate mask so the white outer corners cannot leak in
    plate = Image.fromarray((plate_alpha > 250).astype(np.uint8) * 255, "L")
    plate = plate.filter(ImageFilter.MinFilter(25))
    inside = np.array(plate) > 250
    bg = np.array([3, 15, 36], dtype=np.float32)
    L = rgb.max(2)
    alpha = np.clip((L - 38.0) / (150.0 - 38.0), 0.0, 1.0)
    alpha *= inside
    alpha[alpha < 0.02] = 0.0
    af = np.clip(alpha, 1e-3, 1.0)[..., None]
    fg = np.clip((rgb - (1.0 - af) * bg) / af, 0, 255)
    rgba = np.dstack([fg, alpha * 255.0]).astype(np.uint8)
    full = Image.fromarray(rgba, "RGBA")
    ys, xs = np.where(rgba[..., 3] > 20)
    pad = 2
    box = (max(xs.min() - pad, 0), max(ys.min() - pad, 0),
           min(xs.max() + 1 + pad, 1024), min(ys.max() + 1 + pad, 1024))
    return full.crop(box)


def ink_mark(mark):
    """Flat two-tone ink version of the mark (light backgrounds)."""
    a = np.array(mark).astype(np.float32)
    rgb = a[..., :3]
    dot = rgb.min(2) > 150  # the pale hub dot
    out = rgb.copy()
    out[~dot] = INK_TEAL
    out[dot] = INK_AZURE
    a[..., :3] = out
    return Image.fromarray(a.astype(np.uint8), "RGBA")


def resize_mark(mark, scale):
    w, h = mark.size
    nw, nh = max(1, round(w * scale)), max(1, round(h * scale))
    return resize_rgba(mark, (nw, nh))


def place_mark_canvas(canvas_px, mark, diag_frac):
    diag = float(np.hypot(*mark.size))
    scale = diag_frac * canvas_px / diag
    m = resize_mark(mark, scale)
    canvas = Image.new("RGBA", (canvas_px, canvas_px), (0, 0, 0, 0))
    canvas.alpha_composite(m, ((canvas_px - m.width) // 2, (canvas_px - m.height) // 2))
    return canvas


def silhouette(canvas_rgba, color=(255, 255, 255)):
    a = np.array(canvas_rgba).astype(np.uint8)
    out = np.zeros_like(a)
    out[..., 0], out[..., 1], out[..., 2] = color
    out[..., 3] = a[..., 3]
    return Image.fromarray(out, "RGBA")


def full_bleed(icon_rgba, bg):
    base = Image.new("RGBA", icon_rgba.size, bg + (255,))
    base.alpha_composite(icon_rgba)
    return base.convert("RGB")


def main():
    dark = Image.open(DARK_SRC).convert("RGBA")
    light = Image.open(LIGHT_SRC).convert("RGBA")
    assert dark.size == (1024, 1024) and light.size == (1024, 1024)

    mark = extract_mark(DARK_SRC)
    save(mark, os.path.join(HERE, "mark.png"))
    ink = ink_mark(mark)

    # ---------- Android launcher + adaptive layers ----------
    for dpi, sc in DENSITY.items():
        px = int(48 * sc)
        save(resize_rgba(dark, px), os.path.join(RES, f"mipmap-{dpi}", "ic_launcher.png"))

        p108 = int(108 * sc)
        fg = place_mark_canvas(p108, mark, FG_DIAG)
        save(fg, os.path.join(RES, f"drawable-{dpi}", "ic_launcher_foreground.png"))
        save(silhouette(fg), os.path.join(RES, f"drawable-{dpi}", "ic_launcher_monochrome.png"))

        p288 = int(288 * sc)
        save(place_mark_canvas(p288, ink, FG_DIAG),
             os.path.join(RES, f"drawable-{dpi}", "android12splash.png"))
        save(place_mark_canvas(p288, mark, FG_DIAG),
             os.path.join(RES, f"drawable-night-{dpi}", "android12splash.png"))

    # ---------- Flutter / platform sources ----------
    full_dark = full_bleed(dark, PLATE_DARK)
    full_light = full_bleed(light, PLATE_LIGHT)
    assets = os.path.join(ROOT, "assets")
    save(full_dark.resize((1024, 1024), Image.LANCZOS), os.path.join(assets, "app_icon.png"))
    save(full_light.resize((1024, 1024), Image.LANCZOS), os.path.join(assets, "app_icon_2.png"))
    save(full_dark.resize((1024, 1024), Image.LANCZOS), os.path.join(assets, "app_icon_dark.png"))
    save(place_mark_canvas(1024, mark, FG_DIAG), os.path.join(assets, "app_icon_fg.png"))
    save(dark.resize((1024, 1024), Image.LANCZOS), os.path.join(assets, "app_icon_macos2.png"))
    save(dark.resize((1024, 1024), Image.LANCZOS), os.path.join(assets, "app_icon_macos.png"))
    save(resize_rgba(dark, 180), os.path.join(assets, "icon_mac.png"))

    # ---------- iOS AppIcon set ----------
    ios_dir = os.path.join(ROOT, "ios", "Runner", "Assets.xcassets", "AppIcon.appiconset")
    for fn in sorted(os.listdir(ios_dir)):
        if not fn.endswith(".png"):
            continue
        base = fn[len("Icon-App-"):-len(".png")]
        is_dark = base.startswith("Dark-")
        if is_dark:
            base = base[len("Dark-"):]
        dim = base.split("@")[0]
        w, h = dim.split("x")
        if w != h:
            continue
        px = round(float(w) * int(base.split("@")[1][0]))
        src = full_dark if is_dark else full_light
        save(src.resize((px, px), Image.LANCZOS), os.path.join(ios_dir, fn))

    # ---------- macOS AppIcon set ----------
    mac_dir = os.path.join(ROOT, "macos", "Runner", "Assets.xcassets", "AppIcon.appiconset")
    for fn in sorted(os.listdir(mac_dir)):
        if not fn.endswith(".png"):
            continue
        px = int(fn[len("app_icon_"):-len(".png")])
        save(resize_rgba(dark, px), os.path.join(mac_dir, fn))

    # ---------- Web ----------
    web = os.path.join(ROOT, "web")
    icon512 = full_dark.resize((512, 512), Image.LANCZOS)
    save(icon512, os.path.join(web, "icons", "Icon-512.png"))
    save(icon512.resize((192, 192), Image.LANCZOS), os.path.join(web, "icons", "Icon-192.png"))
    mask512 = Image.new("RGBA", (512, 512), PLATE_DARK + (255,))
    mask512.alpha_composite(place_mark_canvas(512, mark, MASKABLE_DIAG))
    save(mask512.convert("RGB"), os.path.join(web, "icons", "Icon-maskable-512.png"))
    save(mask512.convert("RGB").resize((192, 192), Image.LANCZOS),
         os.path.join(web, "icons", "Icon-maskable-192.png"))
    save(icon512.resize((16, 16), Image.LANCZOS), os.path.join(web, "favicon.png"))

    # ---------- Windows ICO ----------
    ico_base = resize_rgba(dark, 256)
    ico_path = os.path.join(ROOT, "windows", "runner", "resources", "app_icon.ico")
    ico_base.save(ico_path, format="ICO",
                  sizes=[(16, 16), (24, 24), (32, 32), (48, 48), (64, 64), (128, 128), (256, 256)])
    WRITTEN.append(ico_path)

    # ---------- Adaptive background colour ----------
    colors = os.path.join(RES, "values", "colors.xml")
    body = open(colors).read()
    import re
    new = re.sub(r'(<color name="ic_launcher_background">)[^<]*(</color>)',
                 r"\g<1>#030F24\g<2>", body)
    if new != body:
        open(colors, "w").write(new)
        WRITTEN.append(colors)

    # ---------- Preview sheet ----------
    prev = Image.new("RGB", (1160, 400), (5, 8, 14))
    prev.paste(resize_rgba(dark, 240), (30, 80), resize_rgba(dark, 240))
    prev.paste(resize_rgba(full_light, 240), (300, 80))
    p_fg = Image.new("RGB", (240, 240), PLATE_DARK)
    p_fg.paste(resize_rgba(place_mark_canvas(240, mark, FG_DIAG), 240), (0, 0),
               resize_rgba(place_mark_canvas(240, mark, FG_DIAG), 240))
    prev.paste(p_fg, (570, 80))
    p_ink = Image.new("RGB", (240, 240), PAPER)
    inkr = resize_rgba(place_mark_canvas(240, ink, FG_DIAG), 240)
    p_ink.paste(inkr, (0, 0), inkr)
    prev.paste(p_ink, (840, 80))
    save(prev, os.path.join(HERE, "apply_preview.png"))

    print(f"wrote {len(WRITTEN)} files")
    for p in WRITTEN:
        print("  ", os.path.relpath(p, ROOT))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
