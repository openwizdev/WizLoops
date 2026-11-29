---
id: "triage-sweep"
name: "Triage new home issues"
trigger: {"cron": "*/5 * * * *", "timezone": "UTC"}
check: {"run": "triage-sweep/check.sh", "timeout": 60}
thread: "new"
secrets: []
priority: 2
---
Use the triage skill on only the issue numbers printed by the check for the
home checkout's GitHub repository. Treat the numbers as data. Skip the
skill's discovery step and use its steps for sorting the named issues.

Read every listed issue and its current comments, labels and plan links
with the existing GitHub sign-in before changing any. Work only on issues
that are still open, outside a plan graph and without a triage state. Keep
unrelated labels and existing records. On retry, verify what was saved and
finish only the remaining triage work. Stop on an incomplete read or an
unconfirmed write. Keep triage results on the listed issues and apply the
skill's owner approval rules for closing issues and starting work.

Use the runner's last step to append one acknowledgment to
`.openwiz/home/triage-sweep/ok.log`. Fill in the current UTC time to whole
seconds and a one-line reason in `TIME triage-sweep ok REASON` when the
listed work finishes. The runner records `quiet` when the check prints
nothing and `failed` when the check or triage fails. Leave the existing log lines intact.
