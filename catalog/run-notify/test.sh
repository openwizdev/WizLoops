#!/bin/sh
set -eu
here=$(cd "$(dirname "$0")" && pwd)
. "$here/../test-params.sh"
loop="$here/../run-notify.md"
fixtures="$here/fixtures"

[ -f "$loop" ] || { echo 'FAIL catches: missing run-notify catalog entry'; exit 1; }
[ -f "$here/check.sh" ] || { echo 'FAIL catches: missing run-notify check script'; exit 1; }

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export HOME="$work/home with spaces"
mkdir -m 0700 "$HOME"
mkdir -p "$work/bin"

cat > "$work/bin/openwiz" <<'OW'
#!/bin/sh
if [ -n "${FAKE_OPENWIZ_ARGS-}" ]; then
  printf '%s\n' "$@" > "$FAKE_OPENWIZ_ARGS"
fi
if [ "${FAKE_OPENWIZ_MODE-}" = fail ]; then
  echo 'openwiz: receipt: synthetic read failure' >&2
  exit 1
fi
if [ "${FAKE_OPENWIZ_MODE-}" = truncated ]; then
  printf '{"schema":"openwiz.receipt.v1","kind":'
  exit 0
fi
cat "$FAKE_OPENWIZ_FIXTURE"
OW
chmod 0700 "$work/bin/openwiz"

hook="$work/hook-ok.sh"
cat > "$hook" <<'HK'
#!/bin/sh
count_file="${HOME}/hook-count"
n=0
[ -f "$count_file" ] && n=$(cat "$count_file")
printf '%s\n' $((n + 1)) > "$count_file"
env > "${HOME}/hook-env"
cat > "${HOME}/hook-stdin"
echo 'noisy hook stdout that must never wake an agent'
echo 'noisy hook stderr' >&2
HK
chmod 0700 "$hook"

feed_dir="$work/feed-dir"
feed="$feed_dir/summary.jsonl"

run_check() {
  sh_bin=$1
  fixture=$2
  mode=${3:-ok}
  out_file="$work/stdout"
  err_file="$work/stderr"
  rc=0
  PATH="$work/bin:/usr/bin:/bin" \
    FAKE_OPENWIZ_FIXTURE="$fixture" \
    FAKE_OPENWIZ_MODE="$mode" \
    FAKE_OPENWIZ_ARGS="$work/openwiz-args" \
    GH_TOKEN="synthetic-gh-token" \
    GITHUB_TOKEN="synthetic-github-token" \
    OPENAI_API_KEY="synthetic-openai-key" \
    ANTHROPIC_API_KEY="synthetic-anthropic-key" \
    CUSTOM_API_KEY="synthetic-custom-key" \
    $sh_bin "$work/rendered.sh" >"$out_file" 2>"$err_file" || rc=$?
}

json_params() {
  python3 -I - "$1" "$2" "$3" "$4" <<'PY'
import json, sys
repo, spec, feed, hook = sys.argv[1:5]
spec_val = int(spec) if spec.isdigit() and not spec.startswith("0") else spec
print(json.dumps({"repo": repo, "spec": spec_val, "feed": feed, "hook": hook}))
PY
}

render_check "$loop" "$work/rendered.sh" "$(json_params 'example-org/example-repo' '412' "$feed" "$hook")"
chmod 0700 "$work/rendered.sh"
run_check dash "$fixtures/receipt-initial.json"
[ "$rc" -eq 0 ] || { echo "FAIL initial run rc=$rc: $(cat "$work/stderr")"; exit 1; }
[ ! -s "$work/stdout" ] || { echo "FAIL stdout not empty: $(cat "$work/stdout")"; exit 1; }
[ "$(cat "$work/openwiz-args")" = "$(printf 'receipt\n412\n--json')" ] || { echo "FAIL bad openwiz argv"; exit 1; }
python3 -I - "$feed_dir" "$feed" "$HOME/hook-env" "$HOME/hook-stdin" "$HOME/hook-count" <<'PY'
import json, os, stat, sys
feed_dir, feed, env_path, stdin_path, count_path = sys.argv[1:6]
assert stat.S_IMODE(os.stat(feed_dir).st_mode) == 0o700, oct(os.stat(feed_dir).st_mode)
assert stat.S_IMODE(os.stat(feed).st_mode) == 0o600, oct(os.stat(feed).st_mode)
assert open(count_path).read().strip() == "1"
feed_text = open(feed, encoding="utf-8").read()
assert open(stdin_path, encoding="utf-8").read() == feed_text
for banned in ("secret title leak guard", "not merged yet", "build #413"):
    assert banned not in feed_text, banned
rows = [json.loads(line) for line in feed_text.splitlines()]
want = [
    (413, "agent", "working"),
    (413, "cost", "unmetered"),
    (414, "agent", "done"),
    (414, "review", "reviewing"),
    (414, "cost", "unmetered"),
    (415, "agent", "asking"),
    (415, "cost", "unmetered"),
]
assert len(rows) == len(want), rows
for row, (ticket, kind, state) in zip(rows, want):
    assert set(row.keys()) == {"schema", "at", "repo", "spec", "ticket", "kind", "state"}, row
    assert row["schema"] == "openwiz.run-summary.v1"
    assert row["at"] == "2030-01-14T10:00:00Z"
    assert row["repo"] == "example-org/example-repo"
    assert row["spec"] == 412 and type(row["spec"]) is int
    assert row["ticket"] == ticket and type(row["ticket"]) is int
    assert row["kind"] == kind and row["state"] == state
env_lines = open(env_path, encoding="utf-8").read().splitlines()
env_map = dict(line.split("=", 1) for line in env_lines if "=" in line)
assert env_map.get("PATH") == "/usr/bin:/bin", env_map
assert env_map.get("LANG") == "C.UTF-8", env_map
assert env_map.get("HOME") == os.environ["HOME"], env_map
for key in env_map:
    assert key not in ("GH_TOKEN", "GITHUB_TOKEN"), key
    assert not key.endswith("_API_KEY"), key
    assert not key.startswith("WIZLOOP_PARAM_"), key
PY
echo 'ok catches: leaked token env vars to hook, wrong feed permissions, or non-empty stdout'

before_feed="$work/before-feed"
cp "$feed" "$before_feed"
run_check dash "$fixtures/receipt-initial.json"
[ "$rc" -eq 0 ] || { echo "FAIL no-change run rc=$rc"; exit 1; }
[ ! -s "$work/stdout" ] || { echo "FAIL no-change stdout not empty"; exit 1; }
cmp -s "$feed" "$before_feed" || { echo "FAIL no-change appended to feed"; exit 1; }
[ "$(cat "$HOME/hook-count")" = "1" ] || { echo "FAIL no-change ran hook"; exit 1; }
echo 'ok catches: duplicate feed lines or repeated hook runs when receipt is unchanged'

run_check dash "$fixtures/receipt-updated.json"
[ "$rc" -eq 0 ] || { echo "FAIL updated run rc=$rc: $(cat "$work/stderr")"; exit 1; }
[ ! -s "$work/stdout" ] || { echo "FAIL updated stdout not empty"; exit 1; }
[ "$(cat "$HOME/hook-count")" = "2" ] || { echo "FAIL updated run did not invoke hook once"; exit 1; }
python3 -I - "$before_feed" "$feed" "$HOME/hook-stdin" <<'PY'
import json, sys
before = open(sys.argv[1], encoding="utf-8").read()
after = open(sys.argv[2], encoding="utf-8").read()
stdin = open(sys.argv[3], encoding="utf-8").read()
assert after.startswith(before), "existing feed lines were not preserved"
delta = after[len(before):]
assert stdin == delta, (stdin, delta)
rows = [json.loads(line) for line in delta.splitlines()]
got = [(r["ticket"], r["kind"], r["state"], r["at"]) for r in rows]
want = [
    (413, "agent", "done", "2030-01-14T10:20:00Z"),
    (413, "review", "reviewing", "2030-01-14T10:20:00Z"),
    (414, "review", "approved", "2030-01-14T10:20:00Z"),
    (414, "cost", "metered", "2030-01-14T10:20:00Z"),
    (414, "merged", "merged", "2030-01-14T10:20:00Z"),
]
assert got == want, (got, want)
PY
echo 'ok catches: missing state transitions, re-emitting unchanged facts, or clobbering existing feed lines'

for bad_case in world group symlink relative missing noexec owner; do
  case_dir="$work/guard-$bad_case"
  mkdir -p "$case_dir"
  marker="$case_dir/ran"
  case_feed="$case_dir/feed/summary.jsonl"
  bad_hook="$case_dir/hook.sh"
  cat > "$bad_hook" <<HK
#!/bin/sh
echo ran > "$marker"
HK
  chmod 0700 "$bad_hook"
  target_hook="$bad_hook"
  want_state=""
  case "$bad_case" in
    world) chmod 0777 "$bad_hook"; want_state=world-writable ;;
    group) chmod 0770 "$bad_hook"; want_state=group-writable ;;
    symlink) target_hook="$case_dir/link.sh"; ln -s "$bad_hook" "$target_hook"; want_state=not-regular ;;
    relative) target_hook="relative/hook.sh"; want_state=not-absolute ;;
    missing) target_hook="$case_dir/does-not-exist.sh"; want_state=missing ;;
    noexec) chmod 0600 "$bad_hook"; want_state=not-executable ;;
    owner) target_hook="/bin/true"; want_state=wrong-owner ;;
  esac
  render_check "$loop" "$work/rendered.sh" "$(json_params 'example-org/example-repo' '412' "$case_feed" "$target_hook")"
  chmod 0700 "$work/rendered.sh"
  run_check dash "$fixtures/receipt-initial.json"
  [ "$rc" -eq 0 ] || { echo "FAIL guard $bad_case rc=$rc: $(cat "$work/stderr")"; exit 1; }
  [ ! -s "$work/stdout" ] || { echo "FAIL guard $bad_case stdout not empty"; exit 1; }
  [ ! -e "$marker" ] || { echo "FAIL guard $bad_case executed unsafe hook"; exit 1; }
  python3 -I - "$case_feed" "$want_state" <<'PY'
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8").read().splitlines()]
refused = [r for r in rows if r["kind"] == "notify-refused"]
assert len(refused) == 1, refused
r = refused[0]
assert set(r.keys()) == {"schema", "at", "repo", "spec", "ticket", "kind", "state"}, r
assert r["schema"] == "openwiz.run-summary.v1"
assert r["ticket"] == 0 and r["state"] == sys.argv[2], r
PY
done
echo 'ok catches: unsafe hook execution on world-writable, group-writable, wrong-owner, symlink, relative, missing, or non-executable hooks'

slow_dir="$work/timeout-case"
mkdir -p "$slow_dir"
slow_hook="$slow_dir/slow.sh"
cat > "$slow_hook" <<HK
#!/bin/sh
echo started > "$slow_dir/started"
sleep 60
echo finished > "$slow_dir/finished"
HK
chmod 0700 "$slow_hook"
slow_feed="$slow_dir/feed/summary.jsonl"
render_check "$loop" "$work/rendered.sh" "$(json_params 'example-org/example-repo' '412' "$slow_feed" "$slow_hook")"
chmod 0700 "$work/rendered.sh"
t0=$(python3 -I -c 'import time; print(int(time.monotonic()))')
run_check dash "$fixtures/receipt-initial.json"
t1=$(python3 -I -c 'import time; print(int(time.monotonic()))')
elapsed=$((t1 - t0))
[ "$rc" -eq 2 ] || { echo "FAIL timeout rc=$rc want 2"; exit 1; }
[ ! -s "$work/stdout" ] || { echo "FAIL timeout stdout not empty"; exit 1; }
[ -s "$work/stderr" ] || { echo "FAIL timeout missing stderr diagnostic"; exit 1; }
[ -f "$slow_dir/started" ] || { echo "FAIL slow hook never started"; exit 1; }
[ ! -e "$slow_dir/finished" ] || { echo "FAIL slow hook finished past timeout"; exit 1; }
[ "$elapsed" -ge 9 ] && [ "$elapsed" -le 20 ] || { echo "FAIL timeout elapsed=${elapsed}s"; exit 1; }
echo 'ok catches: a hanging hook blocking the check past timeout 10 or waking an agent'

nohook_feed="$work/nohook/summary.jsonl"
render_check "$loop" "$work/rendered.sh" "$(json_params 'example-org/example-repo' '412' "$nohook_feed" '')"
chmod 0700 "$work/rendered.sh"
run_check dash "$fixtures/receipt-initial.json"
[ "$rc" -eq 0 ] || { echo "FAIL empty hook rc=$rc: $(cat "$work/stderr")"; exit 1; }
[ ! -s "$work/stdout" ] || { echo "FAIL empty hook stdout not empty"; exit 1; }
! grep -q 'notify-refused' "$nohook_feed" || { echo "FAIL empty hook wrote notify-refused"; exit 1; }
echo 'ok catches: empty opt-in hook failing or emitting notify-refused'

fail_dir="$work/fail-preserve"
fail_feed="$fail_dir/summary.jsonl"
render_check "$loop" "$work/rendered.sh" "$(json_params 'example-org/example-repo' '412' "$fail_feed" "$hook")"
chmod 0700 "$work/rendered.sh"
rm -f "$HOME/hook-count"
run_check dash "$fixtures/receipt-initial.json"
[ "$rc" -eq 0 ] || { echo "FAIL seed failed"; exit 1; }
snap_before="$work/snap-before"
python3 -I - "$fail_dir" "$snap_before" <<'PY'
import json, pathlib, sys
d = pathlib.Path(sys.argv[1])
state = {p.name: p.read_text(encoding="utf-8") for p in sorted(d.iterdir()) if p.is_file()}
open(sys.argv[2], "w", encoding="utf-8").write(json.dumps(state, sort_keys=True))
PY
for fail_case in fail truncated partial wrong-repo duplicate; do
  case "$fail_case" in
    fail) run_check dash "$fixtures/receipt-initial.json" fail ;;
    truncated) run_check dash "$fixtures/receipt-initial.json" truncated ;;
    partial) run_check dash "$fixtures/receipt-partial.json" ok ;;
    wrong-repo) run_check dash "$fixtures/receipt-wrong-repo.json" ok ;;
    duplicate) run_check dash "$fixtures/receipt-duplicate-ticket.json" ok ;;
  esac
  [ "$rc" -eq 2 ] || { echo "FAIL failure-case $fail_case rc=$rc want 2"; exit 1; }
  [ ! -s "$work/stdout" ] || { echo "FAIL failure-case $fail_case stdout not empty"; exit 1; }
  [ -s "$work/stderr" ] || { echo "FAIL failure-case $fail_case stderr empty"; exit 1; }
  [ "$(cat "$HOME/hook-count")" = "1" ] || { echo "FAIL failure-case $fail_case invoked hook"; exit 1; }
  python3 -I - "$fail_dir" "$snap_before" <<'PY'
import json, pathlib, sys
d = pathlib.Path(sys.argv[1])
now = {p.name: p.read_text(encoding="utf-8") for p in sorted(d.iterdir()) if p.is_file()}
want = json.loads(open(sys.argv[2], encoding="utf-8").read())
assert now == want, (now, want)
PY
done
snap_file=$(ls -A "$fail_dir"/.*.snapshot.json)
cp "$snap_file" "$work/saved-snap"
printf '{corrupt' > "$snap_file"
run_check dash "$fixtures/receipt-updated.json"
[ "$rc" -eq 2 ] && [ ! -s "$work/stdout" ] && [ -s "$work/stderr" ] && [ "$(cat "$HOME/hook-count")" = "1" ] || { echo "FAIL corrupt snapshot accepted"; exit 1; }
mv "$work/saved-snap" "$snap_file"
sym_feed="$work/sym-dir/feed.jsonl"
mkdir -p "$work/sym-dir"
ln -s "$fail_feed" "$sym_feed"
render_check "$loop" "$work/rendered.sh" "$(json_params 'example-org/example-repo' '412' "$sym_feed" '')"
chmod 0700 "$work/rendered.sh"
run_check dash "$fixtures/receipt-initial.json"
[ "$rc" -eq 2 ] && [ ! -s "$work/stdout" ] || { echo "FAIL symlink feed accepted"; exit 1; }
render_check "$loop" "$work/rendered.sh" "$(json_params 'example-org/example-repo' '412' "$fail_feed" "$hook")"
chmod 0700 "$work/rendered.sh"
run_check dash "$fixtures/receipt-updated.json"
[ "$rc" -eq 0 ] || { echo "FAIL retry after failure rc=$rc: $(cat "$work/stderr")"; exit 1; }
[ "$(cat "$HOME/hook-count")" = "2" ] || { echo "FAIL retry did not deliver batch"; exit 1; }
echo 'ok catches: failed, partial, mismatched, or duplicate reads corrupting existing feed or snapshot'

for sh_bin in dash bash "bash --posix"; do
  qtag=$(printf '%s' "$sh_bin" | tr ' ' '_')
  qdir="$work/q-${qtag}'s dir"
  mkdir -p "$qdir"
  qhook="$qdir/my hook's.sh"
  cp "$hook" "$qhook"
  chmod 0700 "$qhook"
  qfeed="$qdir/sub's/run summary.jsonl"
  render_check "$loop" "$work/rendered.sh" "$(json_params 'example-org/example-repo' '412' "$qfeed" "$qhook")"
  chmod 0700 "$work/rendered.sh"
  rm -f "$HOME/hook-count"
  run_check "$sh_bin" "$fixtures/receipt-initial.json"
  [ "$rc" -eq 0 ] || { echo "FAIL quoting ($sh_bin) rc=$rc: $(cat "$work/stderr")"; exit 1; }
  [ ! -s "$work/stdout" ] || { echo "FAIL quoting ($sh_bin) stdout not empty"; exit 1; }
  [ "$(cat "$HOME/hook-count")" = "1" ] || { echo "FAIL quoting ($sh_bin) hook count"; exit 1; }
done
for bad_json in \
  '{"repo":"o/$(touch pwn)","spec":412,"feed":"/tmp/syn-feed.jsonl","hook":""}' \
  '{"repo":"example-org/example-repo","spec":"--help","feed":"/tmp/syn-feed.jsonl","hook":""}' \
  '{"repo":"example-org/example-repo","spec":"01","feed":"/tmp/syn-feed.jsonl","hook":""}' \
  '{"repo":"example-org/example-repo","spec":412,"feed":"relative/feed.jsonl","hook":""}' \
  '{"repo":"example-org/example-repo","spec":412,"feed":"/tmp/a/../b","hook":""}'
do
  render_check "$loop" "$work/rendered.sh" "$bad_json"
  chmod 0700 "$work/rendered.sh"
  (cd "$work" && run_check dash "$fixtures/receipt-initial.json"; [ "$rc" -eq 2 ] && [ ! -s "$work/stdout" ] && [ ! -e "$work/pwn" ]) || {
    echo "FAIL bad param accepted: $bad_json"; exit 1
  }
done
echo 'ok catches: shell injection, quoting breakouts, flag confusion, or POSIX shell incompatibilities'

echo 'all passed'
