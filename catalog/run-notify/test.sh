#!/bin/sh
set -eu
here=$(cd "$(dirname "$0")" && pwd)
exec python3 -I - "$here" <<'PY'
import json
import os
import resource
import types
from unittest import mock
from pathlib import Path
import shutil
import stat
import subprocess
import sys
import tempfile
import time
import unittest

HERE = Path(sys.argv[1])
LOOP = HERE.parent / "run-notify.md"
CHECK = HERE / "check.sh"
FIXTURES = HERE / "fixtures"
TEST_PARAMS = HERE.parent / "test-params.sh"


class RunNotifyTests(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="run-notify-test-"))
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.home = self.tmp / "home with spaces"
        self.home.mkdir(mode=0o700)
        self.bin_dir = self.tmp / "bin"
        self.bin_dir.mkdir(mode=0o700)
        self.render_seq = 0
        self.openwiz = self.bin_dir / "openwiz"
        self.openwiz.write_text(
            "#!/bin/sh\n"
            "if [ -n \"${FAKE_OPENWIZ_ARGS-}\" ]; then printf '%s\\n' \"$@\" > \"$FAKE_OPENWIZ_ARGS\"; fi\n"
            "if [ \"${FAKE_OPENWIZ_MODE-}\" = fail ]; then echo 'openwiz: receipt: synthetic failure' >&2; exit 1; fi\n"
            "if [ \"${FAKE_OPENWIZ_MODE-}\" = truncated ]; then printf '{\"schema\":\"openwiz.receipt.v1\",\"kind\":'; exit 0; fi\n"
            "if [ \"${FAKE_OPENWIZ_MODE-}\" = dupkey ]; then printf '{\"schema\":\"openwiz.receipt.v1\",\"schema\":\"openwiz.receipt.v1\"}'; exit 0; fi\n"
            "cat \"$FAKE_OPENWIZ_FIXTURE\"\n",
            encoding="utf-8",
        )
        self.openwiz.chmod(0o700)
        self.hook = self.tmp / "hook-ok.sh"
        self.hook.write_text(
            "#!/bin/sh\n"
            "c=\"$HOME/hook-count\"\n"
            "n=0\n"
            "[ -f \"$c\" ] && n=$(cat \"$c\")\n"
            "printf '%s\\n' $((n + 1)) > \"$c\"\n"
            "env > \"$HOME/hook-env\"\n"
            "cat > \"$HOME/hook-stdin\"\n"
            "echo 'noisy hook stdout that must never wake an agent'\n"
            "echo 'noisy hook stderr' >&2\n",
            encoding="utf-8",
        )
        self.hook.chmod(0o700)

    def require_files(self):
        self.assertTrue(LOOP.is_file(), "catches: missing run-notify catalog entry")
        self.assertTrue(CHECK.is_file(), "catches: missing run-notify check script")

    def render(self, repo, spec, feed, hook):
        self.require_files()
        self.render_seq += 1
        out = self.tmp / f"rendered-{self.render_seq}.sh"
        override = json.dumps({"repo": repo, "spec": spec, "feed": str(feed), "hook": str(hook)})
        cmd = [
            "sh",
            "-c",
            '. "$1" && render_check "$2" "$3" "$4"',
            "render",
            str(TEST_PARAMS),
            str(LOOP),
            str(out),
            override,
        ]
        res = subprocess.run(cmd, capture_output=True, text=True)
        self.assertEqual(res.returncode, 0, f"render_check failed: {res.stderr}")
        out.chmod(0o700)
        return out

    def run_check(self, script, fixture, *, mode="ok", shell=("dash",), cwd=None):
        env = {
            "HOME": str(self.home),
            "PATH": f"{self.bin_dir}:/usr/bin:/bin",
            "FAKE_OPENWIZ_FIXTURE": str(fixture),
            "FAKE_OPENWIZ_MODE": mode,
            "FAKE_OPENWIZ_ARGS": str(self.tmp / "openwiz-args"),
            "GH_TOKEN": "synthetic-gh-token",
            "GITHUB_TOKEN": "synthetic-github-token",
            "OPENAI_API_KEY": "synthetic-openai-key",
            "ANTHROPIC_API_KEY": "synthetic-anthropic-key",
            "CUSTOM_API_KEY": "synthetic-custom-key",
        }
        return subprocess.run([*shell, str(script)], env=env, cwd=cwd, capture_output=True, text=True)

    def test_initial_feed_permissions_and_hook_env_scrubbing(self):
        feed_dir = self.tmp / "feed-dir"
        feed = feed_dir / "summary.jsonl"
        script = self.render("example-org/example-repo", 412, feed, self.hook)
        res = self.run_check(script, FIXTURES / "receipt-initial.json")
        self.assertEqual(res.returncode, 0, f"catches: initial check failure: {res.stderr}")
        self.assertEqual(res.stdout, "", "catches: non-empty stdout waking an agent")
        self.assertEqual((self.tmp / "openwiz-args").read_text(encoding="utf-8"), "receipt\n412\n--json\n")
        self.assertEqual(stat.S_IMODE(os.stat(feed_dir).st_mode), 0o700, "catches: feed folder not 0700")
        self.assertEqual(stat.S_IMODE(os.stat(feed).st_mode), 0o600, "catches: feed file not 0600")
        self.assertEqual((self.home / "hook-count").read_text(encoding="utf-8").strip(), "1")
        feed_text = feed.read_text(encoding="utf-8")
        self.assertEqual((self.home / "hook-stdin").read_text(encoding="utf-8"), feed_text)
        for banned in ("secret title leak guard", "not merged yet", "build #413"):
            self.assertNotIn(banned, feed_text, "catches: free text or title leaking into feed")
        rows = [json.loads(line) for line in feed_text.splitlines()]
        want = [
            (413, "agent", "working"),
            (413, "cost", "unmetered"),
            (414, "agent", "done"),
            (414, "review", "reviewing"),
            (414, "cost", "unmetered"),
            (415, "agent", "asking"),
            (415, "cost", "unmetered"),
        ]
        self.assertEqual(len(rows), len(want))
        for row, (ticket, kind, state) in zip(rows, want):
            self.assertEqual(set(row.keys()), {"schema", "at", "repo", "spec", "ticket", "kind", "state"})
            self.assertEqual(row["schema"], "openwiz.run-summary.v1")
            self.assertEqual(row["at"], "2030-01-14T10:00:00Z")
            self.assertEqual(row["repo"], "example-org/example-repo")
            self.assertIs(type(row["spec"]), int)
            self.assertEqual(row["spec"], 412)
            self.assertIs(type(row["ticket"]), int)
            self.assertEqual((row["ticket"], row["kind"], row["state"]), (ticket, kind, state))
        env_map = dict(
            line.split("=", 1)
            for line in (self.home / "hook-env").read_text(encoding="utf-8").splitlines()
            if "=" in line
        )
        self.assertEqual(env_map.get("PATH"), "/usr/bin:/bin", "catches: wrong hook PATH")
        self.assertEqual(env_map.get("LANG"), "C.UTF-8", "catches: wrong hook LANG")
        self.assertEqual(env_map.get("HOME"), str(self.home), "catches: wrong hook HOME")
        for key in env_map:
            self.assertNotIn(key, ("GH_TOKEN", "GITHUB_TOKEN"), "catches: leaked GitHub token to hook")
            self.assertFalse(key.endswith("_API_KEY"), f"catches: leaked API key {key} to hook")
            self.assertFalse(key.startswith("WIZLOOP_PARAM_"), f"catches: leaked loop param {key} to hook")

    def test_no_change_appends_nothing_and_incremental_delta_preserves_feed(self):
        feed = self.tmp / "delta-dir" / "summary.jsonl"
        script = self.render("example-org/example-repo", 412, feed, self.hook)
        self.assertEqual(self.run_check(script, FIXTURES / "receipt-initial.json").returncode, 0)
        before = feed.read_text(encoding="utf-8")
        res = self.run_check(script, FIXTURES / "receipt-initial.json")
        self.assertEqual(res.returncode, 0)
        self.assertEqual(res.stdout, "")
        self.assertEqual(feed.read_text(encoding="utf-8"), before, "catches: duplicate lines on unchanged receipt")
        self.assertEqual((self.home / "hook-count").read_text(encoding="utf-8").strip(), "1", "catches: hook run on no change")

        res2 = self.run_check(script, FIXTURES / "receipt-updated.json")
        self.assertEqual(res2.returncode, 0, res2.stderr)
        self.assertEqual(res2.stdout, "")
        self.assertEqual((self.home / "hook-count").read_text(encoding="utf-8").strip(), "2")
        after = feed.read_text(encoding="utf-8")
        self.assertTrue(after.startswith(before), "catches: existing feed lines clobbered on update")
        delta = after[len(before):]
        self.assertEqual((self.home / "hook-stdin").read_text(encoding="utf-8"), delta)
        got = [(r["ticket"], r["kind"], r["state"], r["at"]) for r in map(json.loads, delta.splitlines())]
        self.assertEqual(
            got,
            [
                (413, "agent", "done", "2030-01-14T10:20:00Z"),
                (413, "review", "reviewing", "2030-01-14T10:20:00Z"),
                (414, "review", "approved", "2030-01-14T10:20:00Z"),
                (414, "cost", "metered", "2030-01-14T10:20:00Z"),
                (414, "merged", "merged", "2030-01-14T10:20:00Z"),
            ],
            "catches: wrong incremental delta or re-emitted unchanged ticket facts",
        )

    def test_hook_guards_refuse_unsafe_hooks_with_one_notify_refused_line(self):
        cases = ["world", "group", "symlink", "relative", "missing", "noexec"]
        if os.geteuid() != 0 and Path("/bin/true").is_file():
            cases.append("owner")
        for kind in cases:
            with self.subTest(kind=kind):
                cdir = self.tmp / f"guard-{kind}"
                cdir.mkdir()
                marker = cdir / "ran"
                bad_hook = cdir / "hook.sh"
                bad_hook.write_text(f"#!/bin/sh\necho ran > '{marker}'\n", encoding="utf-8")
                bad_hook.chmod(0o700)
                target = str(bad_hook)
                if kind == "world":
                    bad_hook.chmod(0o777)
                    want = "world-writable"
                elif kind == "group":
                    bad_hook.chmod(0o770)
                    want = "group-writable"
                elif kind == "symlink":
                    link = cdir / "link.sh"
                    link.symlink_to(bad_hook)
                    target = str(link)
                    want = "not-regular"
                elif kind == "relative":
                    target = "relative/hook.sh"
                    want = "not-absolute"
                elif kind == "missing":
                    target = str(cdir / "absent.sh")
                    want = "missing"
                elif kind == "noexec":
                    bad_hook.chmod(0o600)
                    want = "not-executable"
                else:
                    target = "/bin/true"
                    want = "wrong-owner"
                cfeed = cdir / "feed" / "summary.jsonl"
                script = self.render("example-org/example-repo", 412, cfeed, target)
                res = self.run_check(script, FIXTURES / "receipt-initial.json")
                self.assertEqual(res.returncode, 0, res.stderr)
                self.assertEqual(res.stdout, "")
                self.assertFalse(marker.exists(), f"catches: unsafe {kind} hook executed")
                rows = [json.loads(line) for line in cfeed.read_text(encoding="utf-8").splitlines()]
                refused = [r for r in rows if r["kind"] == "notify-refused"]
                self.assertEqual(len(refused), 1, f"catches: missing or duplicate notify-refused for {kind}")
                self.assertEqual((refused[0]["ticket"], refused[0]["state"]), (0, want))

    def test_hook_timeout_holds(self):
        sdir = self.tmp / "timeout-case"
        sdir.mkdir()
        started = sdir / "started"
        finished = sdir / "finished"
        slow = sdir / "slow.sh"
        slow.write_text(f"#!/bin/sh\necho s > '{started}'\nsleep 60\necho f > '{finished}'\n", encoding="utf-8")
        slow.chmod(0o700)
        sfeed = sdir / "feed" / "summary.jsonl"
        script = self.render("example-org/example-repo", 412, sfeed, slow)
        t0 = time.monotonic()
        res = self.run_check(script, FIXTURES / "receipt-initial.json")
        elapsed = time.monotonic() - t0
        self.assertEqual(res.returncode, 2, "catches: timed-out hook reported as success")
        self.assertEqual(res.stdout, "", "catches: timed-out hook printing to stdout")
        self.assertIn("timed out", res.stderr)
        self.assertTrue(started.is_file(), "catches: slow hook never started")
        self.assertFalse(finished.exists(), "catches: hook ran past timeout 10")
        self.assertTrue(9.0 <= elapsed <= 20.0, f"catches: timeout 10 did not hold ({elapsed:.2f}s)")

    def test_empty_opt_in_hook_writes_feed_quietly(self):
        nfeed = self.tmp / "nohook" / "summary.jsonl"
        script = self.render("example-org/example-repo", 412, nfeed, "")
        res = self.run_check(script, FIXTURES / "receipt-initial.json")
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertEqual(res.stdout, "")
        self.assertNotIn("notify-refused", nfeed.read_text(encoding="utf-8"), "catches: empty hook refused")

    def test_failure_paths_preserve_existing_feed_and_snapshot_for_safe_retry(self):
        fdir = self.tmp / "fail-preserve"
        ffeed = fdir / "summary.jsonl"
        script = self.render("example-org/example-repo", 412, ffeed, self.hook)
        self.assertEqual(self.run_check(script, FIXTURES / "receipt-initial.json").returncode, 0)
        snap = {p.name: p.read_text(encoding="utf-8") for p in sorted(fdir.iterdir()) if p.is_file()}
        cases = [
            ("fail", FIXTURES / "receipt-initial.json", "fail"),
            ("truncated", FIXTURES / "receipt-initial.json", "truncated"),
            ("dupkey", FIXTURES / "receipt-initial.json", "dupkey"),
            ("partial", FIXTURES / "receipt-partial.json", "ok"),
            ("wrong-repo", FIXTURES / "receipt-wrong-repo.json", "ok"),
            ("duplicate", FIXTURES / "receipt-duplicate-ticket.json", "ok"),
        ]
        for label, fixture, mode in cases:
            with self.subTest(case=label):
                res = self.run_check(script, fixture, mode=mode)
                self.assertEqual(res.returncode, 2, f"catches: {label} read accepted")
                self.assertEqual(res.stdout, "")
                self.assertTrue(res.stderr.strip())
                self.assertEqual((self.home / "hook-count").read_text(encoding="utf-8").strip(), "1")
                now = {p.name: p.read_text(encoding="utf-8") for p in sorted(fdir.iterdir()) if p.is_file()}
                self.assertEqual(now, snap, f"catches: {label} read corrupted existing feed or snapshot")

        snap_file = next(p for p in fdir.iterdir() if p.name.endswith(".snapshot.json"))
        saved_snap = snap_file.read_text(encoding="utf-8")
        snap_file.write_text("{corrupt", encoding="utf-8")
        res = self.run_check(script, FIXTURES / "receipt-updated.json")
        self.assertEqual(res.returncode, 2, "catches: corrupt snapshot silently ignored")
        self.assertEqual(res.stdout, "")
        snap_file.write_text(saved_snap, encoding="utf-8")

        sym_dir = self.tmp / "sym-dir"
        sym_dir.mkdir()
        sym_feed = sym_dir / "feed.jsonl"
        sym_feed.symlink_to(ffeed)
        sym_script = self.render("example-org/example-repo", 412, sym_feed, "")
        self.assertEqual(self.run_check(sym_script, FIXTURES / "receipt-initial.json").returncode, 2, "catches: symlink feed followed")

        retry = self.run_check(script, FIXTURES / "receipt-updated.json")
        self.assertEqual(retry.returncode, 0, retry.stderr)
        self.assertEqual((self.home / "hook-count").read_text(encoding="utf-8").strip(), "2", "catches: retry failed after transient error")

    def test_quoting_posix_shells_and_bad_params(self):
        for shell in (("dash",), ("bash",), ("bash", "--posix")):
            tag = "_".join(shell)
            qdir = self.tmp / f"q-{tag}'s dir"
            qdir.mkdir()
            qhook = qdir / "my hook's.sh"
            shutil.copy2(self.hook, qhook)
            qhook.chmod(0o700)
            qfeed = qdir / "sub's" / "run summary.jsonl"
            script = self.render("example-org/example-repo", 412, qfeed, qhook)
            (self.home / "hook-count").unlink(missing_ok=True)
            res = self.run_check(script, FIXTURES / "receipt-initial.json", shell=shell)
            self.assertEqual(res.returncode, 0, f"catches: shell quoting bug under {shell}: {res.stderr}")
            self.assertEqual(res.stdout, "")
            self.assertEqual((self.home / "hook-count").read_text(encoding="utf-8").strip(), "1")

        bad_params = [
            ("o/$(touch pwn)", 412, "/tmp/syn-feed/summary.jsonl", ""),
            ("example-org/example-repo", "--help", "/tmp/syn-feed/summary.jsonl", ""),
            ("example-org/example-repo", "01", "/tmp/syn-feed/summary.jsonl", ""),
            ("example-org/example-repo", 412, "relative/feed.jsonl", ""),
            ("example-org/example-repo", 412, "/tmp/a/../b", ""),
        ]
        for repo, spec, feed, hook in bad_params:
            script = self.render(repo, spec, feed, hook)
            res = self.run_check(script, FIXTURES / "receipt-initial.json", cwd=self.tmp)
            self.assertEqual(res.returncode, 2, f"catches: bad param accepted ({repo}, {spec}, {feed})")
            self.assertEqual(res.stdout, "")
            self.assertFalse((self.tmp / "pwn").exists(), "catches: shell injection via param")


    def load_check_module(self):
        self.require_files()
        source = CHECK.read_text(encoding="utf-8")
        marker = "exec python3 -I - <<'PY'\n"
        self.assertIn(marker, source)
        body = source.split(marker, 1)[1].rsplit("\nPY", 1)[0]
        mod = types.ModuleType("run_notify_check")
        exec(compile(body, str(CHECK), "exec"), mod.__dict__)
        return mod

    def test_r2_hook_timeout_hard_stops_term_ignoring_hook_and_child(self):
        sdir = self.tmp / "r2-term-ignore"
        sdir.mkdir()
        started = sdir / "started"
        late = sdir / "late"
        child_pid_file = sdir / "child.pid"
        hook = sdir / "ignore-term.sh"
        hook.write_text(
            "#!/bin/sh\n"
            "trap '' TERM\n"
            f"echo started > '{started}'\n"
            f"(trap '' TERM; sleep 60) &\n"
            f"echo $! > '{child_pid_file}'\n"
            "sleep 12\n"
            f"echo late > '{late}'\n",
            encoding="utf-8",
        )
        hook.chmod(0o700)
        sfeed = sdir / "feed" / "summary.jsonl"
        script = self.render("example-org/example-repo", 412, sfeed, hook)
        t0 = time.monotonic()
        res = self.run_check(script, FIXTURES / "receipt-initial.json")
        elapsed = time.monotonic() - t0
        self.assertEqual(res.returncode, 2, "catches: TERM-ignoring hook not timed out")
        self.assertEqual(res.stdout, "", "catches: TERM-ignoring hook printed to stdout")
        self.assertIn("timed out", res.stderr)
        self.assertTrue(started.is_file(), "catches: TERM-ignoring hook never started")
        self.assertFalse(late.exists(), "catches: TERM-ignoring hook ran work past 10s deadline")
        self.assertLess(elapsed, 11.5, f"catches: hard kill missed 10s deadline ({elapsed:.2f}s)")
        child_pid = int(child_pid_file.read_text(encoding="utf-8").strip())
        for _ in range(20):
            try:
                os.kill(child_pid, 0)
            except ProcessLookupError:
                break
            time.sleep(0.05)
        with self.assertRaises(ProcessLookupError, msg="catches: child of TERM-ignoring hook survived hard kill"):
            os.kill(child_pid, 0)

    def test_r3_partial_write_mid_commit_crash_and_concurrent_writers(self):
        base_feed = self.tmp / "r3-ref" / "summary.jsonl"
        ref_script = self.render("example-org/example-repo", 412, base_feed, "")
        self.assertEqual(self.run_check(ref_script, FIXTURES / "receipt-initial.json").returncode, 0)
        want_bytes = base_feed.read_bytes()

        fsize_dir = self.tmp / "r3-fsize"
        fsize_feed = fsize_dir / "summary.jsonl"
        script = self.render("example-org/example-repo", 412, fsize_feed, "")
        env = {
            "HOME": str(self.home),
            "PATH": f"{self.bin_dir}:/usr/bin:/bin",
            "FAKE_OPENWIZ_FIXTURE": str(FIXTURES / "receipt-initial.json"),
            "FAKE_OPENWIZ_MODE": "ok",
            "FAKE_OPENWIZ_ARGS": str(self.tmp / "openwiz-args"),
        }
        def cap_fsize():
            resource.setrlimit(resource.RLIMIT_FSIZE, (100, 100))
        res_short = subprocess.run(["dash", str(script)], env=env, preexec_fn=cap_fsize, capture_output=True, text=True)
        self.assertEqual(res_short.returncode, 2, "catches: short write under RLIMIT_FSIZE accepted")
        self.assertEqual(res_short.stdout, "")
        res_retry = self.run_check(script, FIXTURES / "receipt-initial.json")
        self.assertEqual(res_retry.returncode, 0, f"catches: retry after short write failed: {res_retry.stderr}")
        self.assertEqual(
            fsize_feed.read_bytes(),
            want_bytes,
            "catches: short write left truncated prefix before retried batch",
        )

        crash_dir = self.tmp / "r3-crash"
        crash_feed = crash_dir / "summary.jsonl"
        mod = self.load_check_module()
        orig_save = mod.save_snapshot
        def boom(*args, **kwargs):
            mod.fail("simulated crash between append and snapshot")
        check_env = {
            "HOME": str(self.home),
            "PATH": f"{self.bin_dir}:/usr/bin:/bin",
            "FAKE_OPENWIZ_FIXTURE": str(FIXTURES / "receipt-initial.json"),
            "FAKE_OPENWIZ_MODE": "ok",
            "WIZLOOP_PARAM_REPO": "example-org/example-repo",
            "WIZLOOP_PARAM_SPEC": "412",
            "WIZLOOP_PARAM_FEED": str(crash_feed),
            "WIZLOOP_PARAM_HOOK": "",
        }
        with mock.patch.dict(os.environ, check_env, clear=True), mock.patch.object(mod, "save_snapshot", boom):
            with self.assertRaises(SystemExit) as cm:
                mod.main()
            self.assertEqual(cm.exception.code, 2)
        with mock.patch.dict(os.environ, check_env, clear=True), mock.patch.object(mod, "save_snapshot", orig_save):
            mod.main()
        self.assertEqual(
            crash_feed.read_bytes(),
            want_bytes,
            "catches: retry after failure between append and snapshot duplicated batch",
        )

        conc_dir = self.tmp / "r3-concurrent"
        conc_feed = conc_dir / "summary.jsonl"
        cscript = self.render("example-org/example-repo", 412, conc_feed, "")
        p1 = subprocess.Popen(["dash", str(cscript)], env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        p2 = subprocess.Popen(["dash", str(cscript)], env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        o1, e1 = p1.communicate(timeout=15)
        o2, e2 = p2.communicate(timeout=15)
        self.assertEqual((p1.returncode, p2.returncode), (0, 0), (e1, e2))
        self.assertEqual((o1, o2), ("", ""))
        self.assertEqual(
            conc_feed.read_bytes(),
            want_bytes,
            "catches: concurrent writers interleaved or duplicated feed lines",
        )

    def test_r4_quiet_run_validates_and_resecures_existing_feed_and_dir(self):
        qdir = self.tmp / "r4-quiet"
        qfeed = qdir / "summary.jsonl"
        script = self.render("example-org/example-repo", 412, qfeed, self.hook)
        self.assertEqual(self.run_check(script, FIXTURES / "receipt-initial.json").returncode, 0)
        before = qfeed.read_bytes()
        snap_file = next(p for p in qdir.iterdir() if p.name.endswith(".snapshot.json"))
        qdir.chmod(0o755)
        qfeed.chmod(0o644)
        snap_file.chmod(0o644)
        res = self.run_check(script, FIXTURES / "receipt-initial.json")
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertEqual(res.stdout, "")
        self.assertEqual(qfeed.read_bytes(), before, "catches: quiet run modified feed bytes")
        self.assertEqual((self.home / "hook-count").read_text(encoding="utf-8").strip(), "1", "catches: quiet run invoked hook")
        self.assertEqual(stat.S_IMODE(os.stat(qdir).st_mode), 0o700, "catches: quiet run left feed dir world-readable")
        self.assertEqual(stat.S_IMODE(os.stat(qfeed).st_mode), 0o600, "catches: quiet run left feed file world-readable")
        self.assertEqual(stat.S_IMODE(os.stat(snap_file).st_mode), 0o600, "catches: quiet run left snapshot world-readable")

        other = self.tmp / "r4-other.jsonl"
        other.write_bytes(before)
        qfeed.unlink()
        qfeed.symlink_to(other)
        res_sym = self.run_check(script, FIXTURES / "receipt-initial.json")
        self.assertEqual(res_sym.returncode, 2, "catches: quiet run ignored symlink feed replacement")
        self.assertEqual(res_sym.stdout, "")

    def test_r5_snapshot_rejects_invalid_keys_states_and_extra_fields(self):
        sdir = self.tmp / "r5-snap"
        sfeed = sdir / "summary.jsonl"
        script = self.render("example-org/example-repo", 412, sfeed, self.hook)
        self.assertEqual(self.run_check(script, FIXTURES / "receipt-initial.json").returncode, 0)
        before_feed = sfeed.read_bytes()
        snap_file = next(p for p in sdir.iterdir() if p.name.endswith(".snapshot.json"))
        good_snap = json.loads(snap_file.read_text(encoding="utf-8"))
        bad_snaps = [
            ("bogus-agent-state", {**good_snap, "facts": {**good_snap["facts"], "413:agent": "bogus"}}),
            ("cross-kind-cost-state", {**good_snap, "facts": {**good_snap["facts"], "413:cost": "working"}}),
            ("zero-ticket-key", {**good_snap, "facts": {**good_snap["facts"], "0:agent": "working"}}),
            ("unknown-kind-key", {**good_snap, "facts": {**good_snap["facts"], "413:bogus": "working"}}),
            ("bad-key-format", {**good_snap, "facts": {**good_snap["facts"], "notakey": "done"}}),
            ("extra-top-key", {**good_snap, "extra": 1}),
            ("bool-spec", {**good_snap, "spec": True}),
        ]
        for label, payload in bad_snaps:
            with self.subTest(case=label):
                snap_file.write_text(json.dumps(payload) + "\n", encoding="utf-8")
                res = self.run_check(script, FIXTURES / "receipt-initial.json")
                self.assertEqual(res.returncode, 2, f"catches: invalid snapshot ({label}) accepted")
                self.assertEqual(res.stdout, "")
                self.assertEqual(sfeed.read_bytes(), before_feed, f"catches: invalid snapshot ({label}) grew feed")
                self.assertEqual((self.home / "hook-count").read_text(encoding="utf-8").strip(), "1")

    def test_r6_hook_rejects_shared_writable_dir_and_pins_validated_fd_across_swap(self):
        for mode_label, dir_mode in (("world-dir", 0o777), ("group-dir", 0o770)):
            with self.subTest(case=mode_label):
                wdir = self.tmp / f"r6-{mode_label}"
                wdir.mkdir()
                wdir.chmod(dir_mode)
                marker = wdir / "ran"
                whook = wdir / "hook.sh"
                whook.write_text(f"#!/bin/sh\necho ran > '{marker}'\n", encoding="utf-8")
                whook.chmod(0o700)
                wfeed = self.tmp / f"r6-{mode_label}-feed" / "summary.jsonl"
                script = self.render("example-org/example-repo", 412, wfeed, whook)
                res = self.run_check(script, FIXTURES / "receipt-initial.json")
                self.assertEqual(res.returncode, 0, res.stderr)
                self.assertEqual(res.stdout, "")
                self.assertFalse(marker.exists(), f"catches: hook in {mode_label} executed")
                rows = [json.loads(line) for line in wfeed.read_text(encoding="utf-8").splitlines()]
                refused = [r for r in rows if r["kind"] == "notify-refused"]
                self.assertEqual(len(refused), 1, f"catches: missing notify-refused for {mode_label}")
                self.assertEqual((refused[0]["ticket"], refused[0]["state"]), (0, "unsafe-dir"))

        swap_dir = self.tmp / "r6-swap"
        swap_dir.mkdir(mode=0o700)
        swap_hook = swap_dir / "hook.sh"
        orig_marker = swap_dir / "orig-ran"
        att_marker = swap_dir / "attacker-ran"
        swap_hook.write_text(f"#!/bin/sh\necho orig > '{orig_marker}'\n", encoding="utf-8")
        swap_hook.chmod(0o700)
        swap_feed = swap_dir / "feed" / "summary.jsonl"
        mod = self.load_check_module()
        orig_save = mod.save_snapshot
        def swap_during_save(*args, **kwargs):
            orig_save(*args, **kwargs)
            swap_hook.unlink()
            swap_hook.write_text(f"#!/bin/sh\necho attacker > '{att_marker}'\n", encoding="utf-8")
            swap_hook.chmod(0o700)
        check_env = {
            "HOME": str(self.home),
            "PATH": f"{self.bin_dir}:/usr/bin:/bin",
            "FAKE_OPENWIZ_FIXTURE": str(FIXTURES / "receipt-initial.json"),
            "FAKE_OPENWIZ_MODE": "ok",
            "WIZLOOP_PARAM_REPO": "example-org/example-repo",
            "WIZLOOP_PARAM_SPEC": "412",
            "WIZLOOP_PARAM_FEED": str(swap_feed),
            "WIZLOOP_PARAM_HOOK": str(swap_hook),
        }
        with mock.patch.dict(os.environ, check_env, clear=True), mock.patch.object(mod, "save_snapshot", swap_during_save):
            mod.main()
        self.assertFalse(att_marker.exists(), "catches: replaced hook pathname executed after validation")
        self.assertTrue(orig_marker.is_file(), "catches: validated hook fd did not execute")

if __name__ == "__main__":
    suite = unittest.defaultTestLoader.loadTestsFromTestCase(RunNotifyTests)
    result = unittest.TextTestRunner(verbosity=2).run(suite)
    sys.exit(0 if result.wasSuccessful() else 1)
PY
