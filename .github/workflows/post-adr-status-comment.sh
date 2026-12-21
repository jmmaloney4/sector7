#!/usr/bin/env bash
# Posts the sticky ADR status comment for adr-management.yml.
set -euo pipefail

for var in GH_TOKEN GH_REPO PR_NUMBER ADR_GLOB; do
  [ -n "${!var:-}" ] || {
    echo "Error: ${var} is required" >&2
    exit 1
  }
done

# shellcheck source=post-adr-status-comment-body.sh
source "$(cd "$(dirname "$0")" && pwd)/post-adr-status-comment-body.sh"

body=$(build_adr_status_body)
MARKER="<!-- adr-status-bot -->"

comment_ids=$(gh api \
  "repos/${GH_REPO}/issues/${PR_NUMBER}/comments" \
  --paginate \
  --jq ".[] | select(.body | contains(\"${MARKER}\")) | .id")
COMMENT_ID=$(printf '%s\n' "$comment_ids" | awk 'NF { print; exit }')

if [ -n "$COMMENT_ID" ]; then
  gh api \
    --method PATCH \
    "repos/${GH_REPO}/issues/comments/${COMMENT_ID}" \
    --field body="$body"
else
  gh pr comment "$PR_NUMBER" --body "$body" --repo "$GH_REPO"
fi
