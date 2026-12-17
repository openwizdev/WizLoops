#!/bin/sh
now=$(date -u '+%Y-%m-%dT%H:%M:%SZ') || exit 2
python3 -I - "$now" <<'PY' || exit 2
from datetime import datetime
from hashlib import sha256
import os
from pathlib import Path
import sys

try:
    repo = os.environ["WIZLOOP_PARAM_REPO"]
    scope = os.environ["WIZLOOP_PARAM_SCOPE"]
    limit = os.environ["WIZLOOP_PARAM_MAX_AGENTS"]
    if not limit.isascii() or not limit.isdecimal() or int(limit) < 1:
        raise ValueError
    if not repo.strip() or not scope.strip() or not os.environ["HOME"].startswith("/"):
        raise ValueError
    key = sha256((repo + "\0" + scope).encode()).hexdigest()
    relative = ".wizloops/wiz-hunt-weekly/" + key
    root = Path(os.environ["HOME"]) / relative
    root.mkdir(parents=True, exist_ok=True)
    stamp = "%Y-%m-%dT%H:%M:%SZ"
    now = datetime.strptime(sys.argv[1], stamp)
    last = None
    for entry in root.iterdir():
        when = datetime.strptime(entry.name, stamp)
        if entry.is_symlink() or not entry.is_dir() or when > now or when.strftime(stamp) != entry.name:
            raise ValueError
        if last is None or when > last:
            last = when
    if last and last.isocalendar()[:2] == now.isocalendar()[:2]:
        sys.exit(0)
    since = last.strftime(stamp) if last else "first"
    print(f'wiz-hunt-weekly since {since} UTC; record: mkdir "$HOME/{relative}/{now.strftime(stamp)}"')
except (KeyError, ValueError, OSError):
    sys.exit("wiz-hunt-weekly: invalid parameters, clock or local marker")
PY
