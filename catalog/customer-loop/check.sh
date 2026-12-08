#!/bin/sh
set -eu

fail() {
  printf '%s\n' "customer-loop: $1" >&2
  exit 2
}

cfg="${OPENWIZ_CUSTOMER_LOOP_CONFIG:-${HOME:-}/.config/openwiz/customer-loop.json}"
now="${WIZLOOP_NOW_UTC:-$(date -u +%H:%M)}"
repo="${WIZLOOP_PARAM_REPO:-}"
project="${WIZLOOP_PARAM_PROJECT:-}"
pass_cmd="${WIZLOOP_PARAM_PASS_CMD:-}"

[ -n "$repo" ] && [ -n "$project" ] && [ -n "$pass_cmd" ] || fail "missing required loop params"

if [ ! -f "$cfg" ]; then
  exit 0
fi

due=$(python3 -I -c '
import json, re, sys

cfg_path, now = sys.argv[1], sys.argv[2]
if not re.fullmatch(r"(?:[01][0-9]|2[0-3]):[0-5][0-9]", now):
    sys.exit(2)
hour, minute = (int(x) for x in now.split(":"))

def unique_object(pairs):
    out = dict(pairs)
    if len(out) != len(pairs):
        raise ValueError
    return out

try:
    cfg = json.loads(open(cfg_path, encoding="utf-8").read(), object_pairs_hook=unique_object)
except Exception:
    sys.exit(2)

if not isinstance(cfg, dict):
    sys.exit(2)
connectors = cfg.get("connectors", [])
if not isinstance(connectors, list) or any(c not in ("imessage", "x", "linkedin") for c in connectors):
    sys.exit(2)
check_releases = cfg.get("check_releases", bool(connectors))
if type(check_releases) is not bool:
    sys.exit(2)

active = []
if "imessage" in connectors and minute in (0, 30):
    active.append("imessage")
if hour in (0, 12) and minute == 0:
    for c in ("x", "linkedin"):
        if c in connectors:
            active.append(c)

lines = []
if active:
    lines.append("connectors: " + ",".join(active))
if connectors and minute == 0:
    lines.append("file-bugs: hourly")
if check_releases and minute == 0:
    lines.append("check-release: hourly")
if lines:
    print("\n".join(lines))
' "$cfg" "$now" 2>/dev/null) || fail "could not read customer-loop config"

if [ -n "$due" ]; then
  printf '%s\n' "$due"
fi
