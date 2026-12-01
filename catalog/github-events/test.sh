#!/bin/sh
# Protect the catalog fallback and its check at the rendered shell entry point.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
cd "$here/../.."
. catalog/test-params.sh
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
openwiz=${OPENWIZ:-openwiz}

# A leftover webhook key or malformed cron must fail in the real catalog validator.
if ! "$openwiz" loop validate --json --catalog -- catalog > "$work/catalog.json"; then
  jq -r '.files[].refusals[] | [(.file | split("/") | last), .code, .field] | join(" ")' \
    "$work/catalog.json" >&2
  fail 'the catalog must accept the polling loop'
fi
jq -e '.exit_code == 0' "$work/catalog.json" >/dev/null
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
