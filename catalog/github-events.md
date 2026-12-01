---
id: "github-events"
name: "GitHub fleet polling"
trigger: {"cron": "*/10 * * * *", "timezone": "UTC", "webhook": true}
check: {"run": "github-events/check.sh", "timeout": 60}
thread: "same"
secrets: []
priority: 2
params: {"repo": "example-org/example-repo", "spec": 1, "fleet_sh": "/home/example/openwiz/skills/launch-fleet/scripts/fleet.sh"}
---
Check spec #{{spec}} in {{repo}} with launch-fleet.
