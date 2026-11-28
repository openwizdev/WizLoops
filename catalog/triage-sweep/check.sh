#!/bin/sh
set -eu

fail() {
  printf '%s\n' 'triage-sweep: could not read a complete issue list' >&2
  exit 2
}

response=$(gh api graphql -F 'owner={owner}' -F 'name={repo}' -f 'query=
query($owner: String!, $name: String!) {
  repository(owner: $owner, name: $name) {
    issues(first: 50, states: OPEN) {
      totalCount
      pageInfo { hasNextPage }
      nodes {
        number
        parent { number }
        subIssuesSummary { total }
        labels(first: 100) {
          totalCount
          pageInfo { hasNextPage }
          nodes { name }
        }
      }
    }
  }
}' 2>/dev/null) || fail

printf '%s' "$response" | python3 -I -c '
import json
import sys

TRIAGE_LABELS = {"needs-triage", "needs-info", "ready-for-agent", "ready-for-human", "wontfix"}

def unique_object(pairs):
    fields = dict(pairs)
    if len(fields) != len(pairs):
        raise ValueError
    return fields

def record(value, *fields):
    if not isinstance(value, dict) or value.keys() != set(fields):
        raise ValueError
    return value

def integer(value, minimum=0):
    if type(value) is not int or value < minimum:
        raise ValueError
    return value

def complete_nodes(connection, limit):
    page = record(connection, "totalCount", "pageInfo", "nodes")
    nodes = page["nodes"]
    count = integer(page["totalCount"])
    if (record(page["pageInfo"], "hasNextPage")["hasNextPage"] is not False
            or not isinstance(nodes, list) or len(nodes) != count or count > limit):
        raise ValueError
    return nodes

def eligible_numbers(response):
    body = record(response, "data")
    data = record(body["data"], "repository")
    repo = record(data["repository"], "issues")
    seen = set()
    for node in complete_nodes(repo["issues"], 50):
        issue = record(node, "number", "parent", "subIssuesSummary", "labels")
        number = integer(issue["number"], minimum=1)
        if number in seen:
            raise ValueError
        seen.add(number)
        parent = issue["parent"]
        if parent is not None:
            integer(record(parent, "number")["number"], minimum=1)
        children = integer(record(issue["subIssuesSummary"], "total")["total"])
        labels = set()
        for label in complete_nodes(issue["labels"], 100):
            name = record(label, "name")["name"]
            if not isinstance(name, str) or not name:
                raise ValueError
            labels.add(name.casefold())
        if parent is None and children == 0 and labels.isdisjoint(TRIAGE_LABELS):
            yield number

response = json.load(sys.stdin, object_pairs_hook=unique_object)
lines = [f"#{number}\n" for number in eligible_numbers(response)]
sys.stdout.writelines(lines)
' 2>/dev/null || fail
