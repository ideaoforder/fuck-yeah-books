#!/usr/bin/env python3
"""Regenerate every app icon from public/favicon.svg.

    pip install cairosvg pillow   # (brew install cairo on macOS)
    python3 script/icons.py

Writes to public/:
  favicon.ico            16/32/48, transparent (legacy browsers, /favicon.ico)
  apple-touch-icon.png   180, opaque, padded (iOS/iPadOS home screen; iOS rounds the corners)
  icon-192.png           192, transparent  (web manifest)
  icon-512.png           512, transparent  (web manifest)
  icon-maskable-512.png  512, opaque, art inside the maskable safe zone (Android adaptive icons)
"""
import io
import re
from pathlib import Path

import cairosvg
from PIL import Image

PUBLIC = Path(__file__).resolve().parent.parent / "public"
BG = "#faf8f4"  # the app's light background
SRC = (PUBLIC / "favicon.svg").read_text()
INNER = re.search(r"<svg[^>]*>(.*)</svg>", SRC, re.S).group(1)
INNER = re.sub(r"<title>.*?</title>", "", INNER, flags=re.S)


def compose(pad=0.0, bg=None):
    """The 32x32 artwork shrunk by `pad` units per side, optionally on a background."""
    scale = (32 - 2 * pad) / 32
    rect = f'<rect width="32" height="32" fill="{bg}"/>' if bg else ""
    return (f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 32 32">{rect}'
            f'<g transform="translate({pad} {pad}) scale({scale})">{INNER}</g></svg>')


def render(svg, size):
    png = cairosvg.svg2png(bytestring=svg.encode(), output_width=size, output_height=size)
    return Image.open(io.BytesIO(png)).convert("RGBA")


def main():
    plain = compose()

    # Each ICO size rendered natively rather than downscaled from one image.
    ico = [render(plain, s) for s in (16, 32, 48)]
    ico[-1].save(PUBLIC / "favicon.ico", format="ICO", sizes=[(16, 16), (32, 32), (48, 48)],
                 append_images=ico[:-1])

    render(compose(pad=3, bg=BG), 180).convert("RGB").save(PUBLIC / "apple-touch-icon.png")
    render(plain, 192).save(PUBLIC / "icon-192.png")
    render(plain, 512).save(PUBLIC / "icon-512.png")
    # Maskable safe zone is a circle of radius 40%: a square fits in it at
    # ~56.6% of the edge, i.e. ~7 of 32 units of padding per side.
    render(compose(pad=7, bg=BG), 512).convert("RGB").save(PUBLIC / "icon-maskable-512.png")

    for f in ("favicon.ico", "apple-touch-icon.png", "icon-192.png", "icon-512.png", "icon-maskable-512.png"):
        print(f"{f:24} {(PUBLIC / f).stat().st_size:>7} bytes")


if __name__ == "__main__":
    main()
