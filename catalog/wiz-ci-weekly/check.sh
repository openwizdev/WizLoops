#!/bin/sh
day=$(date -u +%Y-%m-%d) || exit 2
python3 -I - "$day" <<'PY' || exit 2
from datetime import date, timedelta
from hashlib import sha256
import os
from pathlib import Path
import stat
import sys

try:
    repo = os.environ["WIZLOOP_PARAM_REPO"]
    workflow = os.environ["WIZLOOP_PARAM_WORKFLOW"]
    home = Path(os.environ["HOME"])
    if not home.is_absolute() or not repo.strip() or not workflow.strip():
        raise ValueError
    today = date.fromisoformat(sys.argv[1])
    monday = today - timedelta(days=today.weekday())
    key = sha256((repo + "\0" + workflow).encode()).hexdigest()
    relative = f".wizloops/wiz-ci-weekly/{key}/{monday}"
    marker = home / relative
    marker.parent.mkdir(parents=True, exist_ok=True)
    try:
        mode = marker.lstat().st_mode
    except FileNotFoundError:
        print(f'wiz-ci-weekly due; record: mkdir "$HOME/{relative}"')
    else:
        if not stat.S_ISDIR(mode):
            raise ValueError
except (KeyError, ValueError, OSError):
    sys.exit("wiz-ci-weekly: invalid parameters, clock or local marker")
PY
