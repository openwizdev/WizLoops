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

Gemini runs only when the scheduler environment sets
`AEO_GEMINI_FREE_TIER_HOME` to the absolute path of an existing Gemini CLI
home for an individual free-tier account. The profile must use personal
Google OAuth and have file-based OAuth credentials in its `.gemini` directory.
The check uses that OAuth login in a temporary home. It leaves out API keys,
Google Cloud credentials, and the host's Gemini settings. With no usable
free-tier profile, the check records Gemini as `not run`.
