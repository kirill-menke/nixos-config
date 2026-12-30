"""Have every cover made in the sizes VibeAmp shows, before anybody opens a page.

Why this exists: Jellyfin makes a cover smaller on the first request for a size,
some 0.1 s for each, and forgets it 30 days on ("Clean Cache Directory"). A page
of covers that nobody had looked at lately stood empty that long.

So this asks for all of them. For the phone and the PC that is nginx, which then
keeps a copy of its own (vibespin.nix); the TV asks Jellyfin itself. A new cover
gets its turn at the next run, every other one once a day: what Jellyfin has
dropped is made again, and nginx drops only what isn't asked for. Run by
prewarm-covers.timer.
"""
import datetime
import json
import os
import sys
import time
import urllib.parse
import urllib.request

JELLYFIN = os.environ.get("JELLYFIN_URL", "http://127.0.0.1:8096")
NGINX = os.environ["NGINX_URL"]
TOKEN = os.environ["JELLYFIN_TOKEN"]
# Pictures by the day they were last asked for.
ASKED = os.path.join(os.environ["STATE_DIRECTORY"], "asked.json")
# Slower than this, one was made and not just read.
MADE_SECONDS = 0.05

# What the apps show: covers of albums, or of the few songs that have one of their own.
# vibe-amp: imageUrl() in phone/src/lib/items.js. The parameters in this order, as the
# address is what nginx knows a picture by. 1440 is for a PC with a dense screen.
PHONE = {
    "MusicAlbum": (160, 320, 640, 1080, 1440),
    "Audio": (160, 320, 640, 1080, 1440),
    "MusicArtist": (160, 320, 640, 1080),
    "Playlist": (160, 320, 640),
}
# vibe-amp: imageOf() in src/lib/spin.js with the sizes of src/lib/musicmeta.js, the mini
# bar's (80), the idle screen's (420), the player's (1080) and Home's (1280).
COVER = [(px, 90) for px in (64, 72, 80, 236, 300, 420, 440, 1280)] + [(1080, 95)]
TV = {
    "MusicAlbum": COVER,
    "Audio": COVER,
    "MusicArtist": [(180, 90)],
    "Playlist": [(64, 90), (380, 90), (440, 90)],
}


def addresses(item):
    kind, images = item["Type"], f"/Items/{item['Id']}/Images"
    tag, backdrop = item["ImageTags"].get("Primary"), item.get("BackdropImageTags")
    if tag:
        for px in PHONE[kind]:
            yield f"{NGINX}/jf{images}/Primary?" + urllib.parse.urlencode({"tag": tag, "fillWidth": px, "fillHeight": px, "quality": 88, "format": "Webp"})
        for px, quality in TV[kind]:
            yield f"{JELLYFIN}{images}/Primary?" + urllib.parse.urlencode({"tag": tag, "fillWidth": px, "fillHeight": px, "quality": quality})
    # behind an artist's name on the TV: backdropOf() in src/lib/pages.js
    if kind == "MusicArtist" and backdrop:
        yield f"{JELLYFIN}{images}/Backdrop?" + urllib.parse.urlencode({"tag": backdrop[0], "maxWidth": 1920, "quality": 90})
    elif kind == "MusicArtist":
        yield f"{JELLYFIN}{images}/Primary?" + urllib.parse.urlencode({"tag": tag, "maxWidth": 1280, "quality": 90})


def get(address, headers):
    with urllib.request.urlopen(urllib.request.Request(address, headers=headers), timeout=60) as answer:
        return answer.read()


def main():
    items = json.loads(get(
        f"{JELLYFIN}/Items?" + urllib.parse.urlencode({"Recursive": "true", "IncludeItemTypes": ",".join(PHONE), "ImageTypes": "Primary,Backdrop", "EnableImageTypes": "Primary,Backdrop"}),
        {"Authorization": f'MediaBrowser Token="{TOKEN}"'},
    ))["Items"]
    try:
        with open(ASKED) as f:
            before = json.load(f)
    except FileNotFoundError:
        before = {}
    today = datetime.date.today().isoformat()
    asked, made, failed = {}, 0, 0
    for item in items:
        key = " ".join([item["Id"], *item["ImageTags"].values(), *item.get("BackdropImageTags", [])])
        asked[key] = before.get(key)
        if asked[key] == today:
            continue
        try:
            for address in addresses(item):
                start = time.monotonic()
                get(address, {"Accept": "image/webp"})  # the TV gets WebP, too
                made += time.monotonic() - start > MADE_SECONDS
            asked[key] = today
        except OSError as e:
            print(f"! {item['Name']}: {e}", flush=True)
            failed += 1
    with open(ASKED + ".new", "w") as f:
        json.dump(asked, f)
    os.replace(ASKED + ".new", ASKED)
    if made or failed:
        print(f"{len(asked)} covers, {made} pictures made of them, {failed} failed")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
