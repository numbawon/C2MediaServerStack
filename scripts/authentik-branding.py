#!/usr/bin/env python3
"""Reskin the Authentik login page: neon skyline, glitch wordmark, no default
orange key.

    scripts/authentik-branding.py --out <dir>   write the art and CSS to look at
    scripts/authentik-branding.py --apply       put it on the login page
    scripts/authentik-branding.py --revert      put back what was there before

The name comes from .env: BRAND_NAME (default: the first part of
COMMON_DOMAIN) and BRAND_SITE (default: COMMON_DOMAIN). Letters are drawn as
shapes, so the logo needs no fonts and looks the same everywhere.

--apply changes the default brand (title, logo, favicon, background, CSS) and
renames the "Welcome to authentik!" headlines. The previous values are saved
to .appdata/authentik-branding/previous.json the first time, for --revert.
"""
import argparse
import hashlib
import json
import os
import random
import subprocess
import sys
from pathlib import Path

import envfile

CYAN, MAGENTA, YELLOW, WHITE = "#00f0ff", "#ff2bd6", "#fcee0a", "#f4fbff"
SAVED = envfile.ROOT / ".appdata/authentik-branding/previous.json"

# Each glyph is a set of strokes on a 4 wide by 6 tall grid.
GLYPHS = {
    "A": "0,6 0,1 1,0 3,0 4,1 4,6;0,3 4,3", "B": "0,0 3,0 4,1 4,2 3,3 4,4 4,5 3,6 0,6 0,0;0,3 3,3",
    "C": "4,0 1,0 0,1 0,5 1,6 4,6", "D": "0,0 3,0 4,1 4,5 3,6 0,6 0,0", "E": "4,0 0,0 0,6 4,6;0,3 3,3",
    "F": "4,0 0,0 0,6;0,3 3,3", "G": "4,0 1,0 0,1 0,5 1,6 4,6 4,3 2,3", "H": "0,0 0,6;4,0 4,6;0,3 4,3",
    "I": "0,0 4,0;2,0 2,6;0,6 4,6", "J": "4,0 4,5 3,6 1,6 0,5", "K": "0,0 0,6;4,0 0,3 4,6",
    "L": "0,0 0,6 4,6", "M": "0,6 0,0 2,2 4,0 4,6", "N": "0,6 0,0 4,6 4,0", "O": "1,0 3,0 4,1 4,5 3,6 1,6 0,5 0,1 1,0",
    "P": "0,6 0,0 3,0 4,1 4,2 3,3 0,3", "Q": "1,0 3,0 4,1 4,5 3,6 1,6 0,5 0,1 1,0;2,4 4,6",
    "R": "0,6 0,0 3,0 4,1 4,2 3,3 0,3;2,3 4,6", "S": "4,0 1,0 0,1 0,2 1,3 3,3 4,4 4,5 3,6 0,6",
    "T": "0,0 4,0;2,0 2,6", "U": "0,0 0,5 1,6 3,6 4,5 4,0", "V": "0,0 2,6 4,0", "W": "0,0 0,6 2,4 4,6 4,0",
    "X": "0,0 4,6;4,0 0,6", "Y": "0,0 2,3 4,0;2,3 2,6", "Z": "0,0 4,0 0,6 4,6",
    "0": "1,0 3,0 4,1 4,5 3,6 1,6 0,5 0,1 1,0;1,5 3,1", "1": "1,1 2,0 2,6;0,6 4,6",
    "2": "0,1 1,0 3,0 4,1 4,2 0,6 4,6", "3": "0,0 4,0 2,3 4,4 4,5 3,6 0,6", "4": "3,6 3,0 0,4 4,4",
    "5": "4,0 0,0 0,3 3,3 4,4 4,5 3,6 0,6", "6": "3,0 0,3 0,5 1,6 3,6 4,5 4,4 3,3 0,3",
    "7": "0,0 4,0 1,6", "8": "1,0 3,0 4,1 4,2 3,3 1,3 0,2 0,1 1,0;1,3 0,4 0,5 1,6 3,6 4,5 4,4 3,3",
    "9": "4,3 1,3 0,2 0,1 1,0 3,0 4,1 4,3 1,6", ".": "0,5.6 0,6", "-": "0,3 3,3", "_": "0,6 4,6", " ": "",
}


def word(text, x, y, unit, stroke, color, extra=""):
    """SVG for `text` starting at x,y; returns (markup, width)."""
    paths, cursor = [], 0.0
    for ch in text.upper():
        strokes = GLYPHS.get(ch, GLYPHS["-"])
        for line in filter(None, strokes.split(";")):
            pts = [tuple(float(v) for v in p.split(",")) for p in line.split()]
            paths.append("M" + " L".join(f"{x + cursor + px * unit:.1f} {y + py * unit:.1f}" for px, py in pts))
        cursor += unit * (1.6 if ch in ". " else 5.6)
    markup = (f'<path d="{" ".join(paths)}" fill="none" stroke="{color}" stroke-width="{stroke}" '
              f'stroke-linecap="square" stroke-linejoin="miter" {extra}/>')
    return markup, max(cursor - 1.6 * unit, 0)


def logo(name, site):
    unit, stroke = 10, 8
    _, width = word(name, 0, 0, unit, stroke, WHITE)
    sub = site[len(name):] if site.lower().startswith(name.lower()) else ""
    total = width + 60
    x, y = 30, 22
    layers = "".join(word(name, x + dx, y, unit, stroke, c, f'opacity="{o}"')[0]
                     for dx, c, o in ((-5, MAGENTA, 0.95), (5, CYAN, 0.95), (0, WHITE, 1)))
    # Two thin slivers of the word knocked sideways: the glitch.
    slices = ((y + 19, 3, 7, CYAN), (y + 43, 3, -6, MAGENTA))
    holes = "".join(f'<rect x="0" y="{gy}" width="{total}" height="{gh}" fill="black"/>' for gy, gh, _, _ in slices)
    mask = (f'<mask id="cut" maskUnits="userSpaceOnUse" x="0" y="0" width="{total}" height="134">'
            f'<rect width="{total}" height="134" fill="white"/>{holes}</mask>')
    glitch = "".join(
        f'<clipPath id="g{i}"><rect x="0" y="{gy}" width="{total}" height="{gh}"/></clipPath>'
        f'<g clip-path="url(#g{i})">{word(name, x + shift, y, unit, stroke, color)[0]}</g>'
        for i, (gy, gh, shift, color) in enumerate(slices))
    layers = f'{mask}<g mask="url(#cut)">{layers}</g>'
    tail = ""
    if sub:
        _, sw = word(sub, 0, 0, 4, 3, YELLOW)
        tail = word(sub, total - 30 - sw, y + 78, 4, 3, YELLOW)[0]
    return (f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {total:.0f} 134">{layers}{glitch}'
            f'<path d="M{x} {y + 90} H{total * 0.5:.0f} l12 -8" fill="none" stroke="{MAGENTA}" stroke-width="3"/>'
            f'{tail}</svg>')


def favicon(name):
    letter = name[:1]
    inner = "".join(word(letter, 20 + dx, 17, 6, 6, c)[0] for dx, c in ((-3, MAGENTA), (3, CYAN), (0, WHITE)))
    return ('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 70">'
            f'<path d="M32 2 61 18.500 61 51.500 32 68 3 51.500 3 18.500Z" fill="#0a0218" stroke="{CYAN}" '
            f'stroke-width="3"/>{inner}</svg>')


def background(name, site):
    rnd = random.Random(1337)  # same skyline every run
    w, h, horizon = 1920, 1080, 700
    out = [f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {w} {h}" preserveAspectRatio="xMidYMid slice">'
           '<defs><linearGradient id="sky" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="#030009"/>'
           '<stop offset=".6" stop-color="#17043a"/><stop offset="1" stop-color="#4a0b55"/></linearGradient>'
           f'<linearGradient id="sun" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="{YELLOW}"/>'
           f'<stop offset="1" stop-color="{MAGENTA}"/></linearGradient>'
           '<linearGradient id="floor" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="#2a0640"/>'
           '<stop offset="1" stop-color="#04000c"/></linearGradient>'
           '<pattern id="scan" width="4" height="4" patternUnits="userSpaceOnUse">'
           '<rect width="4" height="1" fill="#000" opacity=".28"/></pattern></defs>',
           f'<rect width="{w}" height="{horizon}" fill="url(#sky)"/>']
    for _ in range(220):
        out.append(f'<circle cx="{rnd.randrange(w)}" cy="{rnd.randrange(430)}" r="{rnd.choice((0.7, 1, 1.4))}" '
                   f'fill="{WHITE}" opacity="{rnd.uniform(.2, .8):.2f}"/>')
    out.append(f'<circle cx="{w / 2}" cy="{horizon - 150}" r="300" fill="url(#sun)" opacity=".85"/>')
    for i in range(9):
        out.append(f'<rect x="{w / 2 - 310}" y="{horizon - 160 + i * 19}" width="620" height="{2 + i}" fill="#2a0650"/>')

    for base, low, high, fill, lit in ((horizon, 130, 390, "#1a0736", .10), (horizon + 4, 60, 290, "#07010f", .17)):
        x = -20
        while x < w:
            bw = rnd.randrange(50, 130)
            middle = 1 - min(abs(x + bw / 2 - w / 2) / 560, 1)  # dip around the sun
            bh = int(rnd.randrange(low, high) * (1 - 0.55 * middle))
            top = base - bh
            out.append(f'<rect x="{x}" y="{top}" width="{bw}" height="{bh}" fill="{fill}"/>')
            if rnd.random() < .3:
                out.append(f'<path d="M{x + bw / 2} {top} v-{rnd.randrange(20, 70)}" stroke="{fill}" stroke-width="3"/>'
                           f'<circle cx="{x + bw / 2}" cy="{top - 6}" r="2" fill="{MAGENTA}"/>')
            if rnd.random() < .35:
                out.append(f'<rect x="{x}" y="{top}" width="{bw}" height="3" fill="{rnd.choice((CYAN, MAGENTA))}"/>')
            for wy in range(top + 14, base - 8, 18):
                for wx in range(x + 8, x + bw - 10, 16):
                    if rnd.random() < lit:
                        out.append(f'<rect x="{wx}" y="{wy}" width="6" height="8" opacity="{rnd.uniform(.45, .95):.2f}" '
                                   f'fill="{rnd.choice((CYAN, CYAN, MAGENTA, YELLOW))}"/>')
            x += bw + rnd.randrange(2, 14)

    out.append(f'<rect y="{horizon}" width="{w}" height="{h - horizon}" fill="url(#floor)"/>')
    for i in range(-24, 25):
        out.append(f'<path d="M{w / 2 + i * 34} {horizon} L{w / 2 + i * 260} {h}" stroke="{MAGENTA}" '
                   'stroke-width="1.5" opacity=".55"/>')
    step, y = 6.0, float(horizon)
    while y < h:
        out.append(f'<path d="M0 {y:.0f} H{w}" stroke="{CYAN}" stroke-width="1.5" opacity=".45"/>')
        y += step
        step *= 1.32
    out.append(f'<path d="M0 {horizon} H{w}" stroke="{CYAN}" stroke-width="3"/>')

    # Neon signs either side of the login card.
    for text, sx, sy, color, unit in ((name, 190, 300, CYAN, 7), (site, 1470, 250, MAGENTA, 4)):
        _, tw = word(text, 0, 0, unit, 1, color)
        sx = min(sx, w - tw - 160)
        out.append(f'<rect x="{sx - 22}" y="{sy - 20}" width="{tw + 44}" height="{unit * 6 + 40}" fill="#07010f" '
                   f'stroke="{color}" stroke-width="3" opacity=".92"/>')
        out.append(word(text, sx, sy, unit, unit * 1.9, color, 'opacity=".22"')[0])
        out.append(word(text, sx, sy, unit, unit * 0.55, color)[0])
    out.append(f'<rect width="{w}" height="{h}" fill="url(#scan)"/></svg>')
    return "".join(out)


CSS = """/* Managed by scripts/authentik-branding.py
   Authentik copies this into every component, including the dashboard and
   admin pages, so each rule is tied to the login screens: the executor's
   .pf-c-login, or a host marked as a flow card or flow challenge. */
.pf-c-login__main {
  background: rgba(9, 2, 24, 0.90) !important;
  border: 1px solid #00f0ff;
  box-shadow: 0 0 24px rgba(0, 240, 255, 0.45), 0 0 70px rgba(255, 43, 214, 0.35);
  clip-path: polygon(22px 0, 100% 0, 100% calc(100% - 22px), calc(100% - 22px) 100%, 0 100%, 0 22px);
  color: #e8f7ff;
}
.pf-c-login__main > *, :host([part~="flow-card"]) .pf-c-login__main-header,
:host([part~="flow-card"]) .pf-c-login__main-body, :host([part~="flow-card"]) .pf-c-login__main-footer {
  background: transparent !important; }
:host([part~="flow-card"]) .pf-c-title { color: #f4fbff !important; letter-spacing: 0.08em; text-transform: uppercase;
  text-shadow: -2px 0 #ff2bd6, 2px 0 #00f0ff; font-family: monospace !important; }
:host([part~="challenge"]) :is(.pf-c-form__label, .pf-c-form__label-text, .pf-c-form__helper-text, p, legend, .pf-c-check__label) {
  color: #9fe8ff !important; font-family: monospace !important; }
:host([part~="challenge"]) .pf-c-form-control {
  background-color: #0d0524 !important; color: #f4fbff !important; border: 1px solid #5b2a86 !important;
  border-bottom: 2px solid #ff2bd6 !important; font-family: monospace !important; }
:host([part~="challenge"]) .pf-c-form-control:focus { border-color: #00f0ff !important;
  box-shadow: 0 0 12px rgba(0, 240, 255, 0.6); outline: none; }
:host([part~="challenge"]) .pf-c-form-control::placeholder { color: #7c6a9e !important; }
:host([part~="challenge"]) .pf-c-button.pf-m-primary {
  background: #fcee0a !important; color: #0a0218 !important; font-weight: 700; letter-spacing: 0.2em;
  text-transform: uppercase; font-family: monospace !important; border-radius: 0 !important;
  clip-path: polygon(0 0, 100% 0, 100% 65%, calc(100% - 14px) 100%, 0 100%); }
:host([part~="challenge"]) .pf-c-button.pf-m-primary:hover { background: #00f0ff !important; }
:host([part~="challenge"]) .pf-c-button.source-button { color: #e8f7ff !important; border: 1px solid #5b2a86;
  border-radius: 0 !important; background: #140832 !important; }
:host([part~="challenge"]) .pf-c-button.source-button:hover { border-color: #00f0ff;
  box-shadow: 0 0 12px rgba(0, 240, 255, 0.5); }
:host([part~="challenge"]) .pf-c-button.source-button img { filter: invert(1); }
:host([part~="challenge"]) :is(.pf-c-button.pf-m-link, a) { color: #00f0ff !important; }
/* Phones: Authentik drops the background for a white sheet there. */
@media (max-width: 767px) {
  .pf-c-login::before { background: transparent !important; }
  body:has(ak-flow-executor) { background: #07010f !important; }
  body:has(ak-flow-executor)::before { content: ""; position: fixed; inset: 0; z-index: -1;
    background: var(--ak-global--background-image) center / cover no-repeat; }
  .pf-c-login__footer, .pf-c-login [part~="locale-select"] { color: #e8f7ff !important; }
}
"""


def build(name, site):
    return {"logo.svg": logo(name, site), "favicon.svg": favicon(name),
            "background.svg": background(name, site), "custom.css": CSS}


def authentik(code):
    """Run Django code inside the Authentik server and return its RESULT line."""
    cid = subprocess.run(["docker", "ps", "-qf", "name=mediastack_authentik-server."],
                         capture_output=True, text=True, check=True).stdout.split()
    if not cid:
        sys.exit("authentik-server is not running on this node")
    r = subprocess.run(["docker", "exec", "-i", cid[0], "ak", "shell", "-c", code], capture_output=True, text=True)
    for line in r.stdout.splitlines():
        if line.startswith("RESULT "):
            return json.loads(line[7:])
    sys.exit("authentik did not answer:\n" + r.stderr[-2000:])


def upload(files):
    """Copy the images into Authentik's media folder. The name carries a hash
    of the content, so browsers never show a stale one."""
    cid = subprocess.run(["docker", "ps", "-qf", "name=mediastack_authentik-server."],
                         capture_output=True, text=True, check=True).stdout.split()[0]
    names = {}
    for filename, content in files.items():
        if not filename.endswith(".svg"):
            continue
        stem = filename[:-4]
        target = f"branding/{stem}-{hashlib.sha256(content.encode()).hexdigest()[:10]}.svg"
        subprocess.run(["docker", "exec", "-i", cid, "sh", "-c",
                        f"mkdir -p /data/media/public/branding && cat > /data/media/public/{target}"],
                       input=content, text=True, check=True)
        names[stem] = target
    return names


APPLY = """
import json
from authentik.brands.models import Brand
from authentik.flows.models import Flow
new = json.loads({payload!r})
brand = Brand.objects.get(domain={domain!r}) if {domain!r} else Brand.objects.get(default=True)
before = {{"brand": {{k: str(getattr(brand, k) or "") for k in new["brand"]}}, "domain": brand.domain, "flows": {{}}}}
for k, v in new["brand"].items():
    setattr(brand, k, v)
brand.save()
for slug, title in new["flows"].items():
    for flow in Flow.objects.filter(slug=slug):
        before["flows"][slug] = flow.title
        flow.title = title
        flow.save()
print("RESULT " + json.dumps(before))
"""


def write_brand(payload, domain=""):
    return authentik(APPLY.format(payload=json.dumps(payload), domain=domain))


def payload_for(name, files):
    images = upload(files)
    return {
        "brand": {"branding_title": name, "branding_logo": images["logo"], "branding_favicon": images["favicon"],
                  "branding_default_flow_background": images["background"], "branding_custom_css": files["custom.css"]},
        "flows": {"default-authentication-flow": f"Jack in to {name}",
                  "default-source-authentication": "Identity confirmed",
                  "default-source-enrollment": "New runner: pick a handle"},
    }


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    mode = ap.add_mutually_exclusive_group(required=True)
    mode.add_argument("--out", help="write the files into this folder, change nothing")
    mode.add_argument("--apply", action="store_true", help="put it on the login page")
    mode.add_argument("--revert", action="store_true", help="restore the previous look")
    args = ap.parse_args()

    if args.revert:
        if not SAVED.is_file():
            sys.exit(f"nothing to revert: {SAVED} does not exist")
        saved = json.loads(SAVED.read_text())
        write_brand({"brand": saved["brand"], "flows": saved["flows"]})
        SAVED.unlink()
        print("restored the previous look")
        return

    envfile.load()
    domain = os.environ.get("COMMON_DOMAIN", "example.com")
    name = os.environ.get("BRAND_NAME") or domain.split(".")[0]
    site = os.environ.get("BRAND_SITE") or domain
    files = build(name, site)

    if args.out:
        out = Path(args.out)
        out.mkdir(parents=True, exist_ok=True)
        for filename, content in files.items():
            (out / filename).write_text(content)
        print(f"wrote {', '.join(files)} to {out}")
        return

    before = write_brand(payload_for(name, files))
    if not SAVED.is_file():
        SAVED.parent.mkdir(parents=True, exist_ok=True)
        SAVED.write_text(json.dumps(before, indent=2))
    print("applied. Undo with --revert.")


if __name__ == "__main__":
    main()
