#!/bin/sh
set -eu

fail() {
    printf 'settings backup check: %s\n' "$1" >&2
    exit 2
}

branch=refs/heads/openwiz/settings
git rev-parse --git-dir >/dev/null 2>&1 || fail 'cannot read the local repository'
if git show-ref --verify --quiet "$branch" 2>/dev/null; then
    local_tip=$(git rev-parse --verify "$branch^{commit}" 2>/dev/null) ||
        fail 'cannot read the local backup branch'
elif [ "$?" -eq 1 ]; then
    ref_diagnostics=$(git for-each-ref --format='' "$branch" 2>&1) ||
        fail 'cannot read the local backup branch'
    [ -z "$ref_diagnostics" ] || fail 'cannot read the local backup branch'
    exit 0
else
    fail 'cannot read the local backup branch'
fi

advertised=$(git ls-remote --heads origin "$branch" 2>/dev/null) ||
    fail 'cannot read the backup branch on origin'
remote_tip=$(printf '%s\n' "$advertised" | awk -v branch="$branch" '$2 == branch {print $1}')

set -- "$local_tip"
if [ -n "$remote_tip" ]; then
    git fetch --quiet --no-tags --no-prune --no-recurse-submodules \
        --no-auto-maintenance --no-write-fetch-head --refmap= origin "$remote_tip" 2>/dev/null ||
        fail 'cannot refresh the backup branch from origin'
    set -- "$local_tip" "^$remote_tip"
fi

count=$(git rev-list --count "$@" -- 2>/dev/null) || fail 'cannot count local backup commits'
if [ "$count" -gt 0 ]; then
    printf '%s\n' "$count"
fi
