#!/usr/bin/env python3
"""Add public-domain Wikimedia Commons works to the candidate manifest.

The Met's Open Access API is the main source; Commons supplements it with works
the Met does not hold (Turner's nocturnes, Friedrich, Hokusai's night prints).
The MediaWiki API is keyless and rate-friendly, and `extmetadata` carries the
licence we must record, so nothing here is scraped from HTML.
"""
import json
import os
import re
import sys
import time

import requests
from PIL import Image, ImageStat

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import fetch  # noqa: E402

API = "https://commons.wikimedia.org/w/api.php"
QUERIES = [
    "Turner sunrise fishing boats",
    "Turner moonlit sea",
    "Friedrich moonlight sea",
    "Friedrich evening landscape",
    "Hokusai night bridge",
    "Hiroshige night snow",
    "Whistler nocturne",
    "Aivazovsky night sea",
    "Homer moonlight",
    "Corot evening landscape",
]
PD = re.compile(r"(public domain|pd-|cc0|pd)", re.I)


def search(query):
    r = fetch.cached(API, {
        "action": "query", "format": "json", "generator": "search",
        "gsrsearch": f"filetype:bitmap {query}", "gsrnamespace": "6",
        "gsrlimit": "6", "prop": "imageinfo",
        "iiprop": "url|size|extmetadata", "iiurlwidth": "2000",
    })
    time.sleep(0.4)
    pages = (r or {}).get("query", {}).get("pages", {})
    out = []
    for page in pages.values():
        info = (page.get("imageinfo") or [{}])[0]
        meta = info.get("extmetadata", {})
        licence = (meta.get("LicenseShortName", {}).get("value") or "")
        if not PD.search(licence):
            continue
        if not info.get("thumburl"):
            continue
        out.append({
            "source": "commons",
            "id": page["pageid"],
            "query": query,
            "title": re.sub(r"^File:", "", page["title"]).replace("_", " "),
            "artist": re.sub(r"<[^>]+>", "", meta.get("Artist", {}).get("value", "Unknown")).strip()[:80],
            "date": re.sub(r"<[^>]+>", "", meta.get("DateTimeOriginal", {}).get("value", "")).strip()[:40],
            "page": f"https://commons.wikimedia.org/wiki/{page['title'].replace(' ', '_')}",
            "license": f"{licence} (Wikimedia Commons)",
            "thumb": info["thumburl"],
            "image": info.get("url") or info["thumburl"],
            "width": info.get("width"),
            "height": info.get("height"),
        })
    return out


def main():
    cands = []
    for q in QUERIES:
        cands += search(q)
    print(f"{len(cands)} Commons candidates", flush=True)
    db = json.load(open(fetch.META)) if os.path.exists(fetch.META) else []
    known = {(e["source"], e["id"]) for e in db}
    added = 0
    for e in cands:
        if (e["source"], e["id"]) in known:
            continue
        measured = fetch.measure(e)
        if measured:
            db.append(measured)
            added += 1
    json.dump(db, open(fetch.META, "w"), indent=1)
    print(f"{added} added, {len(db)} in manifest")


if __name__ == "__main__":
    main()
