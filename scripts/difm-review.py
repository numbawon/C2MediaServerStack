#!/usr/bin/env python3
"""difm-review.py: review grabbed DI.FM tracks, then promote the keepers.

What it does
    1. plan     Scans the staging folder and writes review.tsv, one row per track,
                with a proposed real album from MusicBrainz where one is found.
    2. (you)    Open review.tsv in an editor or spreadsheet. Set keep to n for
                tracks you do not want. Fix or blank the album and year if a
                proposal looks wrong.
    3. promote  Dry run by default. With --apply it tags the keepers with the
                album and moves them into the music library.
    4. purge    Dry run by default. With --apply it deletes the tracks marked n.

Why
    DI.FM supplies no album, only a title and artist. Many tracks are digital
    singles and DJ edits that MusicBrainz does not list, so only some get a real
    album. The rest keep the "DI.FM <channel>" placeholder album the grabber set.
    Nothing is retagged until you have seen the proposal.

Matching is deliberately strict: a result is used only when MusicBrainz scores it
95 or better, the release is Official, and the artist matches. Remixes and edits
can still match the original recording's album, which is why the review exists.

Usage
    difm-review.py plan                 # build or refresh review.tsv
    difm-review.py plan --no-lookup     # skip MusicBrainz, just list the tracks
    difm-review.py promote              # show what would move
    difm-review.py promote --apply      # tag and move the keepers
    difm-review.py purge --apply        # delete the tracks marked n

Config (environment, normally from the stack .env)
    DIFM_STAGING_DIR  staging folder. Default: <COMMON_MEDIA>/difm-staging
    DIFM_MUSIC_DIR    where keepers go. Default: <COMMON_MEDIA>/Music/DI.FM
"""

import argparse
import csv
import json
import os
import re
import shutil
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

MB = "https://musicbrainz.org/ws/2/recording"
UA = "mediastack-difm-review/1.0"
COLS = ["keep", "file", "channel", "artist", "title", "album", "year", "source"]
MIN_SCORE = 95
ERROR = object()
TYPE_RANK = {"Album": 0, "EP": 1, "Single": 2}


def load_env():
    env = Path(__file__).resolve().parent.parent / ".env"
    if env.is_file():
        for line in env.read_text().splitlines():
            m = re.match(r"^\s*([A-Z0-9_]+)\s*=\s*(.*?)\s*$", line)
            if m and m.group(1) not in os.environ:
                os.environ[m.group(1)] = m.group(2).strip("\"'")


def dirs(args):
    media = Path(os.environ.get("COMMON_MEDIA", "."))
    staging = Path(args.staging or os.environ.get("DIFM_STAGING_DIR") or media / "difm-staging")
    music = Path(args.music or os.environ.get("DIFM_MUSIC_DIR") or media / "Music" / "DI.FM")
    return staging, music


def safe(s):
    return re.sub(r'[\\/:*?"<>|]+', "-", s).strip(" .") or "unknown"


def tags(path):
    from mutagen.id3 import ID3

    t = ID3(path)
    return str(t.get("TPE1") or ""), str(t.get("TIT2") or "")


def lookup(artist, title):
    """Best official release for this recording, or None. One request, politely paced."""
    base = re.sub(r"\s*[\(\[].*?[\)\]]", "", title).strip() or title
    first = re.split(r"\s+(?:x|feat\.?|ft\.?|&|vs\.?|with)\s+", artist, flags=re.I)[0]
    q = f'recording:"{base}" AND artist:"{first}"'
    url = MB + "?fmt=json&limit=5&query=" + urllib.parse.quote(q)
    data = None
    for attempt in range(3):
        time.sleep(1.1 if attempt == 0 else 5 * attempt)  # about one request a second
        try:
            req = urllib.request.Request(url, headers={"User-Agent": UA})
            data = json.load(urllib.request.urlopen(req, timeout=30))
            break
        except (urllib.error.URLError, OSError, ValueError):
            continue
    if data is None:
        return ERROR  # a failed lookup, not "no album": the caller must not remember it
    best = None
    for rec in data.get("recordings", []):
        if rec.get("score", 0) < MIN_SCORE:
            continue
        credit = " ".join(a.get("name", "") for a in rec.get("artist-credit", [])
                          if isinstance(a, dict)).lower()
        if first.lower() not in credit and credit not in first.lower():
            continue
        for rel in rec.get("releases", []):
            if rel.get("status") != "Official":
                continue
            rank = TYPE_RANK.get(rel.get("release-group", {}).get("primary-type"), 3)
            if best is None or rank < best[0]:
                best = (rank, rel["title"], (rel.get("date") or "")[:4], rec["score"])
    return None if best is None else {"album": best[1], "year": best[2], "score": best[3]}


def read_manifest(path):
    if not path.exists():
        return {}
    with path.open(newline="") as f:
        return {r["file"]: r for r in csv.DictReader(f, delimiter="\t")}


def write_manifest(path, rows):
    with path.open("w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=COLS, delimiter="\t", extrasaction="ignore")
        w.writeheader()
        w.writerows(rows)


def cmd_plan(a, staging, music):
    manifest = staging / "review.tsv"
    cache_file = staging / ".difm-album-cache.json"
    cache = json.loads(cache_file.read_text()) if cache_file.exists() else {}
    old = read_manifest(manifest)
    rows, looked, failed = [], 0, 0
    files = sorted(staging.rglob("*.mp3"))
    for i, p in enumerate(files, 1):
        rel = str(p.relative_to(staging))
        prev = old.get(rel)
        if prev and prev["source"] != "lookup-failed":  # keep earlier decisions and edits
            rows.append(prev)
            continue
        artist, title = tags(p)
        key = f"{artist}\t{title}"
        hit, marker = None, ""
        if not a.no_lookup:
            if key not in cache:
                got = lookup(artist, title)
                looked += 1
                if got is ERROR:
                    failed += 1  # blank, marked, and out of the cache: a later plan retries it
                    got = None
                    marker = "lookup-failed"
                else:
                    cache[key] = got
                    cache_file.write_text(json.dumps(cache))
                if looked % 25 == 0:
                    print(f"  looked up {looked} ({i}/{len(files)} scanned)", flush=True)
                hit = got
            else:
                hit = cache[key]
        rows.append({
            "keep": prev["keep"] if prev else "y", "file": rel, "channel": p.parent.name,
            "artist": artist, "title": title,
            "album": hit["album"] if hit else "", "year": hit["year"] if hit else "",
            "source": f"musicbrainz:{hit['score']}" if hit else marker,
        })
    write_manifest(manifest, rows)
    found = sum(1 for r in rows if r["album"])
    print(f"{len(rows)} tracks in {manifest}")
    print(f"{found} have a proposed album, {len(rows) - found} keep the channel placeholder")
    if failed:
        print(f"{failed} lookups failed because MusicBrainz was busy. They are marked "
              "lookup-failed in review.tsv. Run plan again later to retry just those.")
    print("Edit the keep column (y or n), fix any album you disagree with, then run promote.")
    return 0


def cmd_promote(a, staging, music):
    from mutagen.id3 import ID3, TALB, TDRC

    manifest = staging / "review.tsv"
    rows = list(read_manifest(manifest).values())
    if not rows:
        sys.exit("no review.tsv, run plan first")
    keep = [r for r in rows if r["keep"].strip().lower() == "y"]
    rest = [r for r in rows if r not in keep]
    moved, left, skipped = 0, [], 0
    for r in keep:
        src = staging / r["file"]
        dest = music / safe(r["channel"]) / src.name
        if not src.exists():
            continue
        if dest.exists():
            print(f"skip (already there): {dest.name}")
            skipped += 1
            left.append(r)
            continue
        album = f" -> album '{r['album']}'" if r["album"] else ""
        print(f"{'move' if a.apply else 'would move'}: {r['channel']}/{src.name}{album}")
        if a.apply:
            if r["album"]:
                t = ID3(src)
                t.setall("TALB", [TALB(encoding=3, text=r["album"])])
                if r["year"]:
                    t.setall("TDRC", [TDRC(encoding=3, text=r["year"])])
                t.save(src, v2_version=3)
            dest.parent.mkdir(parents=True, exist_ok=True)
            shutil.move(str(src), str(dest))
        moved += 1
    if a.apply:
        write_manifest(manifest, rest + left)
        print(f"moved {moved} to {music}, {skipped} skipped. Run a Navidrome scan to pick them up.")
    else:
        print(f"\n{moved} would move to {music}. Run again with --apply to do it.")
    return 0


def cmd_purge(a, staging, music):
    manifest = staging / "review.tsv"
    rows = list(read_manifest(manifest).values())
    if not rows:
        sys.exit("no review.tsv, run plan first")
    drop = [r for r in rows if r["keep"].strip().lower() == "n"]
    for r in drop:
        print(f"{'delete' if a.apply else 'would delete'}: {r['file']}")
        if a.apply:
            (staging / r["file"]).unlink(missing_ok=True)
    if a.apply:
        write_manifest(manifest, [r for r in rows if r not in drop])
        print(f"deleted {len(drop)} files")
    else:
        print(f"\n{len(drop)} would be deleted. Run again with --apply to do it.")
    return 0


def main():
    load_env()
    ap = argparse.ArgumentParser(description="Review grabbed DI.FM tracks and promote the keepers.")
    ap.add_argument("command", choices=["plan", "promote", "purge"])
    ap.add_argument("--apply", action="store_true", help="do it (promote and purge are dry runs without this)")
    ap.add_argument("--no-lookup", action="store_true", help="plan: skip MusicBrainz")
    ap.add_argument("--staging", help="staging folder (overrides DIFM_STAGING_DIR)")
    ap.add_argument("--music", help="library destination (overrides DIFM_MUSIC_DIR)")
    a = ap.parse_args()
    staging, music = dirs(a)
    if not staging.is_dir():
        sys.exit(f"no staging folder at {staging}")
    return {"plan": cmd_plan, "promote": cmd_promote, "purge": cmd_purge}[a.command](a, staging, music)


if __name__ == "__main__":
    sys.exit(main())
