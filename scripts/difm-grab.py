#!/usr/bin/env python3
"""difm-grab.py: pull whole tracks from DI.FM channels into a staging folder.

What it does
    Asks the AudioAddict API (the same one the DI.FM web player uses) for the
    tracks a channel is about to play, downloads each track's audio file, and
    writes the artist, title, channel and track id into the file's tags. It
    never records a stream, so every file is a complete song. Tracks already
    grabbed are remembered and skipped on later runs.

Why
    Stream recorders cut songs mid-note and cannot split DJ mixes. The player
    already knows the exact file for each track, so this asks for that instead.

Usage
    difm-grab.py --list-channels
    difm-grab.py --probe trance            # check the key and show what the API returns
    difm-grab.py trance deephouse          # grab upcoming tracks from these channels
    difm-grab.py --max 20 trance           # stop after 20 new files
    difm-grab.py --max 250 --notify        # channels from DIFM_CHANNELS (what the nightly timer runs)

Config (environment, normally from the stack .env)
    DIFM_AUDIO_TOKEN  the audio_token your logged-in browser sends to
                      api.audioaddict.com (dev tools, Network tab, query string).
                      Required. DIFM_SESSION_KEY is accepted as the same value.
                      It expires with the browser session, so re-copy it on a 403.
    DIFM_CHANNELS     space-separated channel keys used when none are given on the
                      command line, for example "trance deephouse". Optional.
    DIFM_STAGING_DIR  where files go. Default: <COMMON_MEDIA>/difm-staging
    DIFM_NETWORK      AudioAddict network slug. Default: di

Files are 320 kbps MP3, exactly what the service serves. They are never
transcoded. Review them in the staging folder before moving them into the
library. Check the service terms before using this.
"""

import argparse
import json
import os
import re
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

API = "https://api.audioaddict.com/v1"
UA = "Mozilla/5.0 (X11; Linux x86_64) difm-grab"
PAUSE = 2.0  # seconds between downloads, keep the load polite


def load_env():
    """Fill os.environ from the stack .env beside this script's repo, if present."""
    env = Path(__file__).resolve().parent.parent / ".env"
    if not env.is_file():
        return
    for line in env.read_text().splitlines():
        m = re.match(r"^\s*([A-Z0-9_]+)\s*=\s*(.*?)\s*$", line)
        if m and m.group(1) not in os.environ:
            os.environ[m.group(1)] = m.group(2).strip("\"'")


def get(url, params=None):
    if params:
        url += ("&" if "?" in url else "?") + urllib.parse.urlencode(params)
    req = urllib.request.Request(url, headers={"User-Agent": UA})
    with urllib.request.urlopen(req, timeout=30) as r:
        return r.read()


def get_json(url, params=None):
    return json.loads(get(url, params))


def channels(net):
    return {c["key"]: c for c in get_json(f"{API}/{net}/channels")}


def safe(s):
    return re.sub(r'[\\/:*?"<>|]+', "-", s).strip(" .") or "unknown"


def https(u):
    return "https:" + u if u.startswith("//") else u


def upcoming(net, chan, key):
    """Track list the player would receive when tuning in to this channel."""
    data = get_json(
        f"{API}/{net}/routines/channel/{chan['id']}",
        {"tune_in": "true", "audio_token": key},
    )
    tracks = data.get("tracks") if isinstance(data, dict) else data
    return tracks or []


def asset_url(track):
    assets = (track.get("content") or {}).get("assets") or []
    return https(assets[0]["url"]) if assets and assets[0].get("url") else None


def tag(path, track, chan):
    from mutagen.id3 import COMM, ID3, ID3NoHeaderError, TALB, TCON, TIT2, TPE1

    try:
        f = ID3(path)
    except ID3NoHeaderError:
        f = ID3()
    f.setall("TPE1", [TPE1(encoding=3, text=track.get("display_artist") or "")])
    f.setall("TIT2", [TIT2(encoding=3, text=track.get("display_title") or "")])
    f.setall("TALB", [TALB(encoding=3, text=f"DI.FM {chan['name']}")])
    f.setall("TCON", [TCON(encoding=3, text=chan["name"])])
    f.setall("COMM", [COMM(encoding=3, lang="eng", desc="difm",
                           text=f"track {track.get('id')} channel {chan['key']}")])
    f.save(path, v2_version=3)


def push_token_expired():
    """Phone alert through alert-relay when the token is refused everywhere.

    Prometheus and alert-relay share an overlay the host cannot attach to, so
    the POST runs inside the Prometheus container. alert-relay holds the ntfy
    credential, so none is read or passed here.
    """
    payload = json.dumps({"alerts": [{
        "status": "firing",
        "labels": {"alertname": "DifmGrabTokenExpired", "severity": "warning",
                   "service": "difm-grab"},
        "annotations": {
            "summary": "DI.FM grabber token expired",
            "description": "Every channel was refused. Copy a fresh audio_token "
                           "from the browser into DIFM_AUDIO_TOKEN in .env.",
        },
    }]})
    try:
        cid = subprocess.run(["docker", "ps", "-q", "-f", "name=mediastack_prometheus"],
                             capture_output=True, text=True).stdout.split()[0]
        subprocess.run(["docker", "exec", cid, "wget", "-qO-",
                        "--header=Content-Type: application/json",
                        "--post-data=" + payload, "http://alert-relay:8080/"],
                       capture_output=True, text=True, check=True)
        print("pushed a phone alert via alert-relay")
    except Exception as e:  # the failed exit status still shows the problem
        print(f"could not push the alert: {e}", file=sys.stderr)


def main():
    load_env()
    ap = argparse.ArgumentParser(description="Grab whole DI.FM tracks into a staging folder.")
    ap.add_argument("channel", nargs="*", help="channel key, e.g. trance (see --list-channels)")
    ap.add_argument("--list-channels", action="store_true")
    ap.add_argument("--probe", metavar="CHANNEL", help="show the API reply shape for one channel")
    ap.add_argument("--max", type=int, default=0, help="stop after this many new files")
    ap.add_argument("--notify", action="store_true",
                    help="push a phone alert if every channel is refused (expired token)")
    ap.add_argument("--out", help="staging folder (overrides DIFM_STAGING_DIR)")
    args = ap.parse_args()

    net = os.environ.get("DIFM_NETWORK", "di")
    chans = channels(net)

    if args.list_channels:
        for k in sorted(chans):
            print(f"{k:28} {chans[k]['name']}")
        return 0

    key = os.environ.get("DIFM_AUDIO_TOKEN") or os.environ.get("DIFM_SESSION_KEY", "")
    if not key:
        sys.exit("DIFM_AUDIO_TOKEN is not set (copy it from your browser into .env)")

    if args.probe:
        c = chans.get(args.probe) or sys.exit(f"no channel {args.probe}")
        try:
            tr = upcoming(net, c, key)
        except urllib.error.HTTPError as e:
            sys.exit(f"API said HTTP {e.code} for the track list (token expired? re-copy it)")
        print(f"{len(tr)} tracks returned")
        for t in tr[:5]:
            print(f"  {t.get('display_artist')} - {t.get('display_title')}  audio={'yes' if asset_url(t) else 'no'}")
        return 0

    wanted = args.channel or os.environ.get("DIFM_CHANNELS", "").split()
    if not wanted:
        print("no channels given and DIFM_CHANNELS is empty, nothing to do")
        return 0

    base = os.environ.get("DIFM_STAGING_DIR") or str(
        Path(os.environ.get("COMMON_MEDIA", ".")) / "difm-staging"
    )
    out = Path(args.out or base)
    out.mkdir(parents=True, exist_ok=True)
    state_file = out / ".difm-seen.json"
    seen = set(json.loads(state_file.read_text())) if state_file.exists() else set()

    got = 0
    denied = 0
    for ck in wanted:
        c = chans.get(ck)
        if not c:
            print(f"skip {ck}: no such channel")
            continue
        try:
            tracks = upcoming(net, c, key)
        except urllib.error.HTTPError as e:
            print(f"skip {ck}: API said HTTP {e.code}")
            denied += e.code in (401, 403)
            continue
        for t in tracks:
            if args.max and got >= args.max:
                break
            tid = str(t.get("id"))
            url = asset_url(t)
            if not url or tid in seen:
                continue
            name = safe(f"{t.get('display_artist')} - {t.get('display_title')}") + ".mp3"
            dest = out / safe(c["name"]) / name
            dest.parent.mkdir(parents=True, exist_ok=True)
            part = dest.with_suffix(".part")
            try:
                part.write_bytes(get(url))
                tag(part, t, c)
                part.rename(dest)
            except Exception as e:  # keep going, one bad file should not stop the run
                part.unlink(missing_ok=True)
                print(f"fail {name}: {e}")
                continue
            seen.add(tid)
            state_file.write_text(json.dumps(sorted(seen)))
            got += 1
            print(f"got  {c['name']}: {name}")
            time.sleep(PAUSE)
    print(f"{got} new files in {out}")
    if denied == len(wanted):
        print("every channel was refused: the audio_token has probably expired, re-copy it into .env")
        if args.notify:
            push_token_expired()
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
