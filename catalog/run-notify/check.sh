#!/bin/sh
exec python3 -I - <<'PY'
import hashlib
import json
import os
from pathlib import Path
import re
import signal
import stat
import subprocess
import sys
import tempfile

REPO_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9-]{0,38}/[A-Za-z0-9._-]{1,100}$")
SPEC_RE = re.compile(r"^[1-9][0-9]{0,9}$")
UTC_RE = re.compile(r"^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$")

AGENT_STATES = frozenset(("working", "asking", "done", "stopped", "unknown"))
REVIEW_STATES = frozenset(("reviewing", "approved", "caught", "changes_requested", "given_up", "stopped", "unknown"))
TICKET_OUTCOMES = frozenset(("merged", "in_review", "changes_requested", "building", "not_started", "unknown"))
AGENT_OUTCOMES = frozenset(("merged", "in_review", "changes_requested", "building", "stopped", "approved", "caught", "reviewing", "given_up", "unknown"))
COST_STATES = frozenset(("metered", "unmetered"))
KIND_ORDER = {"agent": 0, "review": 1, "cost": 2, "merged": 3}


def unique_object(pairs):
    out = {}
    for key, value in pairs:
        if key in out:
            raise ValueError(f"duplicate key {key}")
        out[key] = value
    return out


def reject_constant(value):
    raise ValueError(f"disallowed JSON constant {value}")


def fail(message):
    sys.stderr.write(f"run-notify: {message}\n")
    sys.exit(2)


def single_line_env(name):
    value = os.environ.get(name)
    if value is None or any(ch in value for ch in ("\n", "\r", "\x00")):
        fail(f"invalid parameter {name}")
    return value


def validate_feed_path(raw):
    if not raw or not raw.startswith("/") or raw.endswith("/"):
        fail("feed must be an absolute file path")
    path = Path(raw)
    if ".." in path.parts or not path.name or path.parent == path:
        fail("feed must be an absolute file path without traversal")
    return path


def read_receipt(repo, spec_str, spec_int):
    try:
        run = subprocess.run(
            ["openwiz", "receipt", spec_str, "--json"],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            timeout=30,
        )
    except (OSError, subprocess.TimeoutExpired):
        fail("openwiz receipt failed or timed out")
    if run.returncode != 0 or not run.stdout.strip():
        fail(f"openwiz receipt exited {run.returncode}")
    try:
        doc = json.loads(run.stdout, object_pairs_hook=unique_object, parse_constant=reject_constant)
    except ValueError:
        fail("openwiz receipt returned invalid JSON")
    if not isinstance(doc, dict):
        fail("openwiz receipt root must be an object")
    if doc.get("schema") != "openwiz.receipt.v1" or doc.get("kind") != "receipt":
        fail("unexpected receipt schema")
    as_of = doc.get("as_of")
    if not isinstance(as_of, str) or not UTC_RE.fullmatch(as_of):
        fail("invalid receipt timestamp")
    if doc.get("repository") != repo:
        fail("receipt repository does not match configured repo")
    if type(doc.get("spec")) is not int or doc.get("spec") != spec_int:
        fail("receipt spec does not match configured spec")
    coverage = doc.get("coverage")
    if not isinstance(coverage, dict) or coverage.get("state") != "complete":
        fail("receipt coverage is incomplete")
    tickets = doc.get("tickets")
    agents = doc.get("agents")
    if not isinstance(tickets, list) or not isinstance(agents, list):
        fail("receipt tickets and agents must be arrays")
    return as_of, tickets, agents


def project_facts(tickets, agents):
    ticket_rows = {}
    for row in tickets:
        if not isinstance(row, dict):
            fail("invalid ticket row")
        num = row.get("ticket")
        if type(num) is not int or num < 1:
            fail("invalid ticket number")
        if num in ticket_rows:
            fail(f"duplicate ticket {num} in receipt")
        outcome = row.get("outcome")
        if outcome not in TICKET_OUTCOMES:
            fail("invalid ticket outcome")
        cost = row.get("cost")
        if not isinstance(cost, dict) or cost.get("state") not in COST_STATES:
            fail("invalid ticket cost state")
        ticket_rows[num] = (outcome, cost["state"])

    builders = {}
    reviewers = {}
    for idx, row in enumerate(agents):
        if not isinstance(row, dict):
            fail("invalid agent row")
        num = row.get("ticket")
        if type(num) is not int or num < 1:
            fail("invalid agent ticket number")
        role = row.get("role")
        state = row.get("state")
        outcome = row.get("outcome")
        if role not in ("builder", "reviewer", "unknown"):
            fail("invalid agent role")
        if state not in AGENT_STATES or outcome not in AGENT_OUTCOMES:
            fail("invalid agent state or outcome")
        stamp = (row.get("last_step_at") or "", row.get("started_at") or "", idx)
        if role == "reviewer":
            if outcome not in REVIEW_STATES:
                fail("invalid reviewer outcome")
            prev = reviewers.get(num)
            if prev is None or stamp >= prev[0]:
                reviewers[num] = (stamp, outcome)
        else:
            prev = builders.get(num)
            if prev is None or stamp >= prev[0]:
                builders[num] = (stamp, state)

    all_tickets = sorted(set(ticket_rows) | set(builders) | set(reviewers))
    facts = {}
    for num in all_tickets:
        if num in builders:
            facts[(num, "agent")] = builders[num][1]
        if num in reviewers:
            facts[(num, "review")] = reviewers[num][1]
        elif num in ticket_rows:
            t_outcome = ticket_rows[num][0]
            if t_outcome == "in_review":
                facts[(num, "review")] = "reviewing"
            elif t_outcome == "changes_requested":
                facts[(num, "review")] = "changes_requested"
        if num in ticket_rows:
            t_outcome, c_state = ticket_rows[num]
            facts[(num, "cost")] = c_state
            if t_outcome == "merged":
                facts[(num, "merged")] = "merged"
    return facts


def ensure_private_dir(path, uid):
    try:
        if os.path.lexists(path):
            st = os.lstat(path)
            if not stat.S_ISDIR(st.st_mode) or st.st_uid != uid:
                fail("feed directory must be a user-owned directory")
            os.chmod(path, 0o700)
            return
        if not os.path.lexists(path.parent):
            ensure_private_dir(path.parent, uid)
        os.mkdir(path, 0o700)
        os.chmod(path, 0o700)
    except OSError:
        fail("cannot create or secure feed directory")


def snapshot_path_for(feed_path, repo, spec_str):
    digest = hashlib.sha256(f"{repo}\0{spec_str}".encode("utf-8")).hexdigest()[:16]
    return feed_path.parent / f".{feed_path.name}.{digest}.snapshot.json"


def load_snapshot(snap_path, repo, spec_int, uid):
    if not os.path.lexists(snap_path):
        return {}
    try:
        st = os.lstat(snap_path)
    except OSError:
        fail("snapshot unreadable")
    if not stat.S_ISREG(st.st_mode) or st.st_uid != uid:
        fail("snapshot must be a user-owned regular file")
    try:
        fd = os.open(snap_path, os.O_RDONLY | os.O_NOFOLLOW)
        try:
            fst = os.fstat(fd)
            if (fst.st_dev, fst.st_ino) != (st.st_dev, st.st_ino):
                fail("snapshot changed during read")
            with os.fdopen(fd, "r", encoding="utf-8") as handle:
                fd = -1
                data = json.load(handle, object_pairs_hook=unique_object, parse_constant=reject_constant)
        finally:
            if fd >= 0:
                os.close(fd)
    except (OSError, ValueError):
        fail("snapshot corrupt or unreadable")
    if (
        not isinstance(data, dict)
        or data.get("schema") != "openwiz.run-summary-snapshot.v1"
        or data.get("repo") != repo
        or data.get("spec") != spec_int
        or not isinstance(data.get("facts"), dict)
    ):
        fail("snapshot schema invalid")
    facts = data["facts"]
    if not all(isinstance(k, str) and isinstance(v, str) for k, v in facts.items()):
        fail("snapshot facts invalid")
    return facts


def fsync_dir(directory):
    try:
        fd = os.open(directory, os.O_RDONLY)
        try:
            os.fsync(fd)
        finally:
            os.close(fd)
    except OSError:
        fail("failed syncing feed directory")


def append_feed(feed_path, lines, uid):
    ensure_private_dir(feed_path.parent, uid)
    flags = os.O_WRONLY | os.O_CREAT | os.O_APPEND | os.O_NOFOLLOW
    try:
        fd = os.open(feed_path, flags, 0o600)
    except OSError:
        fail("cannot open feed file safely")
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode) or st.st_uid != uid:
            fail("feed must be a user-owned regular file")
        os.fchmod(fd, 0o600)
        payload = ("\n".join(lines) + "\n").encode("utf-8")
        view = memoryview(payload)
        written = 0
        while written < len(payload):
            written += os.write(fd, view[written:])
        os.fsync(fd)
    except OSError:
        fail("failed writing feed file")
    finally:
        os.close(fd)
    fsync_dir(feed_path.parent)


def save_snapshot(snap_path, repo, spec_int, facts):
    body = json.dumps(
        {
            "schema": "openwiz.run-summary-snapshot.v1",
            "repo": repo,
            "spec": spec_int,
            "facts": {f"{t}:{k}": v for (t, k), v in facts.items()},
        },
        sort_keys=True,
        separators=(",", ":"),
    ).encode("utf-8") + b"\n"
    fd, tmp_name = tempfile.mkstemp(prefix=".snap-", dir=snap_path.parent)
    try:
        os.fchmod(fd, 0o600)
        view = memoryview(body)
        written = 0
        while written < len(body):
            written += os.write(fd, view[written:])
        os.fsync(fd)
        os.close(fd)
        fd = -1
        os.replace(tmp_name, snap_path)
        fsync_dir(snap_path.parent)
    except OSError:
        if fd >= 0:
            os.close(fd)
        try:
            os.unlink(tmp_name)
        except OSError:
            pass
        fail("failed saving snapshot")


def check_hook(hook, uid):
    if not hook.startswith("/") or ".." in Path(hook).parts:
        return "not-absolute"
    try:
        st = os.lstat(hook)
    except FileNotFoundError:
        return "missing"
    except OSError:
        return "not-regular"
    if not stat.S_ISREG(st.st_mode):
        return "not-regular"
    try:
        fd = os.open(hook, os.O_RDONLY | os.O_NOFOLLOW)
    except OSError:
        return "not-regular"
    try:
        fst = os.fstat(fd)
    finally:
        os.close(fd)
    if (fst.st_dev, fst.st_ino) != (st.st_dev, st.st_ino) or not stat.S_ISREG(fst.st_mode):
        return "not-regular"
    if fst.st_uid != uid:
        return "wrong-owner"
    if fst.st_mode & 0o002:
        return "world-writable"
    if fst.st_mode & 0o020:
        return "group-writable"
    if not (fst.st_mode & 0o100):
        return "not-executable"
    return None


def make_line(as_of, repo, spec_int, ticket, kind, state):
    return json.dumps(
        {
            "schema": "openwiz.run-summary.v1",
            "at": as_of,
            "repo": repo,
            "spec": spec_int,
            "ticket": ticket,
            "kind": kind,
            "state": state,
        },
        separators=(",", ":"),
    )


def run_hook(hook, home, lines):
    payload = ("\n".join(lines) + "\n").encode("utf-8")
    proc = subprocess.Popen(
        [
            "env",
            "-i",
            "PATH=/usr/bin:/bin",
            f"HOME={home}",
            "LANG=C.UTF-8",
            "timeout",
            "10",
            hook,
        ],
        stdin=subprocess.PIPE,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        start_new_session=True,
    )
    try:
        proc.communicate(input=payload, timeout=15)
    except subprocess.TimeoutExpired:
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        proc.wait()
        fail("hook timed out after 10s")
    if proc.returncode == 124:
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        fail("hook timed out after 10s")
    if proc.returncode != 0:
        fail(f"hook exited {proc.returncode}")


def main():
    home = os.environ.get("HOME", "")
    if not home.startswith("/") or any(ch in home for ch in ("\n", "\r", "\x00")):
        fail("HOME must be an absolute path")
    repo = single_line_env("WIZLOOP_PARAM_REPO")
    spec_str = single_line_env("WIZLOOP_PARAM_SPEC")
    feed_raw = single_line_env("WIZLOOP_PARAM_FEED")
    hook = single_line_env("WIZLOOP_PARAM_HOOK")

    if not REPO_RE.fullmatch(repo):
        fail("repo must be owner/name")
    if not SPEC_RE.fullmatch(spec_str):
        fail("spec must be a positive integer")
    spec_int = int(spec_str)
    feed_path = validate_feed_path(feed_raw)

    as_of, tickets, agents = read_receipt(repo, spec_str, spec_int)
    facts = project_facts(tickets, agents)

    uid = os.geteuid()
    snap_path = snapshot_path_for(feed_path, repo, spec_str)
    prev = load_snapshot(snap_path, repo, spec_int, uid)

    ordered = sorted(facts.items(), key=lambda item: (item[0][0], KIND_ORDER[item[0][1]]))
    new_lines = [
        make_line(as_of, repo, spec_int, ticket, kind, state)
        for (ticket, kind), state in ordered
        if prev.get(f"{ticket}:{kind}") != state
    ]
    if not new_lines:
        return

    if hook:
        refusal = check_hook(hook, uid)
        if refusal is not None:
            refused_line = make_line(as_of, repo, spec_int, 0, "notify-refused", refusal)
            append_feed(feed_path, [*new_lines, refused_line], uid)
            save_snapshot(snap_path, repo, spec_int, facts)
            return

    append_feed(feed_path, new_lines, uid)
    save_snapshot(snap_path, repo, spec_int, facts)

    if hook:
        run_hook(hook, home, new_lines)


if __name__ == "__main__":
    main()
PY
