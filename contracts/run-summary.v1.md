# Run Summary Feed v1 (`openwiz.run-summary.v1`)

`run-notify` (`catalog/run-notify.md` and `catalog/run-notify/check.sh`) reads
[`openwiz.receipt.v1`](https://github.com/openwizdev/OpenWiz/blob/main/contracts/receipt.v1.md)
from `openwiz receipt <spec> --json`, compares it with the last local snapshot,
appends each new fact as one JSON line to a local feed file, and optionally runs
one user-owned hook script on each non-empty batch.

The kernel and WizLoops add no network egress. Applying `catalog/run-notify.md`
is the user's opt-in; setting `hook` to a user-owned script is optional; any
network delivery happens inside the user's own hook.

## Line format

Each line in `feed` is one compact UTF-8 JSON object terminated by LF (`\n`),
with exactly seven fields and no extra keys:

| Field | Type | Rule |
| --- | --- | --- |
| `schema` | string | Always `"openwiz.run-summary.v1"` |
| `at` | string | UTC timestamp `YYYY-MM-DDTHH:MM:SSZ` from the receipt's `as_of` |
| `repo` | string | `owner/name` matching `^[A-Za-z0-9][A-Za-z0-9-]{0,38}/[A-Za-z0-9._-]{1,100}$` |
| `spec` | integer | Positive spec number (`>= 1`) |
| `ticket` | integer | Positive ticket number (`>= 1`) for receipt facts, or `0` for `notify-refused` |
| `kind` | string | Closed list below |
| `state` | string | Closed list for that `kind`, below |

Lines carry numbers and closed-list states only — never issue or pull request
titles, bodies, free-text reasons, file paths, or secrets.

### Closed lists

| `kind` | Allowed `state` values | Source in `openwiz.receipt.v1` |
| --- | --- | --- |
| `agent` | `working`, `asking`, `done`, `stopped`, `unknown` | Latest `builder`/`unknown` agent row `state` per ticket |
| `review` | `reviewing`, `approved`, `caught`, `changes_requested`, `given_up`, `stopped`, `unknown` | Latest `reviewer` agent row `outcome` per ticket (or ticket `in_review`/`changes_requested` before a reviewer row exists) |
| `cost` | `metered`, `unmetered` | Ticket `cost.state` |
| `merged` | `merged` | Emitted when ticket `outcome` is `merged` |
| `notify-refused` | `not-absolute`, `missing`, `not-regular`, `wrong-owner`, `group-writable`, `world-writable`, `not-executable`, `unsafe-dir` | Hook guard refusal (`ticket: 0`) |

## Feed, snapshot, and failure safety

- `feed` must be an absolute path without `..` segments. Writers serialize on
  an exclusive `0600` lock file beside `feed`. On every run (including quiet
  polls with no changed facts), its folder is kept at mode `0700` and any
  existing `feed` and snapshot are verified as user-owned regular files (via
  `O_NOFOLLOW`) and tightened to `0600`.
- Before appending a batch, `check.sh` records the last committed byte offset
  in a `0600` commit marker beside `feed`, writes and `fsync`s `feed`,
  atomically replaces the `0600` snapshot (keyed by `(feed filename, repo,
  spec)`), and clears the commit marker. Any retry after a short write or a
  crash between append and snapshot replacement truncates `feed` back to the
  committed offset first so retries produce one intact batch.
- Snapshot files are validated strictly for exact keys, positive integer
  ticket IDs, known kinds, and closed-list states.
- A run with no changed facts appends nothing to `feed` and runs no hook.
- A failed `openwiz receipt` call, malformed JSON, incomplete receipt coverage
  (`coverage.state != "complete"`), mismatched repository or spec, duplicate
  ticket rows, or a corrupt snapshot fails closed (exit `2`, diagnostic on
  stderr, nothing on stdout) without changing `feed`, changing the snapshot, or
  running `hook`.
- The check never writes to stdout, so a quiet or failing run never wakes an
  agent.

## Opt-in hook and guards

When `hook` is empty (`""`), `run-notify` writes only the local feed.

When `hook` is non-empty and a run produces at least one new fact, `check.sh`
validates `hook` before execution:

1. Absolute path with no `..` components (`not-absolute`).
2. Exists (`missing`) and is a regular file, not a symlink, directory, or FIFO
   (`not-regular`, verified with `lstat` and `O_NOFOLLOW` + `fstat`).
3. Owned by the current user (`wrong-owner`).
4. Not world-writable (`world-writable`) and not group-writable (`group-writable`).
5. Executable by the owner (`not-executable`).
6. Ancestor directories are root- or user-owned, not non-user symlinks, and
   not group- or world-writable without the sticky bit (`unsafe-dir`).

If any guard fails, `hook` is never executed; one `notify-refused` line is
appended to `feed` beside the batch, stdout stays empty, and the check exits `0`.

If all guards pass, `check.sh` runs `hook` once for the batch with the new JSONL
lines on stdin via:

```text
env -i PATH=/usr/bin:/bin HOME="$HOME" LANG=C.UTF-8 timeout 10 <hook>
```

On Linux, `check.sh` keeps the validated `O_NOFOLLOW` descriptor open across
feed and snapshot persistence and dispatches `/proc/self/fd/<fd>` so a
pathname swap cannot substitute another file. No `GH_TOKEN`, `GITHUB_TOKEN`,
`*_API_KEY`, or `WIZLOOP_PARAM_*` environment variable is passed to `hook`.
Hook stdout and stderr are discarded so the loop stays quiet. At `10s`,
`check.sh` hard-stops (`SIGKILL`) the hook's entire process group (even if
`SIGTERM` is trapped) and exits `2` after the feed and snapshot have already
been saved.

## User-owned hook recipes

These examples live outside WizLoops (for example in `$HOME/.local/bin/`,
`chmod 0700`) and use your own `curl` binary and your own `0600` credential
file. Replace the synthetic `example.invalid` endpoints with your own.

### Push topic (ntfy-style)

```sh
#!/bin/sh
set -eu
topic_url=$(cat "$HOME/.config/openwiz/ntfy-topic-url")
payload=$(cat)
[ -n "$payload" ] || exit 0
printf '%s\n' "$payload" | curl -fsS --max-time 8 \
  -H 'Title: OpenWiz run summary' \
  -H 'Content-Type: text/plain; charset=utf-8' \
  --data-binary @- \
  "$topic_url" > /dev/null
```

Example `$HOME/.config/openwiz/ntfy-topic-url` (`chmod 0600`):
`https://ntfy.example.invalid/openwiz-syn-topic`.

### Chat webhook (Slack / Discord-style)

```sh
#!/bin/sh
set -eu
webhook_url=$(cat "$HOME/.config/openwiz/chat-webhook-url")
body=$(python3 -I -c 'import json, sys; print(json.dumps({"text": sys.stdin.read().strip()}))')
[ -n "$body" ] || exit 0
printf '%s' "$body" | curl -fsS --max-time 8 \
  -H 'Content-Type: application/json' \
  --data-binary @- \
  "$webhook_url" > /dev/null
```

Example `$HOME/.config/openwiz/chat-webhook-url` (`chmod 0600`):
`https://hooks.example.invalid/services/SYN000/SYN000/synthetic-token`.
