#!/usr/bin/env bash
# Post a commit status for nix-warm.yml (zeus#6731).
# usage : post-status.sh <pending|success|failure|error>
# env   : GH_TOKEN, REPO (owner/repo), SHA, CONTEXT, DESC ("warming|warmed <out path>"),
#         plus the runner's GITHUB_API_URL, GITHUB_SERVER_URL, GITHUB_REPOSITORY, GITHUB_RUN_ID.
# The status links to this run; warm-gate.sh quotes that link in its fail-fast message.
set -euo pipefail
state=$1
url="$GITHUB_SERVER_URL/$GITHUB_REPOSITORY/actions/runs/$GITHUB_RUN_ID"
body=$(printf '{"state":"%s","context":"%s","description":"%s","target_url":"%s"}' \
  "$state" "$CONTEXT" "${DESC:0:140}" "$url")
curl -fsS -o /dev/null -X POST \
  -H "Authorization: Bearer $GH_TOKEN" -H 'Accept: application/vnd.github+json' \
  "$GITHUB_API_URL/repos/$REPO/statuses/$SHA" -d "$body"
echo "posted $CONTEXT=$state on $SHA: $DESC"
