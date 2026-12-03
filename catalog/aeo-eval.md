---
id: "aeo-eval"
name: "Answer-engine eval"
trigger: {"cron": "15 6 * * *", "timezone": "UTC"}
check: {"run": "aeo-eval/run.py", "timeout": 900}
thread: "new"
secrets: []
priority: 3
params: {"output_dir": "example-output/aeo-eval", "card_file": "example-output/aeo-eval/card.txt"}
---
The aeo-eval check runs the 30 fixed answer-engine queries in fresh sessions
with no memory, scores each engine with `score.py`, writes the version 1 JSON
report to {{output_dir}} and updates the hourly-card line at {{card_file}}
without waking an agent. Perplexity and Google AI Overviews stay `not run`
until the owner approves a key or spend. If you are reading this, report the
unexpected check output and change nothing.
