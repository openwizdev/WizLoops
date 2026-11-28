#!/bin/sh
set -eu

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
}' 2>/dev/null) || exit 2

printf '%s' "$response" | python3 -I -c '
import json, sys

for issue in json.load(sys.stdin)["data"]["repository"]["issues"]["nodes"]:
    print("#" + str(issue["number"]))
'
