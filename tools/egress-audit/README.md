# Offline egress audit

Run `python3 -I tools/egress-audit/audit.py` to check the WizLoops inventory. The existing `sh ci/check.sh` command runs the synthetic proofs and checks the production inventory. The audit reads source and the ledger without executing the source, opening a connection, or updating any files.

This scanner is carried from [OpenWiz at `ed2289c2ed778b0ae3ab515b1d150410c1146764`](https://github.com/openwizdev/OpenWiz/blob/ed2289c2ed778b0ae3ab515b1d150410c1146764/tools/egress-audit/audit.py). The adjacent policy copies the operative JSON from the [telemetry contract at that commit](https://github.com/openwizdev/OpenWiz/blob/ed2289c2ed778b0ae3ab515b1d150410c1146764/contracts/telemetry.v1.md#egress-allow-list-reasons). Update that policy from the contract when updating the copy.

The audit requires `catalog/` and `tools/`, scans `runners/` when present, and refuses symlinked roots. It skips test-only files and fixtures. It recognizes known network APIs and commands, including shell commands wrapped in a timeout or split across lines, and the invocation of a configured shell helper. Add a synthetic proof when introducing a new transport or command form that the static scanner needs to recognize.

Each `allowed.json` row records the source path, call, and a fingerprint that stays stable when unrelated lines move. Review authorization before adding a row. Use `owner-started: <operation>` or `opt-in: <settings row>` from the contract. For a breach, file a `needs-triage` issue in OpenWiz and record `breach: #<issue>`. The audit displays those entries and fails on unlisted calls, stale entries, duplicate rows, invalid reasons, or unreadable inputs.
