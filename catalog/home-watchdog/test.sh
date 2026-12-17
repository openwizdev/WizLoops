#!/bin/sh
set -eu

DIR=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$DIR/../.." && pwd)
CHECK="$DIR/check.py"
FIX="$DIR/fixtures"
LOOP_MD="$ROOT/catalog/home-watchdog.md"

python3 -I "$DIR/test_timing.py"

python3 -I - "$CHECK" "$FIX" "$LOOP_MD" <<'PY'
import json
import os
import runpy
import shutil
import subprocess
import sys
import tempfile
from datetime import datetime, timezone
from pathlib import Path
from unittest.mock import patch

check_path = Path(sys.argv[1])
fix_dir = Path(sys.argv[2])
loop_md = Path(sys.argv[3])


def run_check(*args):
    return subprocess.run(
        [sys.executable, "-I", str(check_path), *args],
        capture_output=True,
        text=True,
        check=False,
    )


def assert_eq(name, got, want):
    if got != want:
        raise AssertionError(f"{name}: got {got!r}, want {want!r}")
    print(f"ok {name}")


if not check_path.is_file():
    raise AssertionError(f"missing check script: {check_path}")

# 1. All loops on time -> quiet, exit 0.
r = run_check("--home", str(fix_dir / "all-on-time"), "--now", "2030-01-02T10:30:00Z")
assert_eq("all loops on time is quiet", (r.returncode, r.stdout, r.stderr), (0, "", ""))

# 2. Interval loop stale (> 2x interval) even with T3 succeeded, plus never-completed loop.
r = run_check(
    "--home", str(fix_dir / "interval-late"),
    "--now", "2030-01-02T10:30:01Z",
    "--task-status", str(fix_dir / "interval-late" / "tasks-succeeded.json"),
)
assert_eq(
    "interval stale with T3 succeeded and never-completed are late",
    (r.returncode, r.stdout, r.stderr),
    (0, "late settings-backup never\nlate triage-sweep 2030-01-02T10:00:00Z\n", ""),
)

# File-only mode (no --task-status) reports the same late loops.
r = run_check("--home", str(fix_dir / "interval-late"), "--now", "2030-01-02T10:30:01Z")
assert_eq(
    "file-only check matches stale and never-completed interval loops",
    (r.returncode, r.stdout, r.stderr),
    (0, "late settings-backup never\nlate triage-sweep 2030-01-02T10:00:00Z\n", ""),
)

# 3. Fixed-time loop grace window: quiet at due+30m, late at due+30m01s; completed at due stays quiet.
r = run_check("--home", str(fix_dir / "fixed-time-grace"), "--now", "2030-01-02T09:30:00Z")
assert_eq("fixed-time at grace boundary is quiet", (r.returncode, r.stdout, r.stderr), (0, "", ""))

r = run_check("--home", str(fix_dir / "fixed-time-grace"), "--now", "2030-01-02T09:30:01Z")
assert_eq(
    "fixed-time past grace without due completion is late",
    (r.returncode, r.stdout, r.stderr),
    (0, "late morning-digest 2030-01-02T08:59:59Z\n", ""),
)

# 4. Synthetic T3 failed status marks loops late even with fresh ok.log (and webhook).
r = run_check("--home", str(fix_dir / "t3-failed-fresh"), "--now", "2030-01-02T10:30:00Z")
assert_eq("fresh interval and webhook are quiet without T3 failure", (r.returncode, r.stdout, r.stderr), (0, "", ""))

r = run_check(
    "--home", str(fix_dir / "t3-failed-fresh"),
    "--now", "2030-01-02T10:30:00Z",
    "--task-status", str(fix_dir / "t3-failed-fresh" / "tasks-failed.json"),
)
assert_eq(
    "synthetic T3 failed status marks fresh interval and webhook late",
    (r.returncode, r.stdout, r.stderr),
    (0, "late gh-hook never\nlate triage-sweep 2030-01-02T10:25:00Z\n", ""),
)

# 5. Failure paths: duplicate manifest key, corrupt ok.log, and missing manifest fail closed (exit 2, empty stdout).
r = run_check("--home", str(fix_dir / "malformed-duplicate"), "--now", "2030-01-02T10:30:00Z")
assert_eq("duplicate manifest key fails closed", (r.returncode, r.stdout), (2, ""))

r = run_check("--home", str(fix_dir / "corrupt-log"), "--now", "2030-01-02T10:30:00Z")
assert_eq("corrupt ok.log fails closed", (r.returncode, r.stdout), (2, ""))

with tempfile.TemporaryDirectory() as tmp:
    home_copy = Path(tmp) / "home"
    shutil.copytree(fix_dir / "all-on-time", home_copy)
    unrelated = home_copy / "unrelated.txt"
    unrelated.write_text("keep-me\n", encoding="utf-8")
    before = {
        str(p.relative_to(home_copy)): p.read_bytes()
        for p in sorted(home_copy.rglob("*"))
        if p.is_file()
    }
    r = run_check("--home", str(home_copy), "--now", "2030-01-02T10:30:00Z")
    assert_eq("valid run on copied home succeeds", (r.returncode, r.stdout), (0, ""))
    after = {
        str(p.relative_to(home_copy)): p.read_bytes()
        for p in sorted(home_copy.rglob("*"))
        if p.is_file()
    }
    assert_eq("valid run preserves all existing and unrelated files", after, before)

    # Corrupt one ok.log, verify fail-closed exit 2 and safe retry after fixing.
    triage_log = home_copy / "triage-sweep" / "ok.log"
    saved_log = triage_log.read_bytes()
    triage_log.write_text("truncated-partial-write", encoding="utf-8")
    r_bad = run_check("--home", str(home_copy), "--now", "2030-01-02T10:30:00Z")
    assert_eq("partial write in ok.log fails closed", (r_bad.returncode, r_bad.stdout), (2, ""))
    assert_eq("failed read preserves unrelated file", unrelated.read_text(encoding="utf-8"), "keep-me\n")
    triage_log.write_bytes(saved_log)
    r_retry = run_check("--home", str(home_copy), "--now", "2030-01-02T10:30:00Z")
    assert_eq("safe retry after restored log succeeds", (r_retry.returncode, r_retry.stdout), (0, ""))

# 6. File-only check makes zero network or subprocess/T3 calls.
mod = runpy.run_path(str(check_path))
with (
    patch("socket.socket", side_effect=AssertionError("opened a socket")),
    patch("subprocess.Popen", side_effect=AssertionError("started a subprocess")),
    patch("subprocess.run", side_effect=AssertionError("ran a subprocess")),
):
    lines = mod["check_home"](
        fix_dir / "interval-late",
        datetime(2030, 1, 2, 10, 30, 1, tzinfo=timezone.utc),
    )
    assert_eq(
        "check_home makes no network or subprocess calls",
        lines,
        ["late settings-backup never", "late triage-sweep 2030-01-02T10:00:00Z"],
    )

# 7. Catalog loop file contract: no runner check gate, 15m interval, thread new, recovery & blocker rules.
if not loop_md.is_file():
    raise AssertionError(f"missing catalog loop file: {loop_md}")
text = loop_md.read_text(encoding="utf-8")
if "\r" in text or text.startswith("\ufeff"):
    raise AssertionError("home-watchdog.md must be UTF-8 LF with no BOM")
parts = text.split("\n")
if parts[0] != "---" or "---" not in parts[1:]:
    raise AssertionError("home-watchdog.md missing frontmatter fences")
end = parts.index("---", 1)
front = {}
for line in parts[1:end]:
    k, v = line.split(": ", 1)
    front[k] = json.loads(v)
assert_eq("loop id", front.get("id"), "home-watchdog")
assert_eq("loop trigger", front.get("trigger"), {"cron": "*/15 * * * *", "timezone": "UTC"})
assert_eq("loop thread", front.get("thread"), "new")
assert_eq("loop secrets", front.get("secrets"), [])
assert_eq("loop has no runner check gate", "check" in front, False)
body = "\n".join(parts[end + 1 :])
for required in (
    "check.py",
    "list_scheduled_tasks",
    "timing.py",
    "run_scheduled_task_now",
    "recovered",
    "failed",
    "blocker",
    ".openwiz/home/home-watchdog/ok.log",
):
    if required not in body:
        raise AssertionError(f"home-watchdog.md prompt missing required term: {required}")
print("ok home-watchdog.md frontmatter and prompt checks")
PY
