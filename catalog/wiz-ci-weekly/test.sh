#!/bin/sh
set -eu
cd "$(dirname "$0")"
exec python3 -I - <<'PY'
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


class Weekly(unittest.TestCase):
    def test_completion(self):
        """catches: missing checks, premature completion, duplicate wakes and lost retry data."""
        self.assertTrue(Path("check.sh").is_file(), "weekly check missing")
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp) / "home with spaces"
            home.mkdir()
            clock = Path(tmp) / "date"
            clock.write_text('#!/bin/sh\n[ "$*" = "-u +%Y-%m-%d" ] || exit 2\necho "$DAY"\n')
            clock.chmod(0o700)
            env = dict(PATH=tmp + ":" + os.environ["PATH"], HOME=str(home), DAY="2025-12-29",
                       WIZLOOP_PARAM_REPO="example-org/example-repo",
                       WIZLOOP_PARAM_WORKFLOW="CI's $(exit 7) check.yml")

            def check(status=0):
                result = subprocess.run(["./check.sh"], env=env, capture_output=True,
                                        text=True, timeout=5)
                self.assertEqual(result.returncode, status, result.stderr)
                if status:
                    self.assertTrue(result.stderr)
                return result.stdout

            due = check()
            self.assertRegex(due, r'\Awiz-ci-weekly due; record: mkdir "\$HOME/\.wizloops/wiz-ci-weekly/[a-f0-9]{64}/2025-12-29"\n\Z')
            self.assertEqual(check(), due)
            subprocess.run(["sh", "-ec", due.split("record: ")[1]], env=env, check=True, timeout=5)
            marker, = home.rglob("2025-12-29")
            env["DAY"] = "2026-01-04"
            self.assertEqual(check(), "")
            env["DAY"] = "2026-01-05"
            broken = marker.with_name("2026-01-05")
            broken.write_text("preserve")
            self.assertEqual(check(2), "")
            self.assertEqual(broken.read_text(), "preserve")
            broken.unlink()
            self.assertEqual(check(), due.replace("2025-12-29", "2026-01-05"))
            self.assertTrue(marker.is_dir())
            env["DAY"] = "2026-01-04"
            env["WIZLOOP_PARAM_WORKFLOW"] = "other.yml"
            self.assertTrue(check())
            env["WIZLOOP_PARAM_WORKFLOW"] = ""
            self.assertEqual(check(2), "")


unittest.main()
PY
