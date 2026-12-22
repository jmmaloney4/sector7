#!/usr/bin/env bash
set -euo pipefail

script_dir=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=post-adr-status-comment-body.sh
source "${script_dir}/post-adr-status-comment-body.sh"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

bash -n "${script_dir}/post-adr-status-comment.sh"
bash -n "${script_dir}/post-adr-status-comment-body.sh"

workflow_yml="${ADR_WORKFLOW:-$script_dir/adr-management.yml}"
[[ -f $workflow_yml ]] || fail "workflow not found: $workflow_yml"
grep -q 'CHECK_OUTCOME: \${{ steps.check.outcome }}' "$workflow_yml" ||
  fail "workflow must pass CHECK_OUTCOME from steps.check.outcome"
grep -q 'post-adr-status-comment.sh' "$workflow_yml" ||
  fail "workflow must invoke post-adr-status-comment.sh"
grep -q 'RELEASED_NUMBERS: \${{ steps.reserve.outputs.released_numbers }}' "$workflow_yml" ||
  fail "workflow must pass RELEASED_NUMBERS from reserve step"
grep -q 'expected_head: \${{ inputs.expected_head || github.event.pull_request.head.sha }}' "$workflow_yml" ||
  fail "workflow must pass expected_head from input or pull_request head"

expect_contains() {
  local body="$1" needle="$2"
  grep -qF -- "$needle" <<<"$body" || fail "expected body to contain '$needle'; got:
$body"
}

expect_not_contains() {
  local body="$1" needle="$2"
  if grep -qF -- "$needle" <<<"$body"; then
    fail "expected body not to contain '$needle'; got:
$body"
  fi
}

ADR_GLOB='docs/*.md'
BASE_REF=main
RESERVATION_REF=adr-reservations

body=$(build_adr_status_body)
expect_contains "$body" 'ADR conflict check ran'
expect_contains "$body" 'passed with no conflicts'

body=$(HAS_CONFLICT=true build_adr_status_body)
expect_contains "$body" 'ADR conflict check failed'

body=$(CHECK_OUTCOME=failure build_adr_status_body)
expect_contains "$body" 'ADR check did not finish'
expect_not_contains "$body" 'passed with no conflicts'

body=$(CHECK_OUTCOME=skipped build_adr_status_body)
expect_contains "$body" 'ADR check did not finish'

body=$(HAS_CONFLICT=true CHECK_OUTCOME=failure build_adr_status_body)
expect_contains "$body" 'ADR conflict check failed'
expect_not_contains "$body" 'did not finish'

body=$(RELEASED_NUMBERS=997 HAS_TOUCHED_ADRS=false build_adr_status_body)
expect_contains "$body" 'Released previously reserved ADR number(s) 997'

body=$(RESERVED_NUMBERS=426 RELEASED_NUMBERS=427 build_adr_status_body)
expect_contains "$body" 'Reserved ADR number(s) 426'
expect_contains "$body" 'Released previously reserved ADR number(s) 427'

echo "gha-post-adr-status-comment ok"
