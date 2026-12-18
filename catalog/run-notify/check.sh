#!/bin/sh
exec python3 -I - <<'PY'
import fcntl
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
SNAP_KEY_RE = re.compile(r"^([1-9][0-9]{0,9}):(agent|review|cost|merged)$")
SNAP_ID_RE = re.compile(r"^[0-9a-f]{16}$")

AGENT_STATES = frozenset(("working", "asking", "done", "stopped", "unknown"))
REVIEW_STATES = frozenset(("reviewing", "approved", "caught", "changes_requested", "given_up", "stopped", "unknown"))
TICKET_OUTCOMES = frozenset(("merged", "in_review", "changes_requested", "building", "not_started", "unknown"))
AGENT_OUTCOMES = frozenset(("merged", "in_review", "changes_requested", "building", "stopped", "approved", "caught", "reviewing", "given_up", "unknown"))
COST_STATES = frozenset(("metered", "unmetered"))
KIND_STATES = {
    "agent": AGENT_STATES,
    "review": REVIEW_STATES,
    "cost": COST_STATES,
    "merged": frozenset(("merged",)),
}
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


def kill_group(pid):
    try:
        os.killpg(pid, signal.SIGKILL)
    except ProcessLookupError:
        pass


def read_receipt(repo, spec_str, spec_int):
    try:
        proc = subprocess.Popen(
            ["openwiz", "receipt", spec_str, "--json"],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            start_new_session=True,
        )
    except OSError:
        fail("openwiz receipt failed to start")
    try:
        stdout, _ = proc.communicate(timeout=30)
    except subprocess.TimeoutExpired:
        kill_group(proc.pid)
        proc.wait()
        fail("openwiz receipt timed out")
    if proc.returncode != 0 or not stdout.strip():
        fail(f"openwiz receipt exited {proc.returncode}")
    try:
        doc = json.loads(stdout, object_pairs_hook=unique_object, parse_constant=reject_constant)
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
        try:
            os.mkdir(path, 0o700)
        except FileNotFoundError:
            ensure_private_dir(path.parent, uid)
            try:
                os.mkdir(path, 0o700)
            except FileExistsError:
                pass
        except FileExistsError:
            pass
        st = os.lstat(path)
        if not stat.S_ISDIR(st.st_mode) or st.st_uid != uid:
            fail("feed directory must be a user-owned directory")
        os.chmod(path, 0o700)
    except OSError:
        fail("cannot create or secure feed directory")


def fsync_dir(directory):
    try:
        fd = os.open(directory, os.O_RDONLY)
        try:
            os.fsync(fd)
        finally:
            os.close(fd)
    except OSError:
        fail("failed syncing feed directory")


def write_all(fd, payload):
    view = memoryview(payload)
    written = 0
    while written < len(payload):
        written += os.write(fd, view[written:])


def atomic_write_file(target_path, payload):
    fd, tmp_name = tempfile.mkstemp(prefix=".tmp-", dir=target_path.parent)
    try:
        os.fchmod(fd, 0o600)
        write_all(fd, payload)
        os.fsync(fd)
        os.close(fd)
        fd = -1
        os.replace(tmp_name, target_path)
        fsync_dir(target_path.parent)
    except OSError:
        if fd >= 0:
            os.close(fd)
        try:
            os.unlink(tmp_name)
        except OSError:
            pass
        fail(f"failed writing {target_path.name}")


def snapshot_id_for(repo, spec_str):
    return hashlib.sha256(f"{repo}\0{spec_str}".encode("utf-8")).hexdigest()[:16]


def snapshot_path_for_id(feed_path, snap_id):
    return feed_path.parent / f".{feed_path.name}.{snap_id}.snapshot.json"


def snapshot_path_for(feed_path, repo, spec_str):
    return snapshot_path_for_id(feed_path, snapshot_id_for(repo, spec_str))


def commit_path_for(feed_path):
    return feed_path.parent / f".{feed_path.name}.commit.json"


def lock_path_for(feed_path):
    return feed_path.parent / f".{feed_path.name}.lock"


def acquire_feed_lock(feed_path, uid):
    ensure_private_dir(feed_path.parent, uid)
    lp = lock_path_for(feed_path)
    try:
        fd = os.open(lp, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
    except OSError:
        fail("cannot open feed lock safely")
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode) or st.st_uid != uid:
            fail("feed lock must be a user-owned regular file")
        os.fchmod(fd, 0o600)
        fcntl.flock(fd, fcntl.LOCK_EX)
    except OSError:
        os.close(fd)
        fail("cannot acquire feed lock")
    return fd


def secure_existing_feed(feed_path, uid):
    if not os.path.lexists(feed_path):
        return
    try:
        fd = os.open(feed_path, os.O_RDONLY | os.O_NOFOLLOW)
    except OSError:
        fail("cannot open feed file safely")
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode) or st.st_uid != uid:
            fail("feed must be a user-owned regular file")
        os.fchmod(fd, 0o600)
    except OSError:
        fail("cannot secure feed file")
    finally:
        os.close(fd)


def read_snapshot_file(snap_path, uid):
    if not os.path.lexists(snap_path):
        return None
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
            os.fchmod(fd, 0o600)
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
        or set(data.keys()) != {"schema", "repo", "spec", "gen", "facts"}
        or data.get("schema") != "openwiz.run-summary-snapshot.v1"
        or not isinstance(data.get("repo"), str)
        or not REPO_RE.fullmatch(data["repo"])
        or type(data.get("spec")) is not int
        or data["spec"] < 1
        or type(data.get("gen")) is not int
        or data["gen"] < 1
        or not isinstance(data.get("facts"), dict)
    ):
        fail("snapshot schema invalid")
    facts = data["facts"]
    for key, value in facts.items():
        if not isinstance(key, str) or not isinstance(value, str):
            fail("snapshot facts invalid")
        match = SNAP_KEY_RE.fullmatch(key)
        if match is None or value not in KIND_STATES[match.group(2)]:
            fail("snapshot facts invalid")
    return data["repo"], data["spec"], data["gen"], facts


def recover_uncommitted_feed(feed_path, uid):
    cpath = commit_path_for(feed_path)
    if not os.path.lexists(cpath):
        return
    try:
        st = os.lstat(cpath)
        if not stat.S_ISREG(st.st_mode) or st.st_uid != uid:
            fail("commit marker must be a user-owned regular file")
        fd = os.open(cpath, os.O_RDONLY | os.O_NOFOLLOW)
        try:
            fst = os.fstat(fd)
            if (fst.st_dev, fst.st_ino) != (st.st_dev, st.st_ino):
                fail("commit marker changed during read")
            os.fchmod(fd, 0o600)
            with os.fdopen(fd, "r", encoding="utf-8") as handle:
                fd = -1
                data = json.load(handle, object_pairs_hook=unique_object, parse_constant=reject_constant)
        finally:
            if fd >= 0:
                os.close(fd)
    except (OSError, ValueError):
        fail("commit marker corrupt or unreadable")
    if (
        not isinstance(data, dict)
        or set(data.keys()) != {"schema", "offset", "end", "snap", "gen"}
        or data.get("schema") != "openwiz.run-summary-commit.v1"
        or type(data.get("offset")) is not int
        or data["offset"] < 0
        or type(data.get("end")) is not int
        or data["end"] <= data["offset"]
        or not isinstance(data.get("snap"), str)
        or not SNAP_ID_RE.fullmatch(data["snap"])
        or type(data.get("gen")) is not int
        or data["gen"] < 1
    ):
        fail("commit marker schema invalid")
    offset = data["offset"]
    end_offset = data["end"]
    snap_id = data["snap"]
    gen = data["gen"]
    snap_record = read_snapshot_file(snapshot_path_for_id(feed_path, snap_id), uid)
    if snap_record is None:
        snap_gen = 0
    else:
        s_repo, s_spec, snap_gen, _ = snap_record
        if snapshot_id_for(s_repo, str(s_spec)) != snap_id:
            fail("commit marker snapshot mismatch")
    if snap_gen == gen:
        if not os.path.lexists(feed_path):
            fail("committed feed missing during recovery")
        try:
            ffd = os.open(feed_path, os.O_RDWR | os.O_NOFOLLOW)
        except OSError:
            fail("cannot open feed file for recovery")
        try:
            fst = os.fstat(ffd)
            if not stat.S_ISREG(fst.st_mode) or fst.st_uid != uid:
                fail("feed must be a user-owned regular file")
            if fst.st_size != end_offset:
                fail("committed feed size does not match commit marker")
            os.fchmod(ffd, 0o600)
            os.fsync(ffd)
        except OSError:
            fail("failed syncing committed feed bytes")
        finally:
            os.close(ffd)
    elif snap_gen == gen - 1:
        if os.path.lexists(feed_path):
            try:
                ffd = os.open(feed_path, os.O_RDWR | os.O_NOFOLLOW)
            except OSError:
                fail("cannot open feed file for recovery")
            try:
                fst = os.fstat(ffd)
                if not stat.S_ISREG(fst.st_mode) or fst.st_uid != uid:
                    fail("feed must be a user-owned regular file")
                if offset > fst.st_size:
                    fail("commit offset exceeds feed size")
                if fst.st_size > end_offset:
                    fail("feed size exceeds uncommitted batch range")
                os.fchmod(ffd, 0o600)
                os.ftruncate(ffd, offset)
                os.fsync(ffd)
            except OSError:
                fail("failed recovering uncommitted feed bytes")
            finally:
                os.close(ffd)
        elif offset != 0:
            fail("commit offset nonzero with missing feed")
    else:
        fail("commit marker generation does not match snapshot")
    try:
        os.unlink(cpath)
    except OSError:
        fail("failed clearing commit marker")
    fsync_dir(feed_path.parent)


def load_snapshot(snap_path, repo, spec_int, uid):
    record = read_snapshot_file(snap_path, uid)
    if record is None:
        return {}, 0
    s_repo, s_spec, s_gen, s_facts = record
    if s_repo != repo or s_spec != spec_int:
        fail("snapshot schema invalid")
    return s_facts, s_gen


def append_feed(feed_path, lines, snap_id, gen, uid):
    ensure_private_dir(feed_path.parent, uid)
    payload = ("\n".join(lines) + "\n").encode("utf-8")
    flags = os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW
    try:
        fd = os.open(feed_path, flags, 0o600)
    except OSError:
        fail("cannot open feed file safely")
    start_size = 0
    cpath = commit_path_for(feed_path)
    marker_written = False
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode) or st.st_uid != uid:
            fail("feed must be a user-owned regular file")
        os.fchmod(fd, 0o600)
        start_size = st.st_size
        end_size = start_size + len(payload)
        marker = json.dumps(
            {
                "schema": "openwiz.run-summary-commit.v1",
                "offset": start_size,
                "end": end_size,
                "snap": snap_id,
                "gen": gen,
            },
            separators=(",", ":"),
        ).encode("utf-8") + b"\n"
        atomic_write_file(cpath, marker)
        marker_written = True
        os.lseek(fd, start_size, os.SEEK_SET)
        write_all(fd, payload)
        os.fsync(fd)
    except OSError:
        if marker_written:
            try:
                os.ftruncate(fd, start_size)
                os.fsync(fd)
            except OSError:
                pass
        fail("failed writing feed file")
    finally:
        os.close(fd)
    fsync_dir(feed_path.parent)
    return start_size


def save_snapshot(snap_path, repo, spec_int, facts, gen):
    body = json.dumps(
        {
            "schema": "openwiz.run-summary-snapshot.v1",
            "repo": repo,
            "spec": spec_int,
            "gen": gen,
            "facts": {f"{t}:{k}": v for (t, k), v in facts.items()},
        },
        sort_keys=True,
        separators=(",", ":"),
    ).encode("utf-8") + b"\n"
    atomic_write_file(snap_path, body)


def clear_commit_marker(feed_path):
    cpath = commit_path_for(feed_path)
    try:
        os.unlink(cpath)
    except OSError:
        fail("failed clearing commit marker")
    fsync_dir(feed_path.parent)


def check_ancestor_dirs(hook_path, uid):
    ancestors = []
    cur = hook_path.parent
    while True:
        ancestors.append(cur)
        if cur.parent == cur:
            break
        cur = cur.parent
    for anc in ancestors:
        try:
            lst = os.lstat(anc)
        except OSError:
            return False
        if stat.S_ISLNK(lst.st_mode):
            if lst.st_uid != 0:
                return False
            try:
                st = os.stat(anc)
            except OSError:
                return False
        else:
            st = lst
        if not stat.S_ISDIR(st.st_mode):
            return False
        if st.st_uid not in (0, uid):
            return False
        if (st.st_mode & 0o022) and not (st.st_mode & stat.S_ISVTX):
            return False
    return True


def check_hook(hook, uid):
    if not hook.startswith("/") or ".." in Path(hook).parts:
        return "not-absolute", None
    try:
        st = os.lstat(hook)
    except FileNotFoundError:
        return "missing", None
    except OSError:
        return "not-regular", None
    if not stat.S_ISREG(st.st_mode):
        return "not-regular", None
    try:
        fd = os.open(hook, os.O_RDONLY | os.O_NOFOLLOW)
    except OSError:
        return "not-regular", None
    try:
        fst = os.fstat(fd)
    except OSError:
        os.close(fd)
        return "not-regular", None
    if (fst.st_dev, fst.st_ino) != (st.st_dev, st.st_ino) or not stat.S_ISREG(fst.st_mode):
        os.close(fd)
        return "not-regular", None
    if fst.st_uid != uid:
        os.close(fd)
        return "wrong-owner", None
    if fst.st_mode & 0o002:
        os.close(fd)
        return "world-writable", None
    if fst.st_mode & 0o020:
        os.close(fd)
        return "group-writable", None
    if not (fst.st_mode & 0o100):
        os.close(fd)
        return "not-executable", None
    if not check_ancestor_dirs(Path(hook), uid):
        os.close(fd)
        return "unsafe-dir", None
    return None, fd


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


def run_hook(hook, hook_fd, home, lines):
    payload = ("\n".join(lines) + "\n").encode("utf-8")
    fd_exec = f"/proc/self/fd/{hook_fd}"
    use_fd = os.path.exists(fd_exec)
    target = fd_exec if use_fd else hook
    pass_fds = (hook_fd,) if use_fd else ()
    proc = subprocess.Popen(
        [
            "env",
            "-i",
            "PATH=/usr/bin:/bin",
            f"HOME={home}",
            "LANG=C.UTF-8",
            "timeout",
            "10",
            target,
        ],
        stdin=subprocess.PIPE,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        pass_fds=pass_fds,
        start_new_session=True,
    )
    try:
        proc.communicate(input=payload, timeout=10.0)
    except subprocess.TimeoutExpired:
        kill_group(proc.pid)
        proc.wait()
        fail("hook timed out after 10s")
    if proc.returncode == 124:
        kill_group(proc.pid)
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
    snap_id = snapshot_id_for(repo, spec_str)
    snap_path = snapshot_path_for_id(feed_path, snap_id)
    lock_fd = acquire_feed_lock(feed_path, uid)
    hook_fd = None
    lines_to_notify = None
    try:
        recover_uncommitted_feed(feed_path, uid)
        secure_existing_feed(feed_path, uid)
        prev, prev_gen = load_snapshot(snap_path, repo, spec_int, uid)

        ordered = sorted(facts.items(), key=lambda item: (item[0][0], KIND_ORDER[item[0][1]]))
        new_lines = [
            make_line(as_of, repo, spec_int, ticket, kind, state)
            for (ticket, kind), state in ordered
            if prev.get(f"{ticket}:{kind}") != state
        ]
        if not new_lines:
            return

        batch = new_lines
        notify = False
        if hook:
            refusal, hook_fd = check_hook(hook, uid)
            if refusal is not None:
                refused_line = make_line(as_of, repo, spec_int, 0, "notify-refused", refusal)
                batch = [*new_lines, refused_line]
            else:
                notify = True

        next_gen = prev_gen + 1
        append_feed(feed_path, batch, snap_id, next_gen, uid)
        save_snapshot(snap_path, repo, spec_int, facts, next_gen)
        clear_commit_marker(feed_path)
        if notify:
            lines_to_notify = new_lines
    finally:
        if lines_to_notify is None and hook_fd is not None:
            os.close(hook_fd)
            hook_fd = None
        try:
            fcntl.flock(lock_fd, fcntl.LOCK_UN)
        except OSError:
            pass
        os.close(lock_fd)

    if lines_to_notify is not None:
        try:
            run_hook(hook, hook_fd, home, lines_to_notify)
        finally:
            if hook_fd is not None:
                os.close(hook_fd)


if __name__ == "__main__":
    main()
PY
