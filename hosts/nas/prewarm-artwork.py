"""Have Jellyfin resize the title pages' pictures before anyone opens a page.

Why this exists: Jellyfin resizes a picture on the first request for a size
and keeps the result until its daily "Clean Cache Directory" task drops it, 30
days on. For the width VibeReel's web client asks for in a large window that
first request took 1.4 s (median of 44 titles, 2026-12-29), and the page stood
without its picture that long. One already resized answers in 5 ms.

So this asks for every film's and show's backdrop ahead of time, in the sizes
and the quality the clients ask for: a new title's or a dropped one is made
now, the rest cost nothing. Run every hour by prewarm-artwork.timer (see
vibereel-web.nix).
"""
import json
import os
import sys
import time
import urllib.parse
import urllib.request

JELLYFIN = os.environ.get("JELLYFIN_URL", "http://127.0.0.1:8096")
TOKEN = os.environ["JELLYFIN_TOKEN"]
# VibeReel, src/lib/api.js: imgUrl()'s quality for a backdrop, and the first
# two steps the web client's title pages give pickSize(). The third, 3840, is
# for a window wider than 3200 device pixels; nobody here has one.
QUALITY = 80
WIDTHS = (1920, 2880)
# Slower than this, a picture was made and not just read.
MADE_SECONDS = 0.1


def get(path, params, headers):
    r = urllib.request.Request(f"{JELLYFIN}{path}?{urllib.parse.urlencode(params)}", headers=headers)
    with urllib.request.urlopen(r, timeout=60) as answer:
        return answer.read()


def main():
    items = json.loads(get(
        "/Items",
        {"Recursive": "true", "IncludeItemTypes": "Movie,Series", "EnableImageTypes": "Backdrop"},
        {"Authorization": f'MediaBrowser Token="{TOKEN}"'},
    ))["Items"]
    made = failed = 0
    for item in items:
        for tag in item.get("BackdropImageTags", [])[:1]:
            for width in WIDTHS:
                start = time.monotonic()
                try:
                    # The format is part of what Jellyfin keeps: browsers get WebP.
                    get(f"/Items/{item['Id']}/Images/Backdrop",
                        {"tag": tag, "quality": QUALITY, "maxWidth": width},
                        {"Accept": "image/webp"})
                except OSError as e:
                    print(f"! {item['Name']}, {width} px: {e}", flush=True)
                    failed += 1
                    continue
                made += time.monotonic() - start > MADE_SECONDS
    print(f"{len(items)} titles, {made} pictures made, {failed} failed")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
