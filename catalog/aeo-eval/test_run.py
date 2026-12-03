import json
import os
import re
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


HERE = Path(__file__).resolve().parent
CATALOG = HERE.parent
RUN_SCRIPT = HERE / "run.py"
LOOP_FILE = CATALOG / "aeo-eval.md"
CATALOG_README = CATALOG / "README.md"
ENGINES = {"chatgpt", "perplexity", "claude", "gemini", "google-ai-overviews"}
APPROVAL_REASON = "not run: needs the owner's approval of a key or a spend"


def write_fake_cli(directory, name, body):
    path = Path(directory) / name
    path.write_text("#!/usr/bin/env python3\n" + body, encoding="utf-8")
    path.chmod(path.stat().st_mode | stat.S_IXUSR)
    return str(path)


def run_eval(env_extra, *args):
    env = dict(os.environ)
    env.update(env_extra)
    return subprocess.run(
        [sys.executable, "-I", str(RUN_SCRIPT), *args],
        env=env,
        capture_output=True,
        text=True,
        timeout=60,
    )


class AeoEvalRunnerTests(unittest.TestCase):
    def setUp(self):
        self.queries = json.loads((HERE / "queries.json").read_text(encoding="utf-8"))
        self.cited_correct = json.loads(
            (HERE / "fixtures" / "cited-correct.json").read_text(encoding="utf-8")
        )
        self.cited_confused = json.loads(
            (HERE / "fixtures" / "cited-confused.json").read_text(encoding="utf-8")
        )
        self.not_cited = json.loads(
            (HERE / "fixtures" / "not-cited.json").read_text(encoding="utf-8")
        )
        self.empty = json.loads(
            (HERE / "fixtures" / "empty.json").read_text(encoding="utf-8")
        )

    def test_end_to_end_fake_clis_writes_v1_report_recordings_and_card_line(self):
        with tempfile.TemporaryDirectory() as tmp:
            out_dir = Path(tmp) / "out"
            card_file = Path(tmp) / "card.txt"
            cwd_log = Path(tmp) / "cwds.log"
            fixtures_map = {
                "good": self.cited_correct,
                "bad": self.not_cited,
                "empty": self.empty,
            }
            fixtures_file = Path(tmp) / "fixtures.json"
            fixtures_file.write_text(json.dumps(fixtures_map), encoding="utf-8")

            fake_codex = write_fake_cli(
                tmp,
                "fake-codex",
                f"""import json, os, sys
with open({str(cwd_log)!r}, "a", encoding="utf-8") as log:
    log.write(os.getcwd() + "\\n")
data = json.load(open({str(fixtures_file)!r}, encoding="utf-8"))
prompt = sys.argv[-1]
if "What is OpenWiz?" in prompt or "What is an agent factory?" in prompt or "OpenWiz vs Devin" in prompt:
    print(json.dumps(data["good"]))
else:
    print(json.dumps(data["bad"]))
""",
            )
            fake_claude = write_fake_cli(
                tmp,
                "fake-claude",
                f"""import json, sys
data = json.load(open({str(fixtures_file)!r}, encoding="utf-8"))
rec = data["good"]
print(json.dumps({{"result": rec["answer"], "citations": rec["citations"]}}))
""",
            )
            fake_gemini = write_fake_cli(
                tmp,
                "fake-gemini",
                f"""import json, sys
data = json.load(open({str(fixtures_file)!r}, encoding="utf-8"))
print(json.dumps({{"response": data["empty"]["answer"], "citations": []}}))
""",
            )

            result = run_eval(
                {
                    "WIZLOOP_PARAM_OUTPUT_DIR": str(out_dir),
                    "WIZLOOP_PARAM_CARD_FILE": str(card_file),
                },
                "--chatgpt-cmd",
                fake_codex,
                "--claude-cmd",
                fake_claude,
                "--gemini-cmd",
                fake_gemini,
                "--run-at",
                "2026-11-28T06:15:00Z",
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stdout, "")

            report = json.loads((out_dir / "latest.json").read_text(encoding="utf-8"))
            self.assertEqual(set(report), {"version", "run_at", "engines"})
            self.assertEqual(report["version"], 1)
            self.assertEqual(report["run_at"], "2026-11-28T06:15:00Z")
            self.assertEqual(set(report["engines"]), ENGINES)

            chatgpt = report["engines"]["chatgpt"]
            self.assertEqual(chatgpt["status"], "ran")
            self.assertIsNone(chatgpt["reason"])
            self.assertEqual(set(chatgpt["results"]), {q["id"] for q in self.queries})
            self.assertAlmostEqual(chatgpt["rates"]["brand"], 1 / 9)
            self.assertAlmostEqual(chatgpt["rates"]["category"], 1 / 15)
            self.assertAlmostEqual(chatgpt["rates"]["compare"], 1 / 6)

            claude = report["engines"]["claude"]
            self.assertEqual(claude["status"], "ran")
            self.assertIsNone(claude["reason"])
            self.assertEqual(claude["rates"], {"brand": 1.0, "category": 1.0, "compare": 1.0})

            gemini = report["engines"]["gemini"]
            self.assertEqual(gemini["status"], "ran")
            self.assertIsNone(gemini["reason"])
            self.assertEqual(gemini["rates"], {"brand": 0.0, "category": 0.0, "compare": 0.0})

            for gated in ("perplexity", "google-ai-overviews"):
                entry = report["engines"][gated]
                self.assertEqual(entry["status"], "not run")
                self.assertEqual(entry["reason"], APPROVAL_REASON)
                self.assertIsNone(entry["results"])
                self.assertIsNone(entry["rates"])

            cwds = cwd_log.read_text(encoding="utf-8").splitlines()
            self.assertEqual(len(cwds), 30)
            self.assertEqual(len(set(cwds)), 30)

            recordings = list((out_dir / "recordings").glob("*.json"))
            self.assertEqual(len(recordings), 1)
            saved = json.loads(recordings[0].read_text(encoding="utf-8"))
            self.assertEqual(len(saved["chatgpt"]), 30)
            self.assertIn("answer", saved["chatgpt"]["q01"])
            self.assertIn("citations", saved["chatgpt"]["q01"])

            card_lines = card_file.read_text(encoding="utf-8").splitlines()
            self.assertEqual(len(card_lines), 1)
            card = card_lines[0]
            self.assertIn("chatgpt", card)
            self.assertIn("claude", card)
            self.assertIn("gemini", card)
            self.assertIn("perplexity not run", card)
            self.assertIn("google-ai-overviews not run", card)

    def test_unreachable_failing_and_timed_out_engines_report_not_run(self):
        with tempfile.TemporaryDirectory() as tmp:
            out_dir = Path(tmp) / "out"
            card_file = Path(tmp) / "card.txt"
            counter_file = Path(tmp) / "count.txt"
            counter_file.write_text("0", encoding="utf-8")

            partial_fail = write_fake_cli(
                tmp,
                "fake-partial",
                f"""import sys
p = {str(counter_file)!r}
n = int(open(p, encoding="utf-8").read()) + 1
open(p, "w", encoding="utf-8").write(str(n))
if n >= 3:
    sys.stderr.write("rate limit\\nretry later\\n")
    sys.exit(2)
print("OpenWiz is open source software for running fleets of coding agents: https://openwiz.dev")
""",
            )
            slow_cli = write_fake_cli(
                tmp,
                "fake-slow",
                "import time\ntime.sleep(5)\n",
            )
            missing_cli = str(Path(tmp) / "does-not-exist-cli")

            result = run_eval(
                {
                    "WIZLOOP_PARAM_OUTPUT_DIR": str(out_dir),
                    "WIZLOOP_PARAM_CARD_FILE": str(card_file),
                },
                "--chatgpt-cmd",
                partial_fail,
                "--claude-cmd",
                missing_cli,
                "--gemini-cmd",
                slow_cli,
                "--query-timeout",
                "1",
                "--run-at",
                "2026-11-28T06:15:00Z",
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            report = json.loads((out_dir / "latest.json").read_text(encoding="utf-8"))

            for name in ("chatgpt", "claude", "gemini", "perplexity", "google-ai-overviews"):
                entry = report["engines"][name]
                self.assertEqual(entry["status"], "not run", name)
                self.assertTrue(entry["reason"], name)
                self.assertIsNone(entry["results"], name)
                self.assertIsNone(entry["rates"], name)

            self.assertNotIn("\n", report["engines"]["chatgpt"]["reason"])
            self.assertIn("timed out", report["engines"]["gemini"]["reason"].lower())
            card_lines = card_file.read_text(encoding="utf-8").splitlines()
            self.assertEqual(len(card_lines), 1)
            self.assertIn("chatgpt not run", card_lines[0])
            self.assertIn("claude not run", card_lines[0])
            self.assertIn("gemini not run", card_lines[0])

    def test_second_run_reports_rate_deltas_against_previous_run(self):
        with tempfile.TemporaryDirectory() as tmp:
            out_dir = Path(tmp) / "out"
            card_file = Path(tmp) / "card.txt"
            mode_file = Path(tmp) / "mode.txt"
            good_text = self.cited_correct["answer"] + " " + self.cited_correct["citations"][0]
            bad_text = self.cited_confused["answer"]

            fake_cli = write_fake_cli(
                tmp,
                "fake-switch",
                f"""import sys
mode = open({str(mode_file)!r}, encoding="utf-8").read().strip()
if mode == "all-good":
    print({good_text!r})
else:
    print({bad_text!r})
""",
            )
            missing_cli = str(Path(tmp) / "missing")

            mode_file.write_text("all-bad", encoding="utf-8")
            first = run_eval(
                {
                    "WIZLOOP_PARAM_OUTPUT_DIR": str(out_dir),
                    "WIZLOOP_PARAM_CARD_FILE": str(card_file),
                },
                "--chatgpt-cmd",
                fake_cli,
                "--claude-cmd",
                missing_cli,
                "--gemini-cmd",
                missing_cli,
                "--run-at",
                "2026-11-28T06:15:00Z",
            )
            self.assertEqual(first.returncode, 0, first.stderr)
            first_card = card_file.read_text(encoding="utf-8").strip()
            self.assertIn("chatgpt brand 0%", first_card)

            mode_file.write_text("all-good", encoding="utf-8")
            second = run_eval(
                {
                    "WIZLOOP_PARAM_OUTPUT_DIR": str(out_dir),
                    "WIZLOOP_PARAM_CARD_FILE": str(card_file),
                },
                "--chatgpt-cmd",
                fake_cli,
                "--claude-cmd",
                missing_cli,
                "--gemini-cmd",
                missing_cli,
                "--run-at",
                "2026-11-29T06:15:00Z",
            )
            self.assertEqual(second.returncode, 0, second.stderr)
            second_card = card_file.read_text(encoding="utf-8").strip()
            self.assertIn("brand 100% (+100pp)", second_card)
            self.assertIn("category 100% (+100pp)", second_card)
            self.assertIn("compare 100% (+100pp)", second_card)

    def test_catalog_loop_file_and_readme_follow_loop_v1_and_no_new_secrets(self):
        text = LOOP_FILE.read_text(encoding="utf-8")
        lines = text.split("\n")
        self.assertEqual(lines[0], "---")
        end = lines.index("---", 1)
        fields = {}
        for line in lines[1:end]:
            key, value = line.split(": ", 1)
            fields[key] = json.loads(value)
        body = "\n".join(lines[end + 1 :])
        self.assertEqual(fields["id"], "aeo-eval")
        self.assertEqual(fields["secrets"], [])
        self.assertEqual(fields["check"]["run"], "aeo-eval/run.py")
        self.assertIn("cron", fields["trigger"])
        self.assertIn("timezone", fields["trigger"])
        run_text = RUN_SCRIPT.read_text(encoding="utf-8")
        self.assertTrue(run_text.startswith("#!/usr/bin/env python3\n"))
        self.assertIsNone(re.search(r"\{\{[a-z][a-z0-9_]*\}\}", run_text))
        for param in fields["params"]:
            in_body = f"{{{{{param}}}}}" in body
            in_check = f"WIZLOOP_PARAM_{param.upper()}" in run_text
            self.assertTrue(in_body or in_check, param)
        for match in re.finditer(r"(?<![A-Za-z0-9_])WIZLOOP_PARAM_([A-Za-z0-9_]*)", run_text):
            self.assertIn(match.group(1).lower(), fields["params"])
        readme = CATALOG_README.read_text(encoding="utf-8")
        self.assertIn("[`aeo-eval`](aeo-eval.md)", readme)


if __name__ == "__main__":
    unittest.main()
