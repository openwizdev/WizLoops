---
id: "run-notify"
name: "Run summary feed and hook"
trigger: {"cron": "*/10 * * * *", "timezone": "UTC"}
check: {"run": "run-notify/check.sh", "timeout": 60}
thread: "new"
secrets: []
priority: 3
params: {"repo": "example-org/example-repo", "spec": 1, "feed": "/tmp/openwiz-run-notify/summary.jsonl", "hook": ""}
---
Nothing to do. This is a script-only loop: its check runs
`openwiz receipt {{spec}} --json` for {{repo}}, appends new
`openwiz.run-summary.v1` lines to {{feed}}, runs {{hook}} if set, and never
prints anything to stdout so no agent starts. If you are reading this, the
check printed something it should not have: report that output and change
nothing.
