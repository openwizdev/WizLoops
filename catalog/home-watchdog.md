---
id: "home-watchdog"
name: "Home watchdog"
trigger: {"cron": "*/15 * * * *", "timezone": "UTC"}
thread: "new"
secrets: []
priority: 1
---
Check every installed home loop's acknowledgment log and task status, recover
each late loop at most once, and file a Needs-you blocker card when a loop
fails again.

1. From the home checkout's root, run the file-only check:
   `python3 -I loops/home-watchdog/check.py`
   It reads `.openwiz/home/loops.json` and each loop's
   `.openwiz/home/<loop-id>/ok.log` and never calls T3 or the network. If it
   exits non-zero, stop without recovering anything and let the runner record
   `failed`.
2. Even when the file check prints nothing, call `list_scheduled_tasks` and
   match each installed loop's `task_id` from `.openwiz/home/loops.json`.
   Apply `loops/home-watchdog/timing.py` (`is_late`) to every installed loop
   other than `home-watchdog` so any task whose `lastRunStatus` is `failed` is
   treated as late even when its `ok.log` is fresh, while `succeeded` never
   overrides a stale or missing `ok` or `quiet` line.
3. For each late loop in sorted loop-id order, read its
   `.openwiz/home/<loop-id>/ok.log` lines after its newest `ok` or `quiet`
   line (or the whole file if none):
   - If a `failed` line already appears since its last `ok` (or `quiet`), do
     not run a second recovery: file one Needs-you card of the `blocker` kind
     (`contracts/feed.v1.md`, `needs_owner: true`) naming the loop id and its
     last error, with no private data or secrets, and stop handling that loop.
   - Otherwise, call `run_scheduled_task_now` once for that loop's `task_id`,
     then append one LF-terminated line to `.openwiz/home/<loop-id>/ok.log`:
     `TIME <loop-id> recovered <one-line reason>` when the trigger returns, or
     `TIME <loop-id> failed <one-line error>` when it fails. Keep all existing
     lines intact.
4. Use the runner's last step to append one acknowledgment line to
   `.openwiz/home/home-watchdog/ok.log`: `TIME home-watchdog ok REASON` when
   the sweep finishes (or `TIME home-watchdog failed WHY` if a read or write
   fails). Leave all existing log lines intact.
