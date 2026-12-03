#!/usr/bin/env python3
import datetime
import json
import os
from pathlib import Path
import posixpath
import re
import subprocess
import sys
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

root = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else os.path.join(os.path.dirname(__file__), ".."))
openwiz = os.environ.get("OPENWIZ", "openwiz")
fixtures = os.path.join(root, "format", "fixtures")
problems = []


def validate(path, catalog=False):
    args = [openwiz, "loop", "validate", "--json"] + (["--catalog"] if catalog else []) + ["--", path]
    run = subprocess.run(args, cwd=root, capture_output=True, text=True)
    try:
        report = json.loads(run.stdout)
    except ValueError:
        report = None
    if run.returncode not in (0, 5) or not isinstance(report, dict) or report.get("exit_code") != run.returncode:
        problems.append("%s: openwiz exited %d with no validate report: %s" % (path, run.returncode, (run.stderr or run.stdout).strip()))
        return run.returncode, None
    return run.returncode, report


def refusals(items, with_file=False):
    keys = ("file", "code", "field", "message") if with_file else ("code", "field", "message")
    return [{k: os.path.basename(r[k]) if k == "file" else r[k] for k in keys} for r in items]


OUTCOME_MESSAGES = {
    "encoding": "must be UTF-8 with LF line ends, no byte order mark and no NUL",
    "frontmatter-start": "must start with a line of exactly ---",
    "frontmatter-end": "frontmatter has no closing line of exactly ---",
    "line-syntax": 'must be "key: value" with one JSON value',
    "json": "value is not one JSON value",
    "duplicate-key": "contains a repeated key",
    "unknown-field": "is not a setting of outcome v1",
    "missing-field": "is required",
    "bad-id": "must contain only lowercase ASCII letters, digits and hyphens",
    "id-filename": "must match the file name without .md",
    "bad-claim": "must be one plain sentence on one line",
    "bad-proof": "must be an object",
    "bad-proof-run": "must be a nonblank command on one line, with no NUL",
    "bad-timeout": "must be an integer from 1 to 600 seconds",
    "bad-allowed-paths": "must be a non-empty array of repository-relative files or folders",
    "bad-cadence": "must be an object",
    "bad-cron": "must be five cron fields: minute hour day-of-month month day-of-week",
    "cadence-too-frequent": "must select only one minute of each hour",
    "bad-timezone": "must be UTC or an IANA zone such as Area/City",
    "bad-enabled": "must be true or false",
    "bad-secrets": "must be an array of key names, never all or a value",
    "bad-secret": "each item must be an environment variable name",
    "duplicate-secret": "must name each key only once",
}
OUTCOME_REQUIRED = ("id", "proof", "allowed_paths", "cadence", "enabled")
CRON_LIMITS = ((0, 59), (0, 23), (1, 31), (1, 12), (0, 6))
CRON_ITEM = re.compile(r"(\*|0|[1-9][0-9]*)(?:-(0|[1-9][0-9]*))?(?:/([1-9][0-9]*))?")


class DuplicateOutcomeKey(ValueError):
    pass


def outcome_object(pairs):
    result = dict(pairs)
    if len(result) != len(pairs):
        raise DuplicateOutcomeKey()
    return result


def reject_json_constant(value):
    raise ValueError(value)


def outcome_refusal(code, field):
    return {"code": code, "field": field, "message": OUTCOME_MESSAGES[code]}


def outcome_refused(*items):
    return {"result": "refused", "refusals": list(items)}


def outcome_lines(path):
    text = path.read_bytes().decode("utf-8")
    if text.startswith("\ufeff") or "\x00" in text or "\r" in text:
        raise UnicodeError()
    return text.split("\n")


def outcome_read_settings(lines):
    settings = {}
    errors = []
    for number, line in enumerate(lines, 2):
        match = re.fullmatch(r"([a-z][a-z0-9_]*): (\S(?:.*\S)?)", line)
        if match is None:
            errors.append(outcome_refusal("line-syntax", f"line {number}"))
            continue
        key, value = match.groups()
        try:
            if key in settings:
                raise DuplicateOutcomeKey()
            settings[key] = json.loads(
                value, object_pairs_hook=outcome_object, parse_constant=reject_json_constant
            )
        except DuplicateOutcomeKey:
            errors.append(outcome_refusal("duplicate-key", key))
        except (ValueError, RecursionError):
            errors.append(outcome_refusal("json", key))
    return settings, errors


def outcome_shape(value, required, optional=(), field=""):
    errors = [
        outcome_refusal("unknown-field", field + key)
        for key in value if key not in required and key not in optional
    ]
    errors.extend(
        outcome_refusal("missing-field", field + key)
        for key in required if key not in value
    )
    return errors


def cron_field(field, low, high):
    selected = set()
    for item in field.split(","):
        match = CRON_ITEM.fullmatch(item)
        if match is None:
            return None
        start, stop, step = match.groups()
        if start == "*":
            if stop is not None or (step is None and field != "*"):
                return None
            first, last = low, high
        else:
            if len(start) > 2 or (stop is not None and len(stop) > 2):
                return None
            first = int(start)
            last = int(stop) if stop is not None else (high if step else first)
            if not low <= first <= last <= high:
                return None
        stride = 1 if step is None else (int(step) if len(step) <= 2 else high + 1)
        selected.update(range(first, last + 1, stride))
    return selected


def outcome_cron(value):
    if not isinstance(value, str):
        return "bad-cron"
    fields = value.split(" ")
    if len(fields) != len(CRON_LIMITS):
        return "bad-cron"
    minutes, *other_fields = [cron_field(field, *limits) for field, limits in zip(fields, CRON_LIMITS)]
    if minutes is None or any(field is None for field in other_fields):
        return "bad-cron"
    if len(minutes) > 1:
        return "cadence-too-frequent"
    return None


def outcome_timezone(value):
    if not isinstance(value, str) or not re.fullmatch(
        r"UTC|[A-Za-z][A-Za-z0-9_+-]*(/[A-Za-z0-9_+-]+)+", value
    ):
        return False
    if value == "UTC":
        return True
    try:
        ZoneInfo(value)
    except ZoneInfoNotFoundError:
        return False
    return True


def outcome_relative_path(value):
    if not isinstance(value, str) or re.search(r"[\\\x00-\x1f\x7f]|^[A-Za-z]:", value):
        return False
    return all(part not in ("", ".", "..") for part in value.removesuffix("/").split("/"))


def outcome_proof_errors(proof):
    if not isinstance(proof, dict):
        return [outcome_refusal("bad-proof", "proof")]
    errors = outcome_shape(proof, ("run", "timeout"), field="proof.")
    if "run" in proof:
        run = proof["run"]
        if not isinstance(run, str) or not run.strip() or re.search(r"[\r\n\x00]", run):
            errors.append(outcome_refusal("bad-proof-run", "proof.run"))
    if "timeout" in proof:
        timeout = proof["timeout"]
        if type(timeout) is not int or not 1 <= timeout <= 600:
            errors.append(outcome_refusal("bad-timeout", "proof.timeout"))
    return errors


def outcome_cadence_errors(cadence):
    if not isinstance(cadence, dict):
        return [outcome_refusal("bad-cadence", "cadence")]
    errors = outcome_shape(cadence, ("cron", "timezone"), field="cadence.")
    if "cron" in cadence:
        code = outcome_cron(cadence["cron"])
        if code:
            errors.append(outcome_refusal(code, "cadence.cron"))
    if "timezone" in cadence and not outcome_timezone(cadence["timezone"]):
        errors.append(outcome_refusal("bad-timezone", "cadence.timezone"))
    return errors


def outcome_secret_error(value):
    if not isinstance(value, list):
        return "bad-secrets"
    if any(not isinstance(name, str) or not re.fullmatch(r"[A-Z][A-Z0-9_]*", name) for name in value):
        return "bad-secret"
    if len(set(value)) != len(value):
        return "duplicate-secret"
    return None


def outcome_field_errors(path, settings):
    errors = outcome_shape(settings, OUTCOME_REQUIRED, ("secrets",))
    for key, value in settings.items():
        if key == "id":
            if not isinstance(value, str) or not re.fullmatch(r"[a-z0-9-]+", value):
                errors.append(outcome_refusal("bad-id", key))
            elif path.name != value + ".md":
                errors.append(outcome_refusal("id-filename", key))
        elif key == "proof":
            errors.extend(outcome_proof_errors(value))
        elif key == "allowed_paths":
            if not isinstance(value, list) or not value or not all(map(outcome_relative_path, value)):
                errors.append(outcome_refusal("bad-allowed-paths", key))
        elif key == "cadence":
            errors.extend(outcome_cadence_errors(value))
        elif key == "enabled" and type(value) is not bool:
            errors.append(outcome_refusal("bad-enabled", key))
        elif key == "secrets":
            code = outcome_secret_error(value)
            if code:
                errors.append(outcome_refusal(code, key))
    return errors


def validate_outcome(path):
    try:
        lines = outcome_lines(path)
    except UnicodeError:
        return outcome_refused(outcome_refusal("encoding", "file"))
    if lines[0] != "---":
        return outcome_refused(outcome_refusal("frontmatter-start", "file"))
    try:
        end = lines.index("---", 1)
    except ValueError:
        return outcome_refused(outcome_refusal("frontmatter-end", "file"))
    settings, errors = outcome_read_settings(lines[1:end])
    if errors:
        return outcome_refused(*errors)
    errors = outcome_field_errors(path, settings)
    claim = "\n".join(lines[end + 1:]).strip()
    if (
        len(claim.splitlines()) != 1
        or not re.search(r"[^\W_]", claim)
        or not claim.endswith((".", "!", "?"))
        or re.search(r"[.!?]\s", claim)
    ):
        errors.append(outcome_refusal("bad-claim", "claim"))
    if errors:
        return outcome_refused(*errors)
    return {"result": "valid", "parsed": {"secrets": [], **settings, "claim": claim}}


def outcome_proof_result(exit_code, stdout):
    if exit_code == 0:
        return {"result": "holds"}
    if exit_code == 1:
        return {"result": "broken", "evidence": stdout}
    if exit_code == 3:
        return {"result": "unproved", "reason": stdout}
    reason = "proof timed out" if exit_code is None else f"proof exited {exit_code}"
    return {"result": "unproved", "reason": reason}


def validate_outcome_fixtures(directory):
    label = "format/fixtures/outcome"
    manifest = directory / "expected.json"
    suite = json.loads(manifest.read_text(encoding="utf-8"), object_pairs_hook=outcome_object)
    expected = suite["fixtures"]
    on_disk = {
        path.relative_to(directory).as_posix()
        for path in directory.rglob("*")
        if path.is_file() and path != manifest
    }
    for name in sorted(on_disk - expected.keys()):
        problems.append(f"{label}/{name}: not listed in expected.json, so never checked")
    for name in sorted(expected.keys() - on_disk):
        problems.append(f"{label}/{name}: listed in expected.json but not found")
    for name in sorted(expected.keys() & on_disk):
        got = validate_outcome(directory / name)
        if got != expected[name]:
            problems.append(f"{label}/{name}: {json.dumps(got)}, expected {json.dumps(expected[name])}")
    for case in suite["proof_results"]:
        got = outcome_proof_result(case["exit"], case["stdout"])
        if got != case["want"]:
            problems.append(f"{label}: proof exit {case['exit']}: {got}, expected {case['want']}")
    return len(expected), len(suite["proof_results"])


code, report = validate("catalog", catalog=True)
if report is not None:
    if not report["files"]:
        problems.append("catalog: no loop files read")
    for f in report["files"]:
        for r in f["refusals"]:
            problems.append("%s: %s: %s (%s)" % (f["file"], r["field"], r["message"], r["code"]))
    for r in report["folder_refusals"]:
        problems.append("%s: %s: %s (%s)" % (r["file"], r["field"], r["message"], r["code"]))
    if code != 0 and not problems:
        problems.append("catalog: openwiz exited %d with no refusal" % code)

expected = json.load(open(os.path.join(fixtures, "expected.json"), encoding="utf-8"))["fixtures"]
on_disk = set()
for kind in ("valid", "invalid"):
    for name in os.listdir(os.path.join(fixtures, kind)):
        if name.endswith(".md"):
            on_disk.add("%s/%s" % (kind, name))
for kind in ("invalid-folder", "catalog"):
    folders = [""] if kind == "catalog" else sorted(os.listdir(os.path.join(fixtures, kind)))
    for folder in folders:
        base = "/".join(p for p in (kind, folder) if p)
        on_disk.add(base + "/")
        for name in os.listdir(os.path.join(fixtures, base)):
            if name.endswith(".md") and name != "README.md":
                on_disk.add("%s/%s" % (base, name))
for name in sorted(on_disk - set(expected)):
    problems.append("format/fixtures/%s: not listed in expected.json, so never checked" % name)
for name in sorted(set(expected) - on_disk):
    problems.append("format/fixtures/%s: listed in expected.json but not found" % name)

for name in sorted(set(expected) & on_disk):
    want = expected[name]
    path = "format/fixtures/" + name
    folder = name.endswith("/")
    code, report = validate(path, catalog=want.get("read_as") == "catalog")
    if report is None:
        continue
    want_code = 0 if want["result"] == "valid" else 5
    if folder:
        got = refusals(report["folder_refusals"], with_file=True)
        if any(f["refusals"] for f in report["files"]):
            got = got + [dict(r, file=os.path.basename(f["file"])) for f in report["files"] for r in refusals(f["refusals"])]
    else:
        got = refusals(report["files"][0]["refusals"]) + refusals(report["folder_refusals"])
        if report["files"][0]["result"] != want["result"]:
            problems.append("%s: %s, expected %s" % (path, report["files"][0]["result"], want["result"]))
    if got != want.get("refusals", []):
        problems.append("%s: refusals %s, expected %s" % (path, json.dumps(got), json.dumps(want.get("refusals", []))))
    if code != want_code:
        problems.append("%s: openwiz exited %d, expected %d" % (path, code, want_code))

T3_MARKER = re.compile(r"^(.*) \[wizloop:([a-z0-9][a-z0-9-]{0,63})\]$")
T3_NUMBER = re.compile(r"^(0|[1-9][0-9]*)$")
T3_STEP = re.compile(r"^\*/([1-9][0-9]*)$")
T3_TEMPLATE_PART = re.compile(r"<(id|file|timeout|command|ok|body)>")


def read_loop(path):
    lines = open(path, encoding="utf-8").read().split("\n")
    end = lines.index("---", 1)
    fields = {}
    for line in lines[1:end]:
        key, value = line.split(": ", 1)
        fields[key] = json.loads(value)
    return fields, "\n".join(lines[end + 1:])


def read_rules(path):
    sections = {}
    heading = None
    block = None
    for line in open(path, encoding="utf-8").read().split("\n"):
        if block is not None:
            if line == "```":
                sections[heading]["blocks"].append("\n".join(block))
                block = None
            else:
                block.append(line)
        elif line.startswith("```"):
            block = []
        elif line.startswith("#"):
            heading = line.lstrip("#").strip().replace("`", "")
            sections.setdefault(heading, {"rows": [], "blocks": []})
        elif heading is not None and line.startswith("| ") and not line.startswith("| ---"):
            sections[heading]["rows"].append([unquote(c.strip()) for c in line.strip()[2:-2].split(" | ")])
    return sections


def unquote(cell):
    return cell[1:-1] if len(cell) > 1 and cell[0] == "`" and cell[-1] == "`" else cell


def section(rules, name, rows=True):
    found = rules.get(name)
    if found is None or not (found["rows"] if rows else found["blocks"]):
        problems.append("adapters/t3.v1.md: no %s under the heading \"%s\"" % ("table" if rows else "text block", name))
        return None
    return found["rows"][1:] if rows else found["blocks"][0]


def t3_marker(title):
    match = T3_MARKER.match(title)
    return match.group(2) if match else None


def t3_derived_id(title):
    derived = re.sub(r"[^a-z0-9]+", "-", title.lower()).strip("-")[:64]
    return derived.rstrip("-")


def t3_instant(text):
    return datetime.datetime.fromisoformat(text.replace("Z", "+00:00"))


def t3_quote(value):
    return str(value) if isinstance(value, int) else "'" + value.replace("'", "'\\''") + "'"


def t3_weekdays(field):
    days = set()
    for item in field.split(","):
        bounds = item.split("-")
        if len(bounds) > 2 or not all(T3_NUMBER.match(b) for b in bounds):
            return None
        days.update(range(int(bounds[0]), int(bounds[-1]) + 1))
    return sorted(days)


def t3_cron(cron, zone, server_zone):
    minute, hour, day, month, weekday = cron.split(" ")
    if day != "*" or month != "*":
        return None, "t3-cron"
    if weekday == "*":
        step = T3_STEP.match(minute)
        if step and hour == "*" and int(step.group(1)) < 60 and 60 % int(step.group(1)) == 0:
            return {"type": "interval", "everyMs": int(step.group(1)) * 60000}, None
        step = T3_STEP.match(hour)
        every = int(step.group(1)) if step else 1 if hour == "*" else None
        if T3_NUMBER.match(minute) and every is not None and every < 24 and 24 % every == 0:
            return {"type": "interval", "everyMs": every * 3600000}, None
    days = None if weekday == "*" else t3_weekdays(weekday)
    if not (T3_NUMBER.match(minute) and T3_NUMBER.match(hour)) or (weekday != "*" and days is None):
        return None, "t3-cron"
    if zone != server_zone:
        return None, "t3-timezone"
    schedule = {"type": "fixed_time", "timeOfDay": "%02d:%02d" % (int(hour), int(minute))}
    if days is not None:
        schedule["weekdays"] = days
    return schedule, None


def t3_same_schedule(a, b):
    if a["type"] != b["type"]:
        return False
    if a["type"] == "interval":
        return a["everyMs"] == b["everyMs"]
    if a["type"] == "once":
        return t3_instant(a["runAt"]) == t3_instant(b["runAt"])
    if a["type"] == "fixed_time":
        def parts(s):
            hour, minute = s["timeOfDay"].split(":")
            days = sorted(set(s.get("weekdays") or []))
            return int(hour), int(minute), [] if len(days) == 7 else days
        return parts(a) == parts(b)
    return True


def t3_render(templates, fields, body, file_rel, check_text, state):
    params = fields.get("params", {})
    for name, value in params.items():
        body = body.replace("{{%s}}" % name, str(value))
    parts = {"id": fields["id"], "file": file_rel, "ok": "%s/%s/ok.log" % (state, fields["id"]), "body": body.rstrip("\n")}
    template = templates["without"]
    if "check" in fields:
        used = sorted(n for n in params if re.search(r"(?<![A-Za-z0-9_])WIZLOOP_PARAM_%s(?![A-Za-z0-9_])" % n.upper(), check_text))
        env = "".join("WIZLOOP_PARAM_%s=%s " % (n.upper(), t3_quote(params[n])) for n in used)
        path = "./" + posixpath.join(posixpath.dirname(file_rel), fields["check"]["run"])
        parts["command"] = ("env " + env if env else "") + check_text.split("\n", 1)[0][2:].strip(" ") + " " + t3_quote(path)
        parts["timeout"] = str(fields["check"]["timeout"])
        template = templates["with"]
    return T3_TEMPLATE_PART.sub(lambda m: parts[m.group(1)], template)


def t3_plan(rules, fields, body, file_rel, check_text, server, tasks):
    found = []

    def refuse(code, field, **parts):
        message = rules["refusals"][code][1]
        for key, value in parts.items():
            message = message.replace("<%s>" % key, value)
        found.append({"code": code, "field": field, "message": message})

    loop_id = fields["id"]
    thread = server["thread"]
    managed = [t for t in tasks if t3_marker(t["title"]) == loop_id]
    unmanaged = [t["scheduledTaskId"] for t in tasks if t3_marker(t["title"]) is None]
    if len(managed) > 1:
        refuse("t3-duplicate-marker", "id", id=loop_id)
    if not managed and any(t3_derived_id(t3_marker_name(t["title"])) == loop_id for t in tasks if t3_marker(t["title"]) is None):
        refuse("t3-unmarked-match", "id")
    bind = fields["thread"] == "same"
    if len(managed) == 1:
        task = managed[0]
        if bind != (task["boundThreadId"] is not None) or task["freshSession"] == bind or (bind and task["boundThreadId"] != thread["id"]):
            refuse("t3-update-thread", "thread")
    trigger = fields["trigger"]
    schedule = None
    if "cron" in trigger:
        schedule, code = t3_cron(trigger["cron"], trigger["timezone"], server["server"].get("timeZone"))
        if code == "t3-cron":
            refuse(code, "trigger.cron")
        elif code:
            refuse(code, "trigger.timezone", zone=server["server"].get("timeZone") or "unknown")
    elif "at" in trigger:
        if t3_instant(trigger["at"]) <= t3_instant(server["now"]):
            refuse("t3-at-past", "trigger.at")
        schedule = {"type": "once", "runAt": trigger["at"]}
    elif "in" in trigger:
        unit = {"m": "minutes", "h": "hours", "d": "days"}[trigger["in"][-1]]
        run_at = t3_instant(server["now"]) + datetime.timedelta(**{unit: int(trigger["in"][:-1])})
        schedule = {"type": "once", "runAt": run_at.strftime("%Y-%m-%dT%H:%M:%SZ")}
    else:
        schedule = {"type": "webhook"}
    if "check" in fields and not check_text.startswith("#!"):
        refuse("t3-check-start", "check.run")
    for key in ("provider", "model", "reasoning"):
        if "agent" in fields and fields["agent"][key] != thread[key]:
            refuse("t3-provider", "agent." + key)
            break
    if isinstance(fields.get("secrets"), list) and fields["secrets"]:
        refuse("t3-secrets", "secrets")
    prompt = None
    if not any(r["code"] == "t3-check-start" for r in found):
        prompt = t3_render(rules["templates"], fields, body, file_rel, check_text, server["state"])
        if schedule == {"type": "webhook"} and "{{" in prompt:
            holders = [n for n in sorted(fields.get("params", {})) if "{{" in str(fields["params"][n])]
            refuse("t3-webhook-prompt", "params." + holders[0] if holders else "check.run" if "{{" in fields.get("check", {}).get("run", "") else "file")
    if found:
        order = list(rules["refusals"])
        return {"refusals": sorted(found, key=lambda r: order.index(r["code"])), "unmanaged": unmanaged}
    title = "%s [wizloop:%s]" % (fields["name"], loop_id)
    if managed:
        task = managed[0]
        change = {}
        if task["title"] != title:
            change["title"] = title
        if task["prompt"] != prompt:
            change["prompt"] = prompt
        if not t3_same_schedule(task["schedule"], schedule):
            change["schedule"] = schedule
        if not change:
            return {"unchanged": task["scheduledTaskId"], "unmanaged": unmanaged}
        return {"schedule_task": dict(scheduledTaskId=task["scheduledTaskId"], **change), "unmanaged": unmanaged}
    task = {"title": title, "prompt": prompt, "schedule": schedule, "bindToCurrentThread": bind, "freshSession": not bind}
    return {"schedule_task": task, "unmanaged": unmanaged}


def t3_marker_name(title):
    match = T3_MARKER.match(title)
    return match.group(1) if match else title


def t3_export(rules, tasks):
    found = []
    template_res = [re.compile("^" + T3_TEMPLATE_PART.sub("(.+?)", re.escape(t).replace("\\<", "<").replace("\\>", ">")) + "$", re.S) for t in rules["templates"].values()]
    for task in tasks:
        loop_id = t3_marker(task["title"])
        if loop_id is None:
            continue
        reasons = []
        if (task["boundThreadId"] is None) != task["freshSession"]:
            reasons.append(("thread", "its thread is neither a fresh session per run nor its bound thread's next turn"))
        every = task["schedule"].get("everyMs")
        if every is not None and not (every % 60000 == 0 and 60 % (every // 60000) == 0 and every < 3600000) and not (every % 3600000 == 0 and 24 % (every // 3600000) == 0 and every < 86400000):
            reasons.append(("schedule", "its interval is not every N minutes or hours that a cron can say"))
        if not any(r.match(task["prompt"]) for r in template_res) or not task["prompt"].startswith("[wizloop:%s] " % loop_id):
            reasons.append(("prompt", "its prompt is not one these rules write"))
        for field, reason in reasons:
            message = rules["refusals"]["t3-export"][1].replace("<reason>", reason)
            found.append({"task": task["scheduledTaskId"], "code": "t3-export", "field": field, "message": message})
    return {"refusals": found}


def t3_summary(result):
    if "refusals" in result:
        return "refused: " + ", ".join("`%s` (`%s`)" % (r["code"], r["field"]) for r in result["refusals"])
    if "unchanged" in result:
        return "unchanged"
    return "update" if "scheduledTaskId" in result["schedule_task"] else "create"


def check_t3():
    fixtures_dir = os.path.join(root, "adapters", "fixtures", "t3")
    rules_path = os.path.join(root, "adapters", "t3.v1.md")
    if not os.path.isdir(fixtures_dir) and not os.path.exists(rules_path):
        return 0
    if not os.path.isdir(fixtures_dir):
        problems.append("adapters/fixtures/t3/: not found, so adapters/t3.v1.md has no fixtures")
        return 0
    cases = sorted(n[:-5] for n in os.listdir(fixtures_dir) if n.endswith(".json") and n != "server.json")
    if not os.path.exists(rules_path):
        problems.append("adapters/t3.v1.md: not found, so the %d cases in adapters/fixtures/t3/ have no rules" % len(cases))
        return 0
    text = read_rules(rules_path)
    refusal_rows = section(text, "Refusals")
    field_rows = section(text, "The schedule_task input")
    case_rows = section(text, "The fixtures")
    templates = {"with": section(text, "The prompt with a check", rows=False), "without": section(text, "The prompt without a check", rows=False)}
    if None in (refusal_rows, field_rows, case_rows) or None in templates.values():
        return 0
    rules = {"refusals": {r[0]: (r[1], r[2]) for r in refusal_rows}, "templates": templates}
    input_fields = {r[0] for r in field_rows}
    table = {r[0]: r[1] for r in case_rows}
    for name in sorted(set(cases) - set(table)):
        problems.append("adapters/fixtures/t3/%s: not in the fixtures table of adapters/t3.v1.md" % name)
    for name in sorted(set(table) - set(cases)):
        problems.append("adapters/t3.v1.md: fixture %s is not in adapters/fixtures/t3/" % name)
    code, report = validate("adapters/fixtures/t3")
    if report is not None:
        for f in report["files"]:
            for r in f["refusals"]:
                problems.append("%s: %s: %s (%s)" % (f["file"], r["field"], r["message"], r["code"]))
        for r in report["folder_refusals"]:
            problems.append("%s: %s: %s (%s)" % (r["file"], r["field"], r["message"], r["code"]))
    server = json.load(open(os.path.join(fixtures_dir, "server.json"), encoding="utf-8"))
    seen = {"codes": set(), "schedules": set(), "triggers": set(), "bind": set(), "results": set()}
    for name in cases:
        want = json.load(open(os.path.join(fixtures_dir, name + ".json"), encoding="utf-8"))
        loop_path = os.path.join(fixtures_dir, name + ".md")
        if os.path.exists(loop_path):
            fields, body = read_loop(loop_path)
            check_text = ""
            if "check" in fields:
                check_text = open(os.path.join(fixtures_dir, fields["check"]["run"]), encoding="utf-8").read()
            got = t3_plan(rules, fields, body, "adapters/fixtures/t3/%s.md" % name, check_text, server, want["list"]["tasks"])
            key = "plan"
        else:
            got = t3_export(rules, want["list"]["tasks"])
            key = "export"
        if json.dumps(got, sort_keys=True) != json.dumps(want.get(key), sort_keys=True):
            problems.append("adapters/fixtures/t3/%s: %s is %s, expected %s" % (name, key, json.dumps(got, sort_keys=True), json.dumps(want.get(key), sort_keys=True)))
        if name in table and table[name] != t3_summary(got):
            problems.append("adapters/t3.v1.md: fixture %s says %s, but its result is %s" % (name, table[name], t3_summary(got)))
        for r in got.get("refusals", []):
            seen["codes"].add(r["code"])
            pattern = re.escape(rules["refusals"][r["code"]][0]).replace("\\<", "<").replace("\\>", ">")
            if not re.match("^" + re.sub(r"<[^>]+>", ".+", pattern) + "$", r["field"]):
                problems.append("adapters/fixtures/t3/%s: %s names field %s, not the rules' %s" % (name, r["code"], r["field"], rules["refusals"][r["code"]][0]))
        seen["results"].add(t3_summary(got).split(":")[0])
        task = got.get("schedule_task")
        if task is not None:
            for field in sorted(set(task) - input_fields):
                problems.append("adapters/fixtures/t3/%s: schedule_task has %s, which the rules' input table does not name" % (name, field))
            if "scheduledTaskId" not in task:
                seen["schedules"].add(task["schedule"]["type"])
                seen["triggers"].add(next(iter(fields["trigger"].keys() - {"timezone"})))
                seen["bind"].add(task["bindToCurrentThread"])
    for code in sorted(set(rules["refusals"]) - seen["codes"]):
        problems.append("adapters/fixtures/t3/: no fixture is refused with %s" % code)
    for kind, need in (("schedules", {"interval", "fixed_time", "once", "webhook"}), ("triggers", {"cron", "at", "in", "webhook"}), ("bind", {True, False}), ("results", {"create", "update", "unchanged", "refused"})):
        for item in sorted(need - seen[kind], key=str):
            problems.append("adapters/fixtures/t3/: no fixture covers %s %s" % (kind, json.dumps(item)))
    return len(cases)


t3_cases = check_t3()
cron_fixtures = Path(root) / "adapters" / "fixtures" / "cron"
if cron_fixtures.is_dir() or (Path(root) / "adapters" / "cron.v1.md").exists():
    code, _ = validate("adapters/fixtures/cron/example.md")
    if code != 0:
        problems.append("adapters/fixtures/cron/example.md: expected a valid loop file")
    if subprocess.run([sys.executable, "-I", str(cron_fixtures / "test_rules.py")], cwd=root).returncode:
        problems.append("adapters/fixtures/cron/: the cron runner rules check failed")
actions_fixtures = Path(root) / "adapters" / "fixtures" / "github-actions"
if actions_fixtures.is_dir() or (Path(root) / "adapters" / "github-actions.v1.md").exists():
    code, _ = validate("adapters/fixtures/github-actions/example.md")
    if code != 0:
        problems.append("adapters/fixtures/github-actions/example.md: expected a valid loop file")
    if subprocess.run([sys.executable, "-I", str(actions_fixtures / "test_rules.py")], cwd=root).returncode:
        problems.append("adapters/fixtures/github-actions/: the GitHub Actions runner rules check failed")
outcome_count, proof_count = validate_outcome_fixtures(Path(fixtures) / "outcome")

for p in problems:
    print("validate: " + p, file=sys.stderr)
if problems:
    sys.exit(1)
print("validate: the catalog and %d fixtures match expected.json" % len(expected))
if t3_cases:
    print("validate: %d T3 runner fixtures match adapters/t3.v1.md" % t3_cases)
print(f"validate: {outcome_count} outcome fixtures and {proof_count} proof results match outcome/expected.json")
