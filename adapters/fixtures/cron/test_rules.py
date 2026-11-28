import calendar
import datetime as dt
import json
from pathlib import Path
import re
import shlex
import subprocess
import tempfile
import unittest

FIXTURES = Path(__file__).resolve().parent
RULES = FIXTURES.parents[1] / "cron.v1.md"
WEEKDAYS = ("Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat")
BOUNDS = ((0, 59), (0, 23), (1, 31), (1, 12), (0, 6))


def block(rules, heading):
    match = re.search(rf"^## {heading}\n\n```text\n(.*?)\n```$", rules, re.M | re.S)
    if match is None:
        raise AssertionError(f"no template under {heading}")
    return match[1]


class Refusal(Exception):
    pass


def values(text, low, high):
    numbers = set()
    for term in text.split(","):
        base, slash, step = term.partition("/")
        if base == "*":
            start, end = low, high
        elif "-" in base:
            start, end = map(int, base.split("-"))
        else:
            start = int(base)
            end = high if slash else start
        stride = (int(step) if len(step) <= 2 else high + 1) if slash else 1
        numbers.update(range(start, end + 1, stride))
    return sorted(numbers)


def recurring(expression, zone):
    source = expression.split()
    minute, hour, day, month, weekday = [values(v, *limits) for v, limits in zip(source, BOUNDS, strict=True)]
    def show(values, at):
        return "*" if source[at] == "*" else ",".join(f"{value:02d}" for value in values)

    time = f"{show(hour, 1)}:{show(minute, 0)}:00 {zone}"
    prefix = f"*-{show(month, 3)}-"
    days = [value for value in day if any(value <= calendar.monthrange(2000, m)[1] for m in month)]
    dates = [f"{prefix}{show(days, 2)} {time}"] if days else []
    if source[4] == "*":
        return dates
    weekdays = ",".join(WEEKDAYS[i] for i in sorted(weekday, key=lambda day: (day - 1) % 7))
    return (dates if source[2] != "*" else []) + [f"{weekdays} {prefix}* {time}"]


def instant(value):
    if re.search(r"\.\d{6}\d*[1-9]\d*(?:Z|[+-]\d\d:\d\d)$", value):
        raise ValueError("sub-microsecond instant")
    return dt.datetime.fromisoformat(value).astimezone(dt.timezone.utc)


def calendar_entries(trigger, kind, now, deadline):
    if kind == "cron":
        return recurring(trigger["cron"], trigger["timezone"])
    if kind == "at":
        at = instant(trigger["at"])
    elif deadline is not None:
        at = instant(deadline)
    else:
        delay = trigger["in"]
        seconds = int(delay[:-1]) * {"m": 60, "h": 3600, "d": 86400}[delay[-1]]
        at = now + dt.timedelta(seconds=seconds)
    if at <= now and deadline is None:
        return []
    time = at.time().isoformat(timespec="microseconds").rstrip("0").rstrip(".") if at.microsecond else at.time().isoformat()
    return [f"{at.date()} {time} UTC"]


def plan(rules, loop, case, project, now):
    runner = case["runner"]
    starter = case.get("starter")
    trigger = case.get("trigger", loop["trigger"])
    kind = next(iter(trigger.keys() - {"timezone"}))
    project = case.get("project", project)
    if not starter or not re.fullmatch(r"t3|harness:[a-z0-9][a-z0-9-]*", starter):
        raise Refusal("cron-starter", "starter")
    if case.get("thread", loop["thread"]) != "new":
        raise Refusal("cron-thread", "thread")
    if not case.get("agent_exact", True):
        raise Refusal("cron-agent", "agent")
    if not case.get("grants_exact", True):
        raise Refusal("cron-secrets", "secrets")
    if kind == "webhook":
        raise Refusal("no-webhook", "trigger.webhook")
    if runner == "cron" and kind in ("at", "in"):
        raise Refusal("cron-once", f"trigger.{kind}")
    if not project.startswith("/") or re.search(r"[\x00-\x1f\x7f]", project):
        raise Refusal("cron-text", "project")
    name = case.get("name", loop["name"])
    parts = dict(id=loop["id"], name=name, project=project, starter=starter)
    if runner == "cron":
        if not case.get("cron_exact", True):
            raise Refusal("cron-expression", "trigger.cron")
        if "%" in project:
            raise Refusal("cron-text", "project")
        if "%" in name:
            raise Refusal("cron-text", "name")
        fields = trigger["cron"].split()
        restricted_days = fields[2] != "*" and fields[4] != "*"
        for i, field in enumerate(fields):
            native_step = not re.search(r"(?:^|,)\d+/|/\d{3}", field)
            if not native_step or (restricted_days and i in (2, 4) and "*" in field):
                fields[i] = ",".join(map(str, values(field, *BOUNDS[i])))
        line = block(rules, "Crontab job").format(**{**parts, "project": shlex.quote(project)}, cron=" ".join(fields))
        prior = case.get("effective_zone", "UTC")
        zone = trigger["timezone"]
        if zone == prior:
            return [line]
        if not prior or not case.get("supports_tz", False):
            raise Refusal("cron-timezone", "trigger.timezone")
        prefix = block(rules, "Crontab time zone")
        return [prefix.format(zone=zone), line, prefix.format(zone=prior)]
    try:
        entries = calendar_entries(trigger, kind, now, case.get("deadline"))
    except (OverflowError, ValueError):
        entries = []
    if not entries:
        raise Refusal("systemd-calendar", f"trigger.{kind}")
    parts.update(name=name.replace("%", "%%"),
                 project=json.dumps(project.replace("%", "%%").replace("$", "$$"), ensure_ascii=False))
    service = block(rules, "User service").format(**parts) + "\n"
    timer = block(rules, "User timer").format(**parts, calendar="\n".join(f"OnCalendar={s}" for s in entries))
    return service, timer + "\n"


def update_crontab(read, write, job):
    try:
        before = read()
    except OSError as error:
        raise Refusal("cron-read", "scheduler") from error
    marker = job.rpartition(" [wizloop:")[2].encode()
    lines = before.splitlines(keepends=True)
    jobs = [i for i, line in enumerate(lines) if re.match(rb"^[ \t]*[0-9*]", line)
            and line.rstrip(b"\n").endswith(b" [wizloop:" + marker)]
    if len(jobs) > 1:
        raise Refusal("cron-marker", "id")
    job = job.encode() + b"\n"
    if not jobs:
        ending = b"\n" if before and not before.endswith(b"\n") else b""
        write(before + ending + job)
    elif lines[jobs[0]] != job:
        lines[jobs[0]] = job
        write(b"".join(lines))


class CronFixtures(unittest.TestCase):
    def test_runner_contract(self):
        self.assertTrue(RULES.is_file(), "adapters/cron.v1.md: not found, so the cron fixtures have no rules")
        rules = RULES.read_text(encoding="utf-8")
        data = json.loads((FIXTURES / "cases.json").read_text(encoding="utf-8"))
        frontmatter = (FIXTURES / "example.md").read_text(encoding="utf-8").split("---\n")[1]
        loop = {key: json.loads(value) for key, value in (line.split(": ", 1) for line in frontmatter.splitlines())}
        now = instant(data["now"])
        refusal_fields = {code: set(re.findall(r"`([^`]+)`", fields))
                          for code, fields in re.findall(r"(?m)^\| `([a-z-]+)` \| (.*?) \|", rules)}
        codes = set()
        for name, case in data["cases"].items():
            with self.subTest(case=name):
                try:
                    result = plan(rules, loop, {"starter": data["starter"], **case}, data["project"], now)
                except Refusal as reason:
                    result = list(reason.args)
                    codes.add(result[0])
                    self.assertIn(result[1], refusal_fields[result[0]])
                if isinstance(case["want"], str):
                    self.assertEqual(result, (data["service"], case["want"]))
                else:
                    self.assertEqual(result, case["want"])
        self.check_retry(data["retry"], data["cases"]["cron-local"]["want"][0])
        for case in ("failed_read", "duplicate"):
            code, field = data["retry"][case]
            codes.add(code)
            self.assertIn(field, refusal_fields[code])
        self.assertEqual(codes, set(refusal_fields))
        self.check_fire(rules, data["fire"])
        self.check_fire_arguments(rules, loop, data, now)

    def check_fire_arguments(self, rules, loop, data, now):
        case = {"runner": "cron", "starter": "harness:synthetic"}
        job, = plan(rules, loop, case, data["project"], now)
        with tempfile.TemporaryDirectory() as directory:
            fake = Path(directory) / "openwiz"
            fake.write_text('#!/bin/sh\nprintf "%s\\n" "$@"\n', encoding="utf-8")
            fake.chmod(0o700)
            run = subprocess.run(["/bin/sh", "-c", job.split(maxsplit=5)[5]],
                                 env={"PATH": directory}, check=True, capture_output=True, text=True)
            self.assertEqual(run.stdout.splitlines(),
                             ["loop", "fire", "syn-digest", "--project", "/tmp/synthetic project",
                              "--starter", "harness:synthetic"])

    def check_retry(self, case, job):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "crontab"
            before, after = case["before"].encode(), case["after"].encode()
            path.write_bytes(before)
            def failed_read():
                raise OSError("synthetic read failure")
            writes = []
            def install(value):
                writes.append(value)
                path.write_bytes(value)
            with self.assertRaises(Refusal) as failed:
                update_crontab(failed_read, install, job)
            self.assertEqual(list(failed.exception.args), case["failed_read"])
            self.assertEqual(path.read_bytes(), before)
            self.assertEqual(writes, [])
            update_crontab(path.read_bytes, install, job)
            update_crontab(path.read_bytes, install, job)
            self.assertEqual(path.read_bytes(), after)
            self.assertEqual(writes, [after])
            with self.assertRaises(Refusal) as duplicate:
                update_crontab(lambda: after + job.encode() + b"\n", install, job)
            self.assertEqual(list(duplicate.exception.args), case["duplicate"])
            self.assertEqual(writes, [after])

    def check_fire(self, rules, cases):
        outcomes = {case: (int(starts), None if record == "-" else record)
                    for case, starts, record in re.findall(r"(?m)^\| (quiet|output|no check|failed) \| ([01]) \| (quiet|ok|-) \|$", rules)}
        for name, case in cases.items():
            with self.subTest(fire=name):
                code = case["exit"]
                if code is None:
                    state = "no check"
                elif code not in (0, 1):
                    state = "failed"
                else:
                    state = "output" if case["stdout"] else "quiet"
                self.assertEqual(outcomes[state], (case["starts"], case["record"]))


if __name__ == "__main__":
    unittest.main(verbosity=2)
