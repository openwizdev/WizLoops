#!/usr/bin/env python3
import argparse
from datetime import datetime, timedelta, timezone
import json
from pathlib import Path
import re
import runpy
import sys
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

is_late = runpy.run_path(str(Path(__file__).with_name("timing.py")))["is_late"]

LOOP_ID = re.compile(r"^[a-z0-9][a-z0-9-]{0,63}$")
TASK_ID = re.compile(r"^[^\s\x00-\x1f\x7f\u2028\u2029]+$")
SHA256 = re.compile(r"^[0-9A-Fa-f]{64}$")
TIME_OF_DAY = re.compile(r"^(?:[01][0-9]|2[0-3]):[0-5][0-9]$")
TIME_ZONE = re.compile(r"^(?:UTC|[A-Za-z][A-Za-z0-9_+-]*(?:/[A-Za-z0-9_+-]+)+)$")
UTC_TIME = re.compile(r"^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$")
RFC3339 = re.compile(
    r"^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]+)?(?:Z|[+-](?:[01][0-9]|2[0-3]):[0-5][0-9])$"
)
OK_LINE = re.compile(
    r"^([0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z) "
    r"([a-z0-9][a-z0-9-]{0,63}) (ok|quiet|recovered|failed) "
    r"([^\s\x00-\x1f\x7f\u2028\u2029][^\x00-\x1f\x7f\u2028\u2029]*)$"
)
SELF_LOOP_ID = "home-watchdog"


class CheckError(ValueError):
    pass


def unique_object(pairs):
    out = {}
    for k, v in pairs:
        if k in out:
            raise CheckError(f"duplicate JSON key: {k}")
        out[k] = v
    return out


def reject_constant(value):
    raise CheckError(f"invalid JSON constant: {value}")


def load_json(path):
    try:
        raw = Path(path).read_text(encoding="utf-8")
    except (OSError, UnicodeDecodeError) as exc:
        raise CheckError(f"cannot read {path}: {exc}") from None
    try:
        return json.loads(raw, object_pairs_hook=unique_object, parse_constant=reject_constant)
    except CheckError:
        raise
    except ValueError as exc:
        raise CheckError(f"invalid JSON in {path}: {exc}") from None


def parse_utc(text):
    if not isinstance(text, str) or not UTC_TIME.fullmatch(text):
        raise CheckError(f"invalid UTC timestamp: {text!r}")
    try:
        return datetime.strptime(text, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc)
    except ValueError:
        raise CheckError(f"impossible UTC date: {text!r}") from None


def parse_rfc3339(text):
    if not isinstance(text, str) or not RFC3339.fullmatch(text):
        raise CheckError(f"invalid RFC 3339 timestamp: {text!r}")
    normalized = text[:-1] + "+00:00" if text.endswith("Z") else text
    try:
        return datetime.fromisoformat(normalized).astimezone(timezone.utc)
    except ValueError:
        raise CheckError(f"impossible RFC 3339 date: {text!r}") from None


def validate_loop_path(value):
    if not isinstance(value, str) or not value.startswith("loops/") or not value.endswith(".md") or "\\" in value:
        raise CheckError(f"invalid loop path: {value!r}")
    parts = value.split("/")
    if any(not p or p in (".", "..") or re.search(r"[\x00-\x1f\x7f\u2028\u2029]", p) for p in parts):
        raise CheckError(f"invalid loop path: {value!r}")


def parse_schedule(schedule):
    if not isinstance(schedule, dict) or not isinstance(schedule.get("type"), str):
        raise CheckError("schedule must be an object with a type")
    kind = schedule["type"]
    if kind == "interval":
        if schedule.keys() != {"type", "everyMs"}:
            raise CheckError("invalid interval schedule fields")
        ms = schedule["everyMs"]
        if type(ms) is not int or ms < 60000:
            raise CheckError("interval everyMs must be an integer >= 60000")
        return ("interval", timedelta(milliseconds=ms))
    if kind == "fixed_time":
        if not ({"type", "timeOfDay", "timeZone"} <= schedule.keys() <= {"type", "timeOfDay", "timeZone", "weekdays"}):
            raise CheckError("invalid fixed_time schedule fields")
        tod = schedule["timeOfDay"]
        tz_name = schedule["timeZone"]
        if not isinstance(tod, str) or not TIME_OF_DAY.fullmatch(tod):
            raise CheckError(f"invalid timeOfDay: {tod!r}")
        if not isinstance(tz_name, str) or not TIME_ZONE.fullmatch(tz_name):
            raise CheckError(f"invalid timeZone: {tz_name!r}")
        try:
            tz = timezone.utc if tz_name == "UTC" else ZoneInfo(tz_name)
        except ZoneInfoNotFoundError:
            raise CheckError(f"unknown timeZone: {tz_name!r}") from None
        weekdays = schedule.get("weekdays")
        if weekdays is not None:
            if (
                not isinstance(weekdays, list)
                or not (1 <= len(weekdays) <= 7)
                or any(type(d) is not int or not (0 <= d <= 6) for d in weekdays)
                or len(set(weekdays)) != len(weekdays)
            ):
                raise CheckError("invalid fixed_time weekdays")
            weekdays = set(weekdays)
        hour, minute = (int(x) for x in tod.split(":"))
        return ("fixed_time", (hour, minute, weekdays, tz))
    if kind == "once":
        if schedule.keys() != {"type", "runAt"}:
            raise CheckError("invalid once schedule fields")
        return ("once", parse_rfc3339(schedule["runAt"]))
    if kind == "webhook":
        if schedule.keys() != {"type"}:
            raise CheckError("invalid webhook schedule fields")
        return ("webhook", None)
    raise CheckError(f"unknown schedule type: {kind!r}")


def latest_fixed_due(now, spec):
    hour, minute, weekdays, tz = spec
    local_now = now.astimezone(tz)
    base_date = local_now.date()
    candidates = []
    for offset in range(0, 15):
        day = base_date - timedelta(days=offset)
        t3_weekday = (day.weekday() + 1) % 7
        if weekdays is not None and t3_weekday not in weekdays:
            continue
        for fold in (0, 1):
            local_dt = datetime(day.year, day.month, day.day, hour, minute, 0, tzinfo=tz, fold=fold)
            utc_dt = local_dt.astimezone(timezone.utc)
            if utc_dt <= now:
                candidates.append(utc_dt)
    return max(candidates) if candidates else None


def read_last_completed(log_path, loop_id, now):
    if not log_path.exists():
        return None
    try:
        raw = log_path.read_bytes().decode("utf-8")
    except (OSError, UnicodeDecodeError) as exc:
        raise CheckError(f"cannot read {log_path}: {exc}") from None
    if "\r" in raw:
        raise CheckError(f"{log_path} must use LF line endings")
    if raw and not raw.endswith("\n"):
        raise CheckError(f"{log_path} has an unterminated line")
    newest = None
    for line in raw.split("\n")[:-1]:
        match = OK_LINE.fullmatch(line)
        if match is None:
            raise CheckError(f"invalid acknowledgment line in {log_path}")
        ts_str, line_loop, status, _ = match.groups()
        if line_loop != loop_id:
            raise CheckError(f"mismatched loop id {line_loop!r} in {log_path}")
        ts = parse_utc(ts_str)
        if status in ("ok", "quiet") and ts <= now and (newest is None or ts > newest):
            newest = ts
    return newest


def load_task_statuses(path):
    if path is None:
        return {}
    data = load_json(path)
    if not isinstance(data, dict) or not isinstance(data.get("tasks"), list):
        raise CheckError("task status file must be an object with a tasks list")
    statuses = {}
    for item in data["tasks"]:
        if not isinstance(item, dict) or not isinstance(item.get("id"), str) or not TASK_ID.fullmatch(item["id"]):
            raise CheckError("each task entry must carry a valid id")
        tid = item["id"]
        if tid in statuses:
            raise CheckError(f"duplicate task id in task status file: {tid}")
        status = item.get("lastRunStatus")
        if status is not None and not isinstance(status, str):
            raise CheckError(f"invalid lastRunStatus for task {tid}")
        statuses[tid] = status
    return statuses


def check_home(home_dir, now, task_statuses=None):
    home = Path(home_dir)
    manifest = load_json(home / "loops.json")
    if not isinstance(manifest, dict) or manifest.keys() != {"schema", "loops"}:
        raise CheckError("loops.json must contain only schema and loops")
    if manifest["schema"] != "openwiz.home.v1" or not isinstance(manifest["loops"], dict):
        raise CheckError("loops.json must use schema openwiz.home.v1")
    statuses = task_statuses or {}
    late = []
    for loop_id in sorted(manifest["loops"]):
        if not isinstance(loop_id, str) or not LOOP_ID.fullmatch(loop_id):
            raise CheckError(f"invalid loop id: {loop_id!r}")
        entry = manifest["loops"][loop_id]
        if not isinstance(entry, dict) or entry.keys() != {"task_id", "schedule", "path", "sha256"}:
            raise CheckError(f"invalid manifest entry for {loop_id}")
        if not isinstance(entry["task_id"], str) or not TASK_ID.fullmatch(entry["task_id"]):
            raise CheckError(f"invalid task_id for {loop_id}")
        validate_loop_path(entry["path"])
        if not isinstance(entry["sha256"], str) or not SHA256.fullmatch(entry["sha256"]):
            raise CheckError(f"invalid sha256 for {loop_id}")
        kind, parsed = parse_schedule(entry["schedule"])
        if loop_id == SELF_LOOP_ID:
            continue
        last_completed = read_last_completed(home / loop_id / "ok.log", loop_id, now)
        run_status = statuses.get(entry["task_id"])
        if kind == "interval":
            is_overdue = is_late(now, last_completed, parsed, last_run_status=run_status)
        elif kind == "fixed_time":
            due_at = latest_fixed_due(now, parsed)
            is_overdue = (run_status == "failed") if due_at is None else is_late(
                now, last_completed, due_at, last_run_status=run_status
            )
        elif kind == "once":
            is_overdue = (run_status == "failed") if parsed > now else is_late(
                now, last_completed, parsed, last_run_status=run_status
            )
        else:
            is_overdue = run_status == "failed"
        if is_overdue:
            stamp = last_completed.strftime("%Y-%m-%dT%H:%M:%SZ") if last_completed is not None else "never"
            late.append(f"late {loop_id} {stamp}")
    return late


def main(argv=None):
    parser = argparse.ArgumentParser(description="Check home loop ok.log freshness from local files only.")
    parser.add_argument("--home", default=".openwiz/home", help="Path to the .openwiz/home directory")
    parser.add_argument("--now", default=None, help="Observation time in UTC (YYYY-MM-DDTHH:MM:SSZ)")
    parser.add_argument("--task-status", default=None, help="Optional local JSON file of task statuses")
    args = parser.parse_args(argv)
    try:
        now = parse_utc(args.now) if args.now is not None else datetime.now(timezone.utc).replace(microsecond=0)
        statuses = load_task_statuses(args.task_status)
        for line in check_home(args.home, now, statuses):
            print(line)
        return 0
    except CheckError as exc:
        print(f"home-watchdog: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
