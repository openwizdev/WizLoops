#!/usr/bin/env python3
import argparse
import datetime
import importlib.util
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path


HERE = Path(__file__).resolve().parent
GROUPS = ("brand", "category", "compare")
ENGINE_ORDER = ("chatgpt", "perplexity", "claude", "gemini", "google-ai-overviews")
APPROVAL_REASON = "not run: needs the owner's approval of a key or a spend"
URL_RE = re.compile(r"""\bhttps?://[^\s<>"'\[\]()`]+""", re.IGNORECASE)
RFC3339_Z = re.compile(r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$")


def load_scorer():
    spec = importlib.util.spec_from_file_location("aeo_eval_score", HERE / "score.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module.score_answer


def load_queries():
    queries = json.loads((HERE / "queries.json").read_text(encoding="utf-8"))
    if len(queries) != 30:
        raise ValueError(f"expected 30 queries, got {len(queries)}")
    return queries


def single_line(text, limit=180):
    cleaned = " ".join(str(text or "").split())
    return cleaned[:limit]


def extract_urls(value, out):
    if isinstance(value, str):
        for match in URL_RE.finditer(value):
            url = match.group().rstrip(".,;:!?")
            if url not in out:
                out.append(url)
    elif isinstance(value, list):
        for item in value:
            extract_urls(item, out)
    elif isinstance(value, dict):
        for key in ("citations", "sources", "url", "uri", "href", "web", "groundingChunks"):
            if key in value:
                extract_urls(value[key], out)


def parse_cli_output(stdout):
    raw = stdout.strip()
    citations = []
    if not raw:
        return "", []
    try:
        parsed = json.loads(raw)
    except ValueError:
        extract_urls(raw, citations)
        return raw, citations
    if isinstance(parsed, dict):
        answer = ""
        for field in ("answer", "result", "response", "text", "output"):
            candidate = parsed.get(field)
            if isinstance(candidate, str):
                answer = candidate
                break
        extract_urls(parsed, citations)
        extract_urls(answer, citations)
        return answer, citations
    text = raw
    extract_urls(text, citations)
    return text, citations


def build_command(engine, executable, query):
    prompt = (
        "Answer the following question using web search and include source URLs. "
        "Do not rely on prior conversation memory.\n\n"
        f"{query}"
    )
    if engine == "chatgpt":
        return [
            executable,
            "exec",
            "--skip-git-repo-check",
            "--sandbox",
            "read-only",
            "--ephemeral",
            "--search",
            prompt,
        ]
    if engine == "claude":
        return [
            executable,
            "--print",
            "--no-session-persistence",
            "--output-format",
            "json",
            "--allowedTools",
            "WebSearch",
            prompt,
        ]
    if engine == "gemini":
        return [executable, "-p", prompt, "--output-format", "json"]
    raise ValueError(f"unknown CLI engine: {engine}")


def run_cli_engine(engine, executable, queries, score_answer, timeout):
    resolved = shutil.which(executable)
    if not resolved:
        return {
            "status": "not run",
            "reason": f"CLI not found: {executable}",
            "results": None,
            "rates": None,
        }, {}

    results = {}
    recordings = {}
    for item in queries:
        qid = item["id"]
        cmd = build_command(engine, resolved, item["query"])
        with tempfile.TemporaryDirectory(prefix=f"aeo-{engine}-{qid}-") as session_dir:
            try:
                proc = subprocess.run(
                    cmd,
                    cwd=session_dir,
                    stdin=subprocess.DEVNULL,
                    capture_output=True,
                    text=True,
                    timeout=timeout,
                )
            except subprocess.TimeoutExpired:
                return {
                    "status": "not run",
                    "reason": f"Query {qid} timed out after {timeout}s",
                    "results": None,
                    "rates": None,
                }, recordings
            except OSError as error:
                return {
                    "status": "not run",
                    "reason": single_line(f"Failed to run {executable}: {error}"),
                    "results": None,
                    "rates": None,
                }, recordings

        if proc.returncode != 0:
            detail = single_line(proc.stderr or proc.stdout)
            reason = f"Query {qid} exited {proc.returncode}"
            if detail:
                reason = f"{reason}: {detail}"
            return {
                "status": "not run",
                "reason": single_line(reason),
                "results": None,
                "rates": None,
            }, recordings

        answer, citations = parse_cli_output(proc.stdout)
        recordings[qid] = {"query": item["query"], "answer": answer, "citations": citations}
        results[qid] = score_answer(answer, citations)

    if len(results) != len(queries):
        return {
            "status": "not run",
            "reason": "Interrupted before all 30 queries completed",
            "results": None,
            "rates": None,
        }, recordings

    rates = {}
    for group in GROUPS:
        ids = [q["id"] for q in queries if q["group"] == group]
        rates[group] = sum(1 for qid in ids if results[qid]["score"]) / len(ids)

    return {
        "status": "ran",
        "reason": None,
        "results": results,
        "rates": rates,
    }, recordings


def format_percent(rate):
    return round(rate * 100)


def format_delta(current, previous):
    if previous is None:
        return ""
    diff = format_percent(current) - format_percent(previous)
    sign = "+" if diff >= 0 else ""
    return f" ({sign}{diff}pp)"


def format_card_line(report, previous_report):
    prev_engines = (
        previous_report.get("engines", {})
        if isinstance(previous_report, dict) and previous_report.get("version") == 1
        else {}
    )
    parts = []
    for engine in ENGINE_ORDER:
        entry = report["engines"][engine]
        if entry["status"] != "ran":
            reason = single_line(entry["reason"], 80)
            if reason.lower().startswith("not run:"):
                reason = reason[len("not run:") :].strip()
            parts.append(f"{engine} not run ({reason})")
            continue
        prev_entry = prev_engines.get(engine)
        prev_rates = (
            prev_entry.get("rates")
            if isinstance(prev_entry, dict) and prev_entry.get("status") == "ran"
            else None
        )
        metrics = []
        for group in GROUPS:
            pct = format_percent(entry["rates"][group])
            prev_val = prev_rates.get(group) if isinstance(prev_rates, dict) else None
            metrics.append(f"{group} {pct}%{format_delta(entry['rates'][group], prev_val)}")
        parts.append(f"{engine} {' '.join(metrics)}")
    return single_line(f"AEO eval ({report['run_at']}): " + "; ".join(parts), 1000)


def write_atomic(path, content):
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(f".{path.name}.tmp.{os.getpid()}")
    tmp.write_text(content, encoding="utf-8")
    os.replace(tmp, path)


def read_previous_report(path):
    if not path.exists():
        return None
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
        return data if isinstance(data, dict) and data.get("version") == 1 else None
    except (OSError, ValueError):
        return None


def parse_args(argv):
    default_out = os.environ.get("WIZLOOP_PARAM_OUTPUT_DIR") or "example-output/aeo-eval"
    default_card = os.environ.get("WIZLOOP_PARAM_CARD_FILE") or ""
    parser = argparse.ArgumentParser(description="Run the scheduled answer-engine eval.")
    parser.add_argument("--output-dir", default=default_out)
    parser.add_argument("--card-file", default=default_card)
    parser.add_argument("--chatgpt-cmd", default="codex")
    parser.add_argument("--claude-cmd", default="claude")
    parser.add_argument("--gemini-cmd", default="gemini")
    parser.add_argument("--query-timeout", type=int, default=90)
    parser.add_argument("--run-at", default="")
    parser.add_argument("--print-report", action="store_true")
    parser.add_argument("--print-card", action="store_true")
    return parser.parse_args(argv)


def main(argv=None):
    args = parse_args(argv)
    if args.query_timeout < 1:
        print("query-timeout must be >= 1", file=sys.stderr)
        return 2
    run_at = args.run_at or datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    if not RFC3339_Z.fullmatch(run_at):
        print(f"invalid run-at timestamp: {run_at}", file=sys.stderr)
        return 2

    queries = load_queries()
    score_answer = load_scorer()
    out_dir = Path(args.output_dir)
    card_path = Path(args.card_file) if args.card_file else out_dir / "card.txt"
    latest_path = out_dir / "latest.json"
    previous = read_previous_report(latest_path)

    cli_cmds = {
        "chatgpt": args.chatgpt_cmd,
        "claude": args.claude_cmd,
        "gemini": args.gemini_cmd,
    }
    engines = {}
    all_recordings = {}
    for engine in ENGINE_ORDER:
        if engine in ("perplexity", "google-ai-overviews"):
            engines[engine] = {
                "status": "not run",
                "reason": APPROVAL_REASON,
                "results": None,
                "rates": None,
            }
            continue
        entry, recs = run_cli_engine(engine, cli_cmds[engine], queries, score_answer, args.query_timeout)
        engines[engine] = entry
        if recs:
            all_recordings[engine] = recs

    report = {"version": 1, "run_at": run_at, "engines": engines}
    card_line = format_card_line(report, previous)
    stamp = run_at.replace(":", "")

    write_atomic(out_dir / "recordings" / f"{stamp}.json", json.dumps(all_recordings, indent=2) + "\n")
    write_atomic(out_dir / "reports" / f"{stamp}.json", json.dumps(report, indent=2) + "\n")
    write_atomic(latest_path, json.dumps(report, indent=2) + "\n")
    write_atomic(card_path, card_line + "\n")

    if args.print_report:
        print(json.dumps(report))
    if args.print_card:
        print(card_line)
    return 0


if __name__ == "__main__":
    sys.exit(main())
