#!/bin/sh
set -eu
here=$(cd "$(dirname "$0")" && pwd)
cd "$here/../.."
. catalog/test-params.sh
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
openwiz=${OPENWIZ:-openwiz}

if ! "$openwiz" loop validate --json --catalog -- catalog > "$work/catalog.json"; then
  jq -r '.files[].refusals[] | [(.file | split("/") | last), .code, .field] | join(" ")' \
    "$work/catalog.json" >&2
  fail 'the catalog must accept the polling loop'
fi
jq -e '.exit_code == 0 and any(.files[]; .id=="github-events" and .result=="valid")' \
  "$work/catalog.json" >/dev/null || fail 'the validator did not read the new loop'
mkdir -p "$work/invalid/github-events"
cp catalog/github-events/check.sh "$work/invalid/github-events/check.sh"
sed 's/"cron": "[^"]*"/"cron": "* * * * * *"/' catalog/github-events.md \
  > "$work/invalid/github-events.md"
rc=0
"$openwiz" loop validate --json --catalog -- "$work/invalid" > "$work/invalid.json" || rc=$?
[ "$rc" -eq 5 ] &&
  jq -e '[.files[].refusals[]] | map({code,field}) == [{code:"bad-cron",field:"trigger.cron"}]' \
    "$work/invalid.json" >/dev/null || fail 'the validator must refuse the invalid cron'
echo 'ok: polling catalog accepts only a valid trigger'

cat > "$work/stand-in.sh" <<'HELPER'
[ "$GH_REPO" = example-org/example-repo ] && [ "$#" -eq 2 ] &&
  [ "$1" = spec ] && [ "$2" = 7 ] || exit 3
case $REPLY in
  partial)
    printf '%s\n' 'start #21: sample (spec #7)'
    printf '%s\n' 'synthetic child diagnostic' >&2
    exit 2
    ;;
  due) printf '%s\n' 'start #21: sample (spec #7)' ;;
esac
HELPER
render() {
  params=$(jq -cn --arg repo "$1" --argjson spec "$2" --arg path "$3" \
    '{repo:$repo,spec:$spec,fleet_sh:$path}')
  render_check catalog/github-events.md "$work/check" "$params"
}
mkdir "$work/checkout"
printf '%s\n' 'existing state' > "$work/checkout/keep.txt"
cp "$work/checkout/keep.txt" "$work/keep"
render example-org/example-repo 7 "$work/stand-in.sh"
run_check() { (cd "$work/checkout" && sh "$work/check") > "$work/out" 2> "$work/err"; }
rc=0
REPLY=partial run_check || rc=$?
[ "$rc" -eq 2 ] && [ ! -s "$work/out" ] &&
  [ "$(cat "$work/err")" = 'github-events: spec #7 poll failed' ] ||
  fail 'the incomplete read exposed a due line or went unreported'
REPLY=due run_check &&
  grep -qx 'start #21: sample (spec #7)' "$work/out" &&
  cmp -s "$work/keep" "$work/checkout/keep.txt" || fail 'the retry changed existing data or lost its due line'
REPLY=idle run_check && [ ! -s "$work/out" ] || fail 'an idle poll was not quiet'
echo 'ok: partial read is reported without a wake; retry preserves existing data and polls the same spec'

refused() {
  rc=0
  REPLY=due run_check || rc=$?
  [ "$rc" -eq 2 ] && [ ! -s "$work/out" ] &&
    grep -Fxq "$1" "$work/err" || fail "missing refusal: $1"
}
render not-a-repository 7 "$work/stand-in.sh"
refused 'github-events: repo must be owner/name'
render example-org/example-repo 0 "$work/stand-in.sh"
refused 'github-events: spec must be a positive issue number'
render example-org/example-repo 7 "$work/missing.sh"
refused 'github-events: cannot read the launch-fleet helper'
echo 'ok: invalid repo, spec and missing helper refuse before waking'

if [ "$#" -gt 0 ]; then
  lane=$(cd "$1" && pwd)
  mkdir "$work/bin"
  cat > "$work/bin/gh" <<'GH'
#!/bin/sh
exec python3 -I -S "$TEST_FLEET_FIXTURE/gh.py" "$@"
GH
  chmod +x "$work/bin/gh"
  export TEST_FLEET_FIXTURE="$lane/fixtures"
  export PATH="$work/bin:$PATH" GH_REPO=synthetic-owner/synthetic-repo
  export FAKE_GH_WORLD="$work/world.json" FAKE_GH_LOG="$work/gh.log"
  export LAUNCH_FLEET_NOW=1793534400 LAUNCH_FLEET_CACHE="$work/cache"
  export LAUNCH_FLEET_REVISION="$lane/fixtures/revision.sh"
  fixture="$lane/fixtures/check.json"
  jq '(.issues[] | select(.number==12)) |= (.state="CLOSED" |
    .comments += [{id:1202, at:"2026-11-01T11:05:00Z", body:"launch-fleet: archived"}])
    | .pulls += [{number:22,base:"main",state:"MERGED",draft:false,
      head:"2222222222222222222222222222222222222222",mergeCommit:"22222222222222222222222222222222222222ec",
      headline:"#12: widget store, green",closes:[12],rollup:"SUCCESS",checks:[],
      mergedAt:"2026-11-01T11:00:00Z",updatedAt:"2026-11-01T11:00:00Z",comments:[],files:[]}]' \
    "$fixture" > "$FAKE_GH_WORLD"
  sh "$LAUNCH_FLEET_REVISION" 10 > "$work/revision"
  fp=$(python3 -I -c 'import hashlib, pathlib, sys; print(hashlib.sha256(pathlib.Path(sys.argv[1]).read_bytes()).hexdigest())' "$work/revision")
  sed "s/@@FP@@/$fp/" "$FAKE_GH_WORLD" > "$work/approved"
  cp "$work/approved" "$FAKE_GH_WORLD"
  render "$GH_REPO" 10 "$lane/fleet.sh"
  run_check &&
    [ "$(cat "$work/out")" = 'start #13: W3: widget page (spec #10)' ] &&
    cmp -s "$work/approved" "$FAKE_GH_WORLD" || fail 'the real poll did not select just spec #10'
  jq '(.issues[] | select(.number==13) | .comments) +=
    ([1301,1302] | map({id:.,at:"2026-11-01T12:00:00Z",body:"launch-fleet: starting"}))' \
    "$FAKE_GH_WORLD" > "$work/claims"
  cp "$work/claims" "$FAKE_GH_WORLD"
  [ "$(sh "$lane/fleet.sh" claim 13 1301 2> "$work/err")" = 'go #13' ] ||
    fail 'the first claim did not win'
  sh "$lane/fleet.sh" claim 13 1302 > "$work/out" 2> "$work/err" &&
    grep -q '^withdraw #13: an older claim' "$work/out" &&
    cmp -s "$work/claims" "$FAKE_GH_WORLD" || fail 'the duplicate claim could start work'
  jq '(.issues[] | select(.number==13) | .comments) |=
    map(if .id==1301 then .body="launch-fleet: start checked" else . end)' \
    "$FAKE_GH_WORLD" > "$work/started"
  cp "$work/started" "$FAKE_GH_WORLD"
  export LAUNCH_FLEET_NOW=1793535000
  run_check && [ ! -s "$work/out" ] &&
    cmp -s "$work/started" "$FAKE_GH_WORLD" || fail 'the later poll ignored the recorded start'
  echo 'ok: pinned fleet selector polls spec #10 and preserves its recorded start on a repeat'
fi
