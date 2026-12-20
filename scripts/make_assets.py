"""Génère le catalogue d'assets de Nexus Vision (icône 1024 px, couleurs).

Usage : python scripts/make_assets.py
Dépendance : Pillow.
"""
import json
import math
import os

from PIL import Image, ImageDraw, ImageFilter

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CAT = os.path.join(ROOT, "NexusVision", "Resources", "Assets.xcassets")
CYAN = (92, 225, 255)


def write_json(path, data):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as f:
        json.dump(data, f, indent=2)


def color_set(name, r, g, b, a=1.0):
    write_json(
        os.path.join(CAT, f"{name}.colorset", "Contents.json"),
        {
            "colors": [
                {
                    "idiom": "universal",
                    "color": {
                        "color-space": "srgb",
                        "components": {
                            "red": f"{r / 255:.3f}",
                            "green": f"{g / 255:.3f}",
                            "blue": f"{b / 255:.3f}",
                            "alpha": f"{a:.3f}",
                        },
                    },
                }
            ],
            "info": {"author": "xcode", "version": 1},
        },
    )


def icon():
    s = 1024
    img = Image.new("RGB", (s, s), (6, 10, 18))
    # Dégradé radial sombre
    grad = Image.new("L", (s, s), 0)
    gd = ImageDraw.Draw(grad)
    for r in range(s // 2, 0, -4):
        v = int(70 * (1 - r / (s / 2)) ** 1.6)
        gd.ellipse([s / 2 - r, s / 2 - r, s / 2 + r, s / 2 + r], fill=v)
    tint = Image.new("RGB", (s, s), (20, 70, 95))
    img = Image.composite(tint, img, grad)

    glow = Image.new("RGBA", (s, s), (0, 0, 0, 0))
    g = ImageDraw.Draw(glow)
    c = s / 2
    # Anneaux segmentés (motif original de « lentille »)
    for radius, width, segs, gap in [(370, 14, 6, 14), (300, 8, 24, 5), (225, 22, 3, 40)]:
        step = 360 / segs
        for i in range(segs):
            start = i * step + gap / 2 - 90
            g.arc([c - radius, c - radius, c + radius, c + radius], start, start + step - gap, fill=CYAN + (255,), width=width)
    # Crochets de visée
    L, o, w = 120, 150, 16
    for sx in (-1, 1):
        for sy in (-1, 1):
            x0, y0 = c + sx * o, c + sy * o
            g.line([(x0, y0), (x0 - sx * L * 0.55, y0)], fill=CYAN + (230,), width=w)
            g.line([(x0, y0), (x0, y0 - sy * L * 0.55)], fill=CYAN + (230,), width=w)
    # Point central (pupille)
    g.ellipse([c - 46, c - 46, c + 46, c + 46], fill=(235, 252, 255, 255))
    blurred = glow.filter(ImageFilter.GaussianBlur(18))
    img = Image.alpha_composite(img.convert("RGBA"), blurred)
    img = Image.alpha_composite(img, glow)
    out = os.path.join(CAT, "AppIcon.appiconset")
    os.makedirs(out, exist_ok=True)
    img.convert("RGB").save(os.path.join(out, "AppIcon-1024.png"))
    write_json(
        os.path.join(out, "Contents.json"),
        {
            "images": [
                {"filename": "AppIcon-1024.png", "idiom": "universal", "platform": "ios", "size": "1024x1024"}
            ],
            "info": {"author": "xcode", "version": 1},
        },
    )


if __name__ == "__main__":
    write_json(os.path.join(CAT, "Contents.json"), {"info": {"author": "xcode", "version": 1}})
    color_set("AccentColor", *CYAN)
    color_set("LaunchBackground", 6, 10, 18)
    icon()
    print("Assets générés dans", CAT)
