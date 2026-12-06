import importlib.util
import json
import os
import re
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch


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
    env.pop("AEO_GEMINI_FREE_TIER_HOME", None)
    env.update(env_extra)
    return subprocess.run(
        [sys.executable, "-IB", str(RUN_SCRIPT), *args],
        env=env,
        capture_output=True,
        text=True,
        timeout=60,
    )


def make_gemini_profile(directory, auth_type="oauth-personal"):
    home = Path(directory) / "gemini-profile"
    config = home / ".gemini"
    config.mkdir(parents=True)
    (config / "settings.json").write_text(
        json.dumps({"security": {"auth": {"selectedType": auth_type}}}), encoding="utf-8"
    )
    (config / "oauth_creds.json").write_text(
        '{"refresh_token": "synthetic-oauth-token"}', encoding="utf-8"
    )
    return home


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
if sys.argv[1:3] != ["--search", "exec"] or "--search" in sys.argv[3:]:
    sys.exit("global search flag is outside the global options")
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
args = sys.argv[1:]
tools = args.index("--allowedTools")
end = args.index("--") if "--" in args else len(args)
if end != tools + 2 or not any("Answer the following question" in arg for arg in args[:tools] + args[end + 1:]):
    sys.exit("question consumed as an allowed tool")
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
                    "AEO_GEMINI_FREE_TIER_HOME": str(make_gemini_profile(tmp)),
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

            with self.subTest(engine="chatgpt"):
                chatgpt = report["engines"]["chatgpt"]
                self.assertEqual(chatgpt["status"], "ran", chatgpt["reason"])
                self.assertIsNone(chatgpt["reason"])
                self.assertEqual(set(chatgpt["results"]), {q["id"] for q in self.queries})
                self.assertAlmostEqual(chatgpt["rates"]["brand"], 1 / 9)
                self.assertAlmostEqual(chatgpt["rates"]["category"], 1 / 15)
                self.assertAlmostEqual(chatgpt["rates"]["compare"], 1 / 6)

                cwds = cwd_log.read_text(encoding="utf-8").splitlines()
                self.assertEqual(len(cwds), 30)
                self.assertEqual(len(set(cwds)), 30)

                recordings = list((out_dir / "recordings").glob("*.json"))
                self.assertEqual(len(recordings), 1)
                saved = json.loads(recordings[0].read_text(encoding="utf-8"))
                self.assertEqual(len(saved["chatgpt"]), 30)
                self.assertIn("answer", saved["chatgpt"]["q01"])
                self.assertIn("citations", saved["chatgpt"]["q01"])

            with self.subTest(engine="claude"):
                claude = report["engines"]["claude"]
                self.assertEqual(claude["status"], "ran", claude["reason"])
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
                    "AEO_GEMINI_FREE_TIER_HOME": str(make_gemini_profile(tmp)),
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

    def test_invalid_engine_output_records_a_terminal_reason(self):
        structured = {
            "gemini": (
                '{"error": {"message": "synthetic search unavailable"}}',
                '{"response": "synthetic answer", "error": {"message": "synthetic failure"}}',
                '{"citations": []}',
                '{"response": null}',
                '[]',
                'broken JSON',
            ),
            "claude": (
                '{"result": "synthetic failure", "is_error": true}',
                '{"result": "synthetic answer", "error": "synthetic failure"}',
                '{"text": "wrong answer field"}',
                '{"result": 42}',
                '{"result": "  "}',
                '',
            ),
            "chatgpt": ('', '{"error": "synthetic failure"}'),
        }
        for engine, outputs in structured.items():
            for stdout in outputs:
                with self.subTest(engine=engine, stdout=stdout), tempfile.TemporaryDirectory() as tmp:
                    home = make_gemini_profile(tmp)
                    out = Path(tmp) / "out"
                    fake = write_fake_cli(tmp, "fake-output", f"print({stdout!r})\n")
                    commands = {name: str(Path(tmp) / "missing") for name in structured}
                    commands[engine] = fake
                    proc = run_eval(
                        {"AEO_GEMINI_FREE_TIER_HOME": str(home)},
                        "--output-dir", str(out),
                        "--chatgpt-cmd", commands["chatgpt"],
                        "--claude-cmd", commands["claude"],
                        "--gemini-cmd", commands["gemini"],
                    )
                    self.assertEqual(proc.returncode, 0, proc.stderr)
                    entry = json.loads((out / "latest.json").read_text())["engines"][engine]
                    self.assertEqual(entry["status"], "not run")
                    self.assertIn("Query q01", entry["reason"])
                    self.assertNotIn("synthetic", entry["reason"])
                    self.assertIsNone(entry["results"])
                    self.assertIsNone(entry["rates"])
                    self.assertIn(f"{engine} not run", (out / "card.txt").read_text())

    def test_shared_deadline_records_interrupted_and_unattempted_engines(self):
        spec = importlib.util.spec_from_file_location("aeo_eval_run", RUN_SCRIPT)
        runner = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(runner)
        for interrupted in ("between queries", "during query"):
            with self.subTest(interrupted=interrupted), tempfile.TemporaryDirectory() as tmp:
                out = Path(tmp) / "out"
                out.mkdir()
                unrelated = out / "keep.txt"
                unrelated.write_text("unrelated report")
                card = Path(tmp) / "card.txt"
                fake = write_fake_cli(tmp, "fake-search", 'print("synthetic answer")\n')
                clock = SimpleNamespace(now=100)
                timeouts = []
                real_run = subprocess.run

                def run_query(*args, **kwargs):
                    timeouts.append(kwargs["timeout"])
                    if interrupted == "during query" and kwargs["timeout"] == 10:
                        clock.now = 970
                        raise subprocess.TimeoutExpired(args[0], kwargs["timeout"])
                    result = real_run(*args, **kwargs)
                    clock.now = 960
                    return result

                real_score = runner.load_scorer()

                def score_query(answer, citations):
                    result = real_score(answer, citations)
                    if interrupted == "between queries":
                        clock.now = 970
                    return result

                with (
                    patch.object(runner, "time", SimpleNamespace(monotonic=lambda: clock.now), create=True),
                    patch.object(runner.subprocess, "run", side_effect=run_query),
                    patch.object(runner, "load_scorer", return_value=score_query),
                ):
                    status = runner.main([
                        "--output-dir", str(out), "--card-file", str(card),
                        "--chatgpt-cmd", fake, "--claude-cmd", fake, "--gemini-cmd", fake,
                        "--run-at", "2026-11-29T06:15:00Z",
                    ])
                self.assertEqual(status, 0)
                report = json.loads((out / "latest.json").read_text())
                for engine in ("chatgpt", "claude", "gemini"):
                    entry = report["engines"][engine]
                    self.assertEqual(entry["status"], "not run")
                    self.assertIn("deadline", entry["reason"])
                    self.assertIsNone(entry["results"])
                    self.assertIsNone(entry["rates"])
                    self.assertIn(f"{engine} not run", card.read_text())
                recordings = json.loads((out / "recordings" / "2026-11-29T061500Z.json").read_text())
                self.assertEqual(list(recordings["chatgpt"]), ["q01"])
                self.assertEqual(len(card.read_text().splitlines()), 1)
                self.assertEqual(unrelated.read_text(), "unrelated report")
                self.assertEqual(timeouts, [90] if interrupted == "between queries" else [90, 10])

    def test_gemini_refuses_missing_or_metered_profile_before_launch(self):
        for profile in ("missing", "gemini-api-key", "vertex-ai", "no credentials", "ADC credentials"):
            with self.subTest(profile=profile), tempfile.TemporaryDirectory() as tmp:
                out = Path(tmp) / "out"
                marker = Path(tmp) / "gemini-launched"
                fake = write_fake_cli(
                    tmp, "fake-gemini",
                    f"""from pathlib import Path
Path({str(marker)!r}).touch()
print('{{"response": "synthetic answer"}}')
""",
                )
                env = {"GEMINI_API_KEY": "synthetic-metered-key"}
                if profile != "missing":
                    auth_type = "oauth-personal" if profile.endswith("credentials") else profile
                    home = make_gemini_profile(tmp, auth_type)
                    env["AEO_GEMINI_FREE_TIER_HOME"] = str(home)
                    credentials = home / ".gemini" / "oauth_creds.json"
                    if profile == "no credentials":
                        credentials.unlink()
                    if profile == "ADC credentials":
                        credentials.write_text('{"type": "authorized_user", "refresh_token": "synthetic"}')
                missing = str(Path(tmp) / "missing")
                proc = run_eval(
                    env, "--output-dir", str(out), "--chatgpt-cmd", missing,
                    "--claude-cmd", missing, "--gemini-cmd", fake,
                )
                self.assertEqual(proc.returncode, 0, proc.stderr)
                self.assertFalse(marker.exists(), "Gemini launched without a free-tier profile")
                entry = json.loads((out / "latest.json").read_text())["engines"]["gemini"]
                self.assertEqual(entry["status"], "not run")
                self.assertIn("free-tier", entry["reason"])

    def test_gemini_uses_isolated_oauth_profile(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp) / "out"
            profile = make_gemini_profile(tmp)
            (profile / ".gemini" / ".env").write_text("GOOGLE_API_KEY=synthetic-dotenv-key")
            fake = write_fake_cli(
                tmp, "fake-gemini",
                """import json, os, sys
from pathlib import Path
home_value = os.environ.get("HOME", "")
settings_value = os.environ.get("GEMINI_CLI_SYSTEM_SETTINGS_PATH", "")
if any(key in os.environ for key in (
    "GEMINI_API_KEY", "GOOGLE_API_KEY", "GOOGLE_APPLICATION_CREDENTIALS",
    "GOOGLE_GENAI_USE_VERTEXAI", "GOOGLE_CLOUD_PROJECT",
)):
    sys.exit("metered configuration inherited")
home = Path(home_value)
if not home_value or os.environ.get("GEMINI_CLI_HOME") != home_value:
    sys.exit("Gemini did not receive an isolated home")
if (home / ".gemini" / ".env").exists() or (home / ".env").read_text():
    sys.exit("host dotenv was copied")
auth = json.loads(Path(settings_value).read_text())["security"]["auth"]
if auth["enforcedType"] != "oauth-personal":
    sys.exit("personal OAuth was not enforced")
credentials = json.loads((home / ".gemini" / "oauth_creds.json").read_text())
if credentials.get("refresh_token") != "synthetic-oauth-token":
    sys.exit("personal OAuth credential was not available")
print('{"response": ""}')
""",
            )
            missing = str(Path(tmp) / "missing")
            proc = run_eval(
                {
                    "AEO_GEMINI_FREE_TIER_HOME": str(profile),
                    "GEMINI_API_KEY": "synthetic-gemini-key",
                    "GOOGLE_API_KEY": "synthetic-google-key",
                    "GOOGLE_APPLICATION_CREDENTIALS": "synthetic-adc-file",
                    "GOOGLE_GENAI_USE_VERTEXAI": "true",
                    "GOOGLE_CLOUD_PROJECT": "synthetic-billing-project",
                    "GEMINI_CLI_HOME": str(profile),
                    "GEMINI_CLI_SYSTEM_SETTINGS_PATH": str(profile / ".gemini" / "settings.json"),
                },
                "--output-dir", str(out), "--chatgpt-cmd", missing,
                "--claude-cmd", missing, "--gemini-cmd", fake,
            )
            self.assertEqual(proc.returncode, 0, proc.stderr)
            entry = json.loads((out / "latest.json").read_text())["engines"]["gemini"]
            self.assertEqual(entry["status"], "ran", entry["reason"])
            self.assertEqual(entry["rates"], {"brand": 0.0, "category": 0.0, "compare": 0.0})
            self.assertEqual((profile / ".gemini" / ".env").read_text(), "GOOGLE_API_KEY=synthetic-dotenv-key")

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
