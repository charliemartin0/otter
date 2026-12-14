#!/usr/bin/env python3
"""Turn the shortlist into the shipped wallpaper set.

Reads chosen.json (the ids the curator picked, in order), downloads each work
at full size from its museum, brings it to at most 2560x1600, applies the
gentle 8% corner vignette, writes JPEG q88, and regenerates the three files
that must agree with the images on disk: credits.md, the wallpaper package
metadata, and the login screen's artwork list.

  python3 select.py            # build the set from chosen.json
  python3 select.py --dry-run  # report what it would fetch
"""
import argparse
import json
import os
import re
import unicodedata
from pathlib import Path

import requests
from PIL import Image, ImageDraw, ImageFilter

HERE = Path(__file__).resolve().parent
META = HERE / "meta.json"
CHOSEN = HERE / "chosen.json"
PKG = Path(os.environ.get("OTTER_PKG") or Path(__file__).resolve().parents[2])
OUT_IMAGES = PKG / "files/wallpapers/Otter/contents/images"
OUT_DIR = PKG / "files/wallpapers/Otter"
SDDM_JS = PKG / "files/sddm-theme/backgrounds.js"
UA = {"User-Agent": "otter-branding/0.1 (+https://github.com/charliemartin0/otter)"}
MAX = (2560, 1600)
VIGNETTE = 0.08


def slug(text, limit=48):
    text = unicodedata.normalize("NFKD", text).encode("ascii", "ignore").decode()
    text = re.sub(r"[^a-zA-Z0-9]+", "-", text).strip("-").lower()
    return text[:limit].strip("-") or "untitled"


def vignette(im):
    """Darken the corners by at most 8%: enough that white panel text survives a
    bright painting at the edges, not enough to look like a filter."""
    w, h = im.size
    mask = Image.new("L", (w, h), 0)
    draw = ImageDraw.Draw(mask)
    # Radial ramp from the centre: 0 in the middle, VIGNETTE*255 at the corners.
    steps = 64
    for i in range(steps, 0, -1):
        f = i / steps
        inset_x = int(w * (1 - f) / 2)
        inset_y = int(h * (1 - f) / 2)
        value = int(255 * VIGNETTE * (f ** 2.2))
        draw.ellipse([inset_x - w * 0.2, inset_y - h * 0.2,
                      w - inset_x + w * 0.2, h - inset_y + h * 0.2], fill=value)
    mask = mask.filter(ImageFilter.GaussianBlur(radius=max(w, h) / 24))
    dark = Image.new("RGB", (w, h), (0, 0, 0))
    return Image.composite(dark, im, mask.point(lambda v: v))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--dry-run", action="store_true")
    args = ap.parse_args()

    db = {(e["source"], str(e["id"])): e for e in json.loads(META.read_text())}
    chosen = json.loads(CHOSEN.read_text())
    OUT_IMAGES.mkdir(parents=True, exist_ok=True)

    rows = []
    total = 0
    for n, entry in enumerate(chosen, start=1):
        key = (entry["source"], str(entry["id"]))
        if key not in db:
            raise SystemExit(f"chosen work {key} is not in meta.json")
        e = db[key]
        name = f"{n:02d}-{slug(e['artist'] + '-' + e['title'])}.jpg"
        target = OUT_IMAGES / name
        print(f"{n:02d} {e['artist']} — {e['title']} ({e['date']}) -> {name}", flush=True)
        if args.dry_run:
            continue
        if not target.exists():
            r = requests.get(e["image"], headers=UA, timeout=120)
            r.raise_for_status()
            tmp = HERE / f"full-{key[0]}-{key[1]}.img"
            tmp.write_bytes(r.content)
            im = Image.open(tmp).convert("RGB")
            if im.height > im.width:
                tmp.unlink()
                raise SystemExit(
                    f"{name} is portrait ({im.width}x{im.height}). The shipped set is "
                    "landscape-only: crop-to-fill at 16:10 cuts a portrait work's head "
                    "off. Pick a landscape work in chosen.json."
                )
            im.thumbnail(MAX, Image.LANCZOS)
            im = vignette(im)
            # Quality 88 where the artwork carries it, stepped down only for
            # the busiest images: the whole set stays near 10 MB.
            quality = 88
            while True:
                im.save(target, "JPEG", quality=quality, optimize=True,
                        progressive=True, subsampling=2)
                if target.stat().st_size <= 380_000 or quality <= 72:
                    break
                quality -= 4
            if target.stat().st_size > 470_000:
                # Two etchings are so finely detailed that no sane quality gets
                # them under the budget; a small downscale costs nothing at
                # wallpaper distance and keeps the set near 10 MB.
                w, h = im.size
                im = im.resize((int(w * 0.82), int(h * 0.82)), Image.LANCZOS)
                im.save(target, "JPEG", quality=82, optimize=True,
                        progressive=True, subsampling=2)
            tmp.unlink()
        total += target.stat().st_size
        rows.append((name, e))

    if args.dry_run:
        return

    credits = [
        "# Wallpaper credits",
        "",
        "Every work in this directory is public domain or CC0. Each is shipped at",
        "no more than 2560x1600 with an 8% corner vignette baked in, so bright",
        "artwork never swallows the panel's text. JPEG quality is 88, stepped down",
        "only where an etching's detail would blow the size budget. The set was",
        "fetched from the museums' own APIs; the table below is what a build checks",
        "the images against, one for one.",
        "",
        "| file | title | artist | date | collection | licence |",
        "| --- | --- | --- | --- | --- | --- |",
    ]
    for name, e in rows:
        credits.append(
            f"| {name} | {e['title']} | {e['artist']} | {e['date'] or 'n.d.'} "
            f"| {e['page']} | {e['license']} |"
        )
    credits.append("")
    credits.append(f"{len(rows)} works.")
    (OUT_DIR / "credits.md").write_text("\n".join(credits) + "\n")

    (OUT_DIR / "metadata.json").write_text(json.dumps({
        "KPlugin": {
            "Authors": [{"Name": "Otter"}],
            "Description": "Rotating public-domain fine art, curated for a dark desktop",
            "Id": "Otter",
            "License": "CC0-1.0",
            "Name": "Otter",
        },
    }, indent=4) + "\n")

    sddm = [
        "// Generated by tools/curate/build_set.py from the shipped set, which is",
        "// why tests/run.sh checks that this list matches contents/images exactly:",
        "// tests/run.sh checks that this list matches contents/images exactly.",
        ".pragma library",
        "",
        "var list = [",
    ]
    for name, _ in rows:
        sddm.append(f'    "/usr/share/wallpapers/Otter/contents/images/{name}",')
    sddm.append("];")
    SDDM_JS.write_text("\n".join(sddm) + "\n")

    print(f"\n{len(rows)} works, {total / 1e6:.1f} MB total")


if __name__ == "__main__":
    main()
