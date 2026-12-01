#!/bin/sh
set -eu

repo=${WIZLOOP_PARAM_REPO:-}
spec=${WIZLOOP_PARAM_SPEC:-}
helper=${WIZLOOP_PARAM_FLEET_SH:-}

fail() { printf 'github-events: %s\n' "$1" >&2; exit 2; }
case $repo in
  */*/* | /* | */ | *[!A-Za-z0-9._/-]*) fail 'repo must be owner/name' ;;
  ?*/?*) ;;
  *) fail 'repo must be owner/name' ;;
esac
case $spec in
  '' | 0* | *[!0-9]*) fail 'spec must be a positive issue number' ;;
esac
[ -f "$helper" ] && [ -r "$helper" ] || fail 'cannot read the launch-fleet helper'

GH_REPO=$repo
export GH_REPO
due_lines=$(sh -- "$helper" spec "$spec" </dev/null 2>/dev/null) || fail "spec #$spec poll failed"
if [ -n "$due_lines" ]; then
  printf '%s\n' "$due_lines"
fi
