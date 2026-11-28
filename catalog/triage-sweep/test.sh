#!/bin/sh
set -eu

here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"

cat > gh <<'GH'
#!/bin/sh
printf 'called\n' >> calls
[ "$#" -eq 8 ] && [ "$1 $2 $3 $4 $5 $6 $7" = 'api graphql -F owner={owner} -F name={repo} -f' ] || exit 99
query=$(printf '%s' "$8" | tr -d '[:space:]')
case "$query" in
  'query=query($owner:String!,$name:String!){repository(owner:$owner,name:$name){issues(first:50,states:OPEN){totalCountpageInfo{hasNextPage}nodes{numberparent{number}subIssuesSummary{total}labels(first:100){totalCountpageInfo{hasNextPage}nodes{name}}}}}}') ;;
  *) exit 99 ;;
esac
printf 'allowed read\n' >> calls
printf '%s' "$FAKE_RESPONSE"
if [ "$FAKE_EXIT" -ne 0 ]; then
  printf 'synthetic raw diagnostic\n' >&2
fi
exit "$FAKE_EXIT"
GH
chmod +x gh
PATH="$work:$PATH" python3 -I - "$here/check.sh" <<'PY'
import json
import os
from pathlib import Path
import subprocess
import sys

def page(nodes, *, more=False, total=None):
    return {"totalCount": len(nodes) if total is None else total,
            "nodes": nodes, "pageInfo": {"hasNextPage": more}}

def issue(number, *, parent=None, children=0, labels=()):
    return {"number": number, "parent": parent, "subIssuesSummary": {"total": children},
            "labels": page([{"name": label} for label in labels])}

def response(*issues, **kwargs):
    return {"data": {"repository": {"issues": page(list(issues), **kwargs)}}}

def run(name, payload, stdout="", *, failure=False, gh_exit=0):
    body = json.dumps(payload) if not isinstance(payload, str) else payload
    Path("calls").write_text("")
    result = subprocess.run(["sh", sys.argv[1]], text=True, capture_output=True,
                            env=dict(os.environ, FAKE_RESPONSE=body, FAKE_EXIT=str(gh_exit)))
    expected = (2, "", "triage-sweep: could not read a complete issue list\n") if failure else (0, stdout, "")
    observed = (result.returncode, result.stdout, result.stderr)
    calls = Path("calls").read_text()
    one_read = calls == "called\nallowed read\n"
    if not one_read or observed != expected:
        print(f"FAIL {name}: exit {result.returncode} (wanted {expected[0]}), "
              f"stdout matches: {result.stdout == expected[1]}, stderr matches: {result.stderr == expected[2]}, "
              f"one allowed read: {one_read}")
        return False
    print(f"ok {name}")
    return True

labels = ("needs-triage", "needs-info", "ready-for-agent", "ready-for-human", "wontfix")
mixed = response(issue(11), issue(12, parent={"number": 13}), issue(13, children=1),
                 *(issue(20 + i, labels=[label]) for i, label in enumerate(labels)),
                 issue(25, labels=["Ready-for-Agent"]),
                 issue(30, labels=["documentation"]))
first = issue(11)
last = issue(12)
missing_parent = {key: value for key, value in last.items() if key != "parent"}
short_labels = dict(last, labels=page([], total=1))
partial = dict(response(first), errors=[{"message": "synthetic GraphQL error"}])
fifty = [issue(n, labels=["wontfix"]) for n in range(1, 50)] + [issue(50)]
cases = [
    run("complete empty page is quiet", response()),
    run("mixed page excludes plan graph and every triage label", mixed, "#11\n#30\n"),
    run("complete page of 50 keeps the last eligible issue", response(*fifty), "#50\n"),
    run("issue page with a continuation fails", response(*fifty, more=True, total=51), failure=True),
    run("oversized complete issue page fails", response(*fifty, issue(51)), failure=True),
    run("non-boolean page marker fails", response(first, more=0), failure=True),
    run("duplicate issue nodes fail", response(first, first), failure=True),
    run("count mismatch fails even without a continuation", response(first, total=2), failure=True),
    run("missing parent after an eligible issue fails atomically", response(first, missing_parent), failure=True),
    run("incomplete labels after an eligible issue fail atomically", response(first, short_labels), failure=True),
    run("invalid sub-issue count fails", response(first, issue(12, children=False)), failure=True),
    run("invalid labels fail", response(first, issue(12, labels=[None])), failure=True),
    run("GraphQL errors with partial data fail", partial, failure=True),
    run("malformed response fails", "{", failure=True),
    run("missing repository fails", {"data": {"repository": None}}, failure=True),
    run("duplicate JSON keys fail", '{"data": null, ' + json.dumps(response(first))[1:], failure=True),
    run("command failure discards even valid stdout", response(first), failure=True, gh_exit=1),
]
sys.exit(0 if all(cases) else 1)
PY
