---
id: "syn-digest"
name: "Synthetic digest"
trigger: {"cron": "15 9 * * 1-5", "timezone": "UTC"}
check: {"run": "syn-digest/check.sh", "timeout": 30}
thread: "new"
secrets: ["SYNTHETIC_AGENT_KEY", "SYNTHETIC_TOKEN"]
params: {"inbox": "example-inbox"}
---
Summarize the messages waiting in {{inbox}}.
