#!/bin/sh
set -eu

check=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)/check.sh
sandbox=$(mktemp -d)
trap 'rm -rf "$sandbox"' EXIT
unset GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_COUNT=0
export GIT_ALLOW_PROTOCOL=file

fail() {
    printf 'FAIL: %s\n' "$1" >&2
    exit 1
}

git init -q --bare "$sandbox/remote.git"
git init -q -b main "$sandbox/home"
cd "$sandbox/home"
git config user.name 'Synthetic Builder'
git config user.email builder@example.com
git remote add origin "$sandbox/remote.git"
git checkout -q --orphan openwiz/settings
printf 'initial\n' > settings.json
git add settings.json
git commit -qm 'Initial backup'
git push -q origin openwiz/settings
printf 'second\n' > settings.json
git commit -qam 'Second backup'
ahead=$(git rev-parse HEAD)
git checkout -qb main HEAD^
printf 'dirty working copy\n' > settings.json
printf 'untracked file\n' > local.txt
cp settings.json local.txt "$sandbox"

remote_refs() {
    git --git-dir="$sandbox/remote.git" for-each-ref --format='%(refname) %(objectname)'
}

expect_check() {
    label=$1
    expected_status=$2
    expected_output=$3
    remote_refs > "$sandbox/remote-before"
    git for-each-ref > "$sandbox/local-before"
    git symbolic-ref HEAD > "$sandbox/head-before"
    git ls-files --stage > "$sandbox/index-before"
    printf 'existing fetch record\n' > .git/FETCH_HEAD
    cp .git/FETCH_HEAD "$sandbox/fetch-before"
    status=0
    sh "$check" > "$sandbox/stdout" 2> "$sandbox/stderr" || status=$?
    printf '%s' "$expected_output" > "$sandbox/expected"
    cmp -s "$sandbox/expected" "$sandbox/stdout" || fail "$label: unexpected stdout"
    test "$status" -eq "$expected_status" || fail "$label: unexpected exit status"

    remote_refs > "$sandbox/remote-after"
    git for-each-ref > "$sandbox/local-after"
    git symbolic-ref HEAD > "$sandbox/head-after"
    git ls-files --stage > "$sandbox/index-after"
    for state in remote local head index; do
        cmp -s "$sandbox/$state-before" "$sandbox/$state-after" ||
            fail "$label: $state changed"
    done
    cmp -s "$sandbox/fetch-before" .git/FETCH_HEAD || fail "$label: FETCH_HEAD changed"
    cmp -s "$sandbox/settings.json" settings.json || fail "$label: tracked file changed"
    cmp -s "$sandbox/local.txt" local.txt || fail "$label: untracked file changed"
    printf 'PASS: %s\n' "$label"
}

# comment-ok: The new check owns backup counts; this stale ref used to hide an unpushed commit.
git update-ref refs/remotes/origin/openwiz/settings "$ahead"
expect_check 'ahead with misleading tracking ref' 0 '1
'

# comment-ok: A push by URL advances the remote without updating the home tracking ref.
git update-ref refs/remotes/origin/openwiz/settings HEAD
git push -q "$sandbox/remote.git" openwiz/settings
expect_check 'already pushed with stale tracking ref' 0 ''

# comment-ok: The remote adds an unseen settings commit and an unrelated branch.
git clone -q -b openwiz/settings "$sandbox/remote.git" "$sandbox/peer"
git -C "$sandbox/peer" config user.name 'Synthetic Builder'
git -C "$sandbox/peer" config user.email builder@example.com
git -C "$sandbox/peer" commit --allow-empty -qm 'Remote backup'
git -C "$sandbox/peer" push -q origin openwiz/settings
git -C "$sandbox/peer" commit --allow-empty -qm 'Unrelated commit'
unrelated=$(git -C "$sandbox/peer" rev-parse HEAD)
git -C "$sandbox/peer" push -q origin HEAD:refs/heads/unrelated
expect_check 'remote advanced from another checkout' 0 ''
if git cat-file -e "$unrelated" 2>/dev/null; then
    fail 'refresh downloaded an unrelated branch'
fi

# comment-ok: A stale tracking ref must not hide a missing backup branch.
git push -q "$sandbox/remote.git" :openwiz/settings
expect_check 'remote branch uncreated' 0 '2
'

# comment-ok: Git diagnostic text can contain private paths; the check must fail with fixed text.
git remote set-url origin "$sandbox/unreadable-remote"
expect_check 'unreadable remote' 2 ''
printf 'settings backup check: cannot read the backup branch on origin\n' > "$sandbox/expected"
cmp -s "$sandbox/expected" "$sandbox/stderr" || fail 'unreadable remote: unexpected stderr'

# comment-ok: No local branch means no backup work even when the remote is unreadable.
git branch -D openwiz/settings >/dev/null
expect_check 'local branch uncreated' 0 ''
