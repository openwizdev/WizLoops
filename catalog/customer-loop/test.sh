#!/bin/sh
set -eu

here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
catalog=$(CDPATH= cd -- "$here/.." && pwd)
loop="$catalog/customer-loop.md"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

. "$catalog/test-params.sh"

render_check "$loop" "$work/check.sh" '{"repo":"synthetic-owner/synthetic-customers","project":"synthetic-owner/synthetic-product","pass_cmd":"/tmp/fake-pass"}'
chmod +x "$work/check.sh"

python3 -I - "$work/check.sh" "$work" "$loop" <<'PY'
import json
import os
from pathlib import Path
import subprocess
import sys

check_sh = sys.argv[1]
work = Path(sys.argv[2])
loop_path = Path(sys.argv[3])

def run(name, *, cfg=None, now="00:30", want_rc=0, want_out=""):
    cfg_path = work / f"cfg-{name.replace(' ', '_')}.json"
    if cfg is not None:
        cfg_path.write_text(cfg if isinstance(cfg, str) else json.dumps(cfg), encoding="utf-8")
    elif cfg_path.exists():
        cfg_path.unlink()
    env = dict(os.environ, OPENWIZ_CUSTOMER_LOOP_CONFIG=str(cfg_path), WIZLOOP_NOW_UTC=now)
    proc = subprocess.run(["sh", check_sh], text=True, capture_output=True, env=env)
    ok = proc.returncode == want_rc and proc.stdout == want_out and (want_rc == 0 or bool(proc.stderr.strip()))
    if want_rc == 0 and proc.stderr:
        ok = False
    if not ok:
        print(f"FAIL {name}: rc={proc.returncode} (want {want_rc}) stdout={proc.stdout!r} (want {want_out!r}) stderr={proc.stderr!r}")
        return False
    print(f"ok {name}")
    return True

loop_text = loop_path.read_text(encoding="utf-8")
assert 'secrets: []' in loop_text, "customer-loop must pass no secrets"
assert "never sends" in loop_text.lower(), "prompt must state nothing is sent"

cases = [
    run("off by default is quiet", cfg=None, now="00:00", want_rc=0, want_out=""),
    run("empty connectors is quiet", cfg={"connectors": []}, now="00:00", want_rc=0, want_out=""),
    run("imessage every 30 min at :30", cfg={"connectors": ["imessage"]}, now="03:30", want_rc=0, want_out="connectors: imessage\n"),
    run("hourly bug filing and release check at :00 with imessage", cfg={"connectors": ["imessage"]}, now="03:00", want_rc=0, want_out="connectors: imessage\nfile-bugs: hourly\ncheck-release: hourly\n"),
    run("x and linkedin twice daily at 12:00", cfg={"connectors": ["imessage", "x", "linkedin"]}, now="12:00", want_rc=0, want_out="connectors: imessage,x,linkedin\nfile-bugs: hourly\ncheck-release: hourly\n"),
    run("x and linkedin skipped at 03:30", cfg={"connectors": ["x", "linkedin"]}, now="03:30", want_rc=0, want_out=""),
    run("release check alone at :00 when opted in", cfg={"connectors": [], "check_releases": True}, now="03:00", want_rc=0, want_out="check-release: hourly\n"),
    run("corrupt config fails closed with exit 2", cfg="{", now="03:00", want_rc=2, want_out=""),
    run("duplicate JSON keys fail closed with exit 2", cfg='{"connectors":[],"connectors":[]}', now="03:00", want_rc=2, want_out=""),
    run("invalid connector name fails closed with exit 2", cfg={"connectors": ["slack"]}, now="03:00", want_rc=2, want_out=""),
]
sys.exit(0 if all(cases) else 1)
PY
