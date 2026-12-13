#!/usr/bin/env python3
"""difm-token-listener.py: keep DIFM_AUDIO_TOKEN in .env fresh from your browser.

What it does
    Listens on 127.0.0.1 only. The userscript scripts/difm-token.user.js, running
    in your logged-in browser on di.fm, posts the audio_token it sees the player
    use. This script checks the token against the DI.FM API and, only if the API
    accepts it, rewrites the DIFM_AUDIO_TOKEN line in .env. difm-grab.py reads
    .env on every run, so the next grab uses the new token.

Why
    The token expires with the browser session. Copying it by hand works, but
    this does it whenever a di.fm tab is open.

Safety
    - Bound to the loopback address, never the network.
    - A token is written only after the API accepts it, so a stray local POST
      cannot put junk in .env.
    - Tokens are never printed or logged, only "updated" or "rejected".

Usage
    difm-token-listener.py                       # runs until stopped (systemd unit)
    difm-token-listener.py --port 47300 --env /path/to/.env   # for testing

Config (environment, normally from .env)
    DIFM_TOKEN_PORT   port to listen on. Default 47213. Must match the userscript.
"""

import argparse
import json
import os
import re
import tempfile
import urllib.error
import urllib.parse
import urllib.request
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

CHECK = "https://api.audioaddict.com/v1/di/routines/channel/1?tune_in=true&audio_token="
SHAPE = re.compile(r"^[A-Za-z0-9_-]{16,128}$")
KEY = "DIFM_AUDIO_TOKEN"


def accepted(token):
    """True if the DI.FM API treats this as a valid listener token."""
    req = urllib.request.Request(CHECK + urllib.parse.quote(token),
                                 headers={"User-Agent": "Mozilla/5.0 difm-token"})
    try:
        with urllib.request.urlopen(req, timeout=20):
            return True
    except (urllib.error.URLError, OSError):
        return False


def store(env_path, token):
    """Set KEY=token in the env file, keeping everything else and its mode."""
    lines = env_path.read_text().splitlines() if env_path.exists() else []
    out, done = [], False
    for ln in lines:
        if re.match(rf"^\s*{KEY}\s*=", ln):
            if not done:
                out.append(f"{KEY}={token}")
                done = True
        else:
            out.append(ln)
    if not done:
        out.append(f"{KEY}={token}")
    mode = env_path.stat().st_mode & 0o777 if env_path.exists() else 0o600
    fd, tmp = tempfile.mkstemp(dir=env_path.parent, prefix=".env.")
    with os.fdopen(fd, "w") as f:
        f.write("\n".join(out) + "\n")
    os.chmod(tmp, mode)
    os.replace(tmp, env_path)


def current(env_path):
    try:
        for ln in env_path.read_text().splitlines():
            m = re.match(rf"^\s*{KEY}\s*=\s*(.*?)\s*$", ln)
            if m:
                return m.group(1).strip("\"'")
    except OSError:
        pass
    return ""


def make_handler(env_path):
    class H(BaseHTTPRequestHandler):
        def log_message(self, *a):  # keep tokens and noise out of the journal
            pass

        def reply(self, code, text=""):
            body = text.encode()
            self.send_response(code)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def do_POST(self):
            if self.path != "/token":
                return self.reply(404)
            try:
                n = min(int(self.headers.get("Content-Length", "0")), 4096)
                token = str(json.loads(self.rfile.read(n)).get("token", ""))
            except (ValueError, AttributeError):
                return self.reply(400, "bad request")
            if not SHAPE.match(token):
                print("rejected: token has the wrong shape", flush=True)
                return self.reply(400, "bad token")
            if token == current(env_path):
                return self.reply(200, "unchanged")
            if not accepted(token):
                print("rejected: the API did not accept the token", flush=True)
                return self.reply(403, "not accepted")
            store(env_path, token)
            print("updated DIFM_AUDIO_TOKEN in .env", flush=True)
            return self.reply(200, "updated")

    return H


def main():
    here = Path(__file__).resolve().parent.parent
    ap = argparse.ArgumentParser(description="Keep DIFM_AUDIO_TOKEN fresh from the browser.")
    ap.add_argument("--env", default=str(here / ".env"))
    ap.add_argument("--port", type=int)
    a = ap.parse_args()
    env_path = Path(a.env)
    port = a.port
    if port is None:
        port = 47213
        for ln in (env_path.read_text().splitlines() if env_path.exists() else []):
            m = re.match(r"^\s*DIFM_TOKEN_PORT\s*=\s*(\d+)", ln)
            if m:
                port = int(m.group(1))
    srv = HTTPServer(("127.0.0.1", port), make_handler(env_path))
    print(f"listening on 127.0.0.1:{port}", flush=True)
    srv.serve_forever()


if __name__ == "__main__":
    main()
