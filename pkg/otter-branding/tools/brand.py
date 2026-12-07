#!/usr/bin/env python3
"""Render the Otter brand assets: the mark and the wordmark, SVG and PNG.

The mark is three horizontal rounded strokes (100 / 78 / 56 percent width) in
copper on transparent: a raft. The wordmark is lowercase `otter` in Inter
SemiBold, -2% tracking, converted to outlines so no viewer needs the font.

Run from the package root:
    python3 tools/brand.py            # writes files/brand/**.svg
    python3 tools/brand.py --png      # also renders the PNG sizes Plasma wants

The SVG files are the source of truth; the PNGs are checked in so a machine
without an SVG renderer still gets a splash and a launcher icon.
"""
import argparse
import os
import shutil
import subprocess
import sys

COPPER = "#C98A5E"
INK = "#E9ECEE"

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
BRAND = os.path.join(ROOT, "files", "brand")


def mark_svg(size=64, colour=COPPER):
    """Three stacked rounded bars, left-aligned, 100/78/56 percent of the width."""
    height = size * 0.156  # bar thickness
    radius = height / 2
    gap = (size - 3 * height) / 2
    widths = (size, size * 0.78, size * 0.56)
    bars = []
    for i, w in enumerate(widths):
        y = i * (height + gap)
        bars.append(
            f'  <rect x="0" y="{y:.2f}" width="{w:.2f}" height="{height:.2f}" '
            f'rx="{radius:.2f}" ry="{radius:.2f}" fill="{colour}"/>'
        )
    return (
        f'<svg xmlns="http://www.w3.org/2000/svg" width="{size}" height="{size}" '
        f'viewBox="0 0 {size} {size}" role="img" aria-label="Otter">\n'
        + "\n".join(bars)
        + "\n</svg>\n"
    )


def wordmark_svg(font_path, text="otter", weight=600, tracking=-0.02, cap_height=64):
    from fontTools.pens.svgPathPen import SVGPathPen
    from fontTools.ttLib import TTFont
    from fontTools.varLib.instancer import instantiateVariableFont

    font = TTFont(font_path)
    if "fvar" in font:
        font = instantiateVariableFont(font, {"wght": weight}, inplace=False)
    upem = font["head"].unitsPerEm
    glyphs = font.getGlyphSet()
    cmap = font.getBestCmap()
    hmtx = font["hmtx"]
    scale = cap_height / font["OS/2"].sCapHeight

    x = 0.0
    parts = []
    for ch in text:
        name = cmap[ord(ch)]
        pen = SVGPathPen(glyphs)
        glyphs[name].draw(pen)
        commands = pen.getCommands()
        if commands:
            parts.append((x, commands))
        x += hmtx[name][0] + tracking * upem
    x -= tracking * upem  # no tracking after the last glyph
    width = x * scale

    ascender = font["hhea"].ascent * scale
    descender = font["hhea"].descent * scale
    total = ascender - descender
    body = []
    for origin, commands in parts:
        body.append(
            f'  <path transform="translate({origin * scale:.2f} {ascender:.2f}) '
            f'scale({scale:.5f} {-scale:.5f})" d="{commands}"/>'
        )
    return (
        f'<svg xmlns="http://www.w3.org/2000/svg" width="{width:.0f}" height="{total:.0f}" '
        f'viewBox="0 0 {width:.0f} {total:.0f}" fill="{INK}" role="img" aria-label="otter">\n'
        + "\n".join(body)
        + "\n</svg>\n"
    )


def render(svg_path, png_path, size):
    if shutil.which("rsvg-convert"):
        subprocess.run(["rsvg-convert", "-w", str(size), "-h", str(size),
                        "-a", "-o", png_path, svg_path], check=True)
    elif shutil.which("magick"):
        subprocess.run(["magick", "-background", "none", svg_path,
                        "-resize", f"{size}x{size}", png_path], check=True)
    else:
        sys.exit("brand.py: no SVG renderer (rsvg-convert or ImageMagick)")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--png", action="store_true", help="also render the PNG sizes")
    ap.add_argument("--font", default=os.environ.get("INTER_FONT", "InterVariable.ttf"))
    args = ap.parse_args()

    os.makedirs(os.path.join(BRAND, "png"), exist_ok=True)
    mark = os.path.join(BRAND, "otter-mark.svg")
    with open(mark, "w") as fh:
        fh.write(mark_svg(64))
    with open(os.path.join(BRAND, "otter-mark-ink.svg"), "w") as fh:
        fh.write(mark_svg(64, INK))

    if os.path.exists(args.font):
        with open(os.path.join(BRAND, "otter-wordmark.svg"), "w") as fh:
            fh.write(wordmark_svg(args.font))
        print("wordmark: outlines from", args.font)
    else:
        print("wordmark: font not found, skipping (set INTER_FONT)", file=sys.stderr)

    if args.png:
        for size in (24, 32, 48, 64, 128, 256):
            render(mark, os.path.join(BRAND, "png", f"otter-mark-{size}.png"), size)
        if os.path.exists(os.path.join(BRAND, "otter-wordmark.svg")):
            render(os.path.join(BRAND, "otter-wordmark.svg"),
                   os.path.join(BRAND, "png", "otter-wordmark.png"), 600)
        print("png: rendered")


if __name__ == "__main__":
    main()
