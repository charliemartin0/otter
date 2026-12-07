#!/usr/bin/env python3
"""Gather public-domain candidates for the Otter wallpaper set.

Keyless sources only: the Met Open Access API (CC0) and Wikimedia Commons
(PD-old files). The Art Institute's IIIF now refuses anonymous image requests
("blocked by IIIF allowlist policy"), so it is documented and not used here.

Every API response is cached under cache/ so a re-run costs no requests, and
requests are spaced out: the Met starts answering 403 for the whole client after
a burst, which is how the first attempt at this set failed.

  python3 fetch.py met            search, measure and write the manifest
  python3 fetch.py sheet NAME     contact sheet of every candidate
"""
import hashlib
import json
import os
import sys
import time
from concurrent.futures import ThreadPoolExecutor

import requests
from PIL import Image, ImageStat

HERE = os.path.dirname(os.path.abspath(__file__))
RAW = os.path.join(HERE, "raw")
CACHE = os.path.join(HERE, "cache")
META = os.path.join(HERE, "meta.json")
UA = {"User-Agent": "otter-branding/0.1 (+https://github.com/charliemartin0/otter)"}
SLEEP = 0.5

QUERIES = [
    ("nocturne", 11), ("moonlight", 11), ("river", 11), ("harbour", 11),
    ("twilight", 11), ("storm", 11), ("landscape", 11), ("canal", 11),
    ("night", 11), ("winter", 11), ("portrait", 11), ("fishing boats", 11),
    ("nocturne", 1), ("moonlight", 1), ("river", 1), ("landscape", 1),
    ("night", 1), ("harbor", 1), ("twilight", 1), ("winter", 9),
    ("nocturne", 9), ("moonlight", 9),
]


def cached(url, params=None, binary=False):
    key = hashlib.sha256((url + json.dumps(params, sort_keys=True)).encode()).hexdigest()[:24]
    ext = ".bin" if binary else ".json"
    path = os.path.join(CACHE, key + ext)
    if os.path.exists(path):
        if binary:
            return path
        return json.load(open(path))
    for attempt in range(5):
        try:
            r = requests.get(url, params=params, headers=UA, timeout=30)
            if r.status_code == 200:
                if binary:
                    with open(path, "wb") as fh:
                        fh.write(r.content)
                    return path
                data = r.json()
                json.dump(data, open(path, "w"))
                return data
            if r.status_code == 404:
                return None
            time.sleep(2 + attempt * 3)
        except requests.RequestException:
            time.sleep(2 + attempt * 3)
    return None


def met_search():
    os.makedirs(CACHE, exist_ok=True)
    ids = {}
    for q, dept in QUERIES:
        for offset in (0, 50):
            d = cached("https://collectionapi.metmuseum.org/public/collection/v1.1/search",
                       {"q": q, "hasImages": "true", "limit": 50, "offset": offset,
                        "departmentId": dept})
            time.sleep(SLEEP)
            for oid in (d or {}).get("objectIDs") or []:
                ids.setdefault(oid, q)
    print(f"{len(ids)} object ids from the Met", flush=True)

    entries = []
    for n, (oid, q) in enumerate(ids.items()):
        o = cached(f"https://collectionapi.metmuseum.org/public/collection/v1/objects/{oid}")
        time.sleep(SLEEP)
        if not o or not o.get("isPublicDomain") or not o.get("primaryImage"):
            continue
        if o.get("objectName") not in ("Painting", "Drawing", "Print", "Photograph"):
            continue
        entries.append({
            "source": "met",
            "id": oid,
            "query": q,
            "title": (o.get("title") or "").strip(),
            "artist": (o.get("artistDisplayName") or "Unknown").strip(),
            "date": (o.get("objectDate") or "").strip(),
            "page": o.get("objectURL", ""),
            "license": "CC0 (Met Open Access)",
            "thumb": o.get("primaryImageSmall") or "",
            "image": o["primaryImage"],
            "department": o.get("department", ""),
            "medium": o.get("medium", ""),
        })
        if n % 50 == 0:
            print(f"  {n} objects scanned, {len(entries)} usable", flush=True)
    return entries


def measure(entry):
    url = entry.get("thumb") or entry.get("image")
    if not url:
        return None
    path = cached(url, binary=True)
    if not path:
        return None
    try:
        im = Image.open(path).convert("RGB")
    except Exception:
        return None
    name = f"{entry['source']}-{entry['id']}.jpg"
    im.thumbnail((400, 400))
    hsv = im.convert("HSV")
    _, sat, _ = [c / 255 for c in ImageStat.Stat(hsv).mean]
    lum = ImageStat.Stat(im.convert("L")).mean[0] / 255
    # Contrast over a 4x4 grid: a flat grey canvas is as useless as a bright one.
    small = im.convert("L").resize((4, 4))
    px = list(small.getdata())
    spread = (max(px) - min(px)) / 255
    entry.update({"file": name, "lum": round(lum, 3), "sat": round(sat, 3),
                  "spread": round(spread, 3), "w": im.width, "h": im.height})
    return entry


def main(argv):
    os.makedirs(RAW, exist_ok=True)
    if argv and argv[0] == "sheet":
        from PIL import ImageDraw
        db = json.load(open(META))
        db.sort(key=lambda e: (e["lum"], e["sat"]))
        cols, cell = 6, 300
        rows = (len(db) + cols - 1) // cols
        sheet = Image.new("RGB", (cols * cell, rows * (cell + 18)), (20, 20, 20))
        for i, e in enumerate(db):
            try:
                im = Image.open(os.path.join(RAW, e["file"]))
            except Exception:
                continue
            im.thumbnail((cell - 8, cell - 8))
            x, y = (i % cols) * cell, (i // cols) * (cell + 18)
            sheet.paste(im, (x + 4, y + 4))
            ImageDraw.Draw(sheet).text(
                (x + 4, y + cell), f"{i} L{e['lum']:.2f} S{e['sat']:.2f} {e['id']}",
                fill=(200, 200, 200))
        out = os.path.join(HERE, f"sheet-{argv[1] if len(argv) > 1 else 'all'}.jpg")
        sheet.save(out, quality=88)
        print(out, len(db))
        return

    entries = met_search()
    with ThreadPoolExecutor(max_workers=4) as pool:
        measured = [e for e in pool.map(measure, entries) if e]
    db = json.load(open(META)) if os.path.exists(META) else []
    known = {(e["source"], e["id"]) for e in db}
    db += [e for e in measured if (e["source"], e["id"]) not in known]
    json.dump(db, open(META, "w"), indent=1)
    print(f"{len(db)} in manifest ({len(measured)} measured now)", flush=True)


if __name__ == "__main__":
    main(sys.argv[1:])
