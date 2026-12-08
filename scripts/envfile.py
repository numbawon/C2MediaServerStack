"""Load the repo's .env, wherever the repo happens to live.

Timers hand settings to scripts through systemd's EnvironmentFile; this gives
a script run by hand the same values. Anything already set in the
environment wins.
"""
import os
import re
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


def load():
    path = ROOT / ".env"
    if not path.is_file():
        return
    for line in path.read_text().splitlines():
        m = re.match(r"\s*(?:export\s+)?([A-Za-z_]\w*)=(.*)", line)
        if not m:
            continue
        value = m.group(2).strip()
        if len(value) > 1 and value[0] == value[-1] and value[0] in "\"'":
            value = value[1:-1]
        else:
            value = re.split(r"\s+#", value)[0]
        os.environ.setdefault(m.group(1), value)
