#!/usr/bin/env bash
# Tests check-nested-pins.sh against throwaway repositories (no network, no GitHub).
# Each case builds a small history and states what the check must say. The refusals
# are the negative controls: a check that accepted them would pass every case.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
check="${CHECK:-${here}/check-nested-pins.sh}"
[[ -f ${check} ]] || {
  echo "FAIL: ${check} not found" >&2
  exit 1
}

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

new_repo() {
  rm -rf "${work}/r"
  mkdir -p "${work}/r"
  git -C "${work}/r" init -q -b main
  mkdir -p "${work}/r/.github/workflows" "${work}/r/.github/actions/eager-checkout" "${work}/r/.github/actions/other"
  echo v1 >"${work}/r/.github/actions/eager-checkout/main.sh"
  echo v1 >"${work}/r/.github/actions/other/main.sh"
  echo "name: nested" >"${work}/r/.github/workflows/push-nix-image.yml"
  echo "name: outer" >"${work}/r/.github/workflows/nix.yml"
  git -C "${work}/r" add -A
  git -C "${work}/r" commit -q --allow-empty -m c1
}
head_sha() { git -C "${work}/r" rev-parse HEAD; }
commit_file() { # path content message
  mkdir -p "$(dirname "${work}/r/$1")"
  printf '%s\n' "$2" >"${work}/r/$1"
  git -C "${work}/r" add -A
  git -C "${work}/r" commit -q --allow-empty -m "$3"
}
write_outer() { # workflow-pin action-pin
  cat >"${work}/r/.github/workflows/nix.yml" <<EOF
name: outer
jobs:
  image:
    uses: jmmaloney4/sector7/.github/workflows/push-nix-image.yml@$1 # main
  checkout:
    steps:
      # uses: jmmaloney4/sector7/.github/actions/eager-checkout@0000000000000000000000000000000000000000 (a comment is not a pin)
      - uses: jmmaloney4/sector7/.github/actions/eager-checkout@$2 # main
EOF
  git -C "${work}/r" add -A
  git -C "${work}/r" commit -q --allow-empty -m "outer pins"
}
run() { bash "${check}" "${work}/r" 2>&1; }
expect_ok() { # label
  out="$(run)" || fail "$1: expected the check to pass; it said: ${out}"
}
expect_refused() { # label substring
  if out="$(run)"; then fail "$1: expected a refusal, the check passed"; fi
  [[ ${out} == *"$2"* ]] || fail "$1: refusal lacks '$2'; it said: ${out}"
}

# 1. Pins at the current commit pass.
new_repo
p="$(head_sha)"
write_outer "${p}" "${p}"
expect_ok "pins at the commit that last changed the closure"

# 2. Unrelated changes after the pin keep it valid.
commit_file docs/readme.md hello "docs only"
commit_file .github/workflows/unrelated.yml "name: unrelated" "another workflow, outside every closure"
write_outer "${p}" "${p}"
expect_ok "pins stay valid when only unrelated files changed"
# ... but `other` IS in a workflow pin's closure (.github/actions as a whole):
commit_file .github/actions/other/main.sh v2 "other action changed"
write_outer "${p}" "${p}"
# the workflow pin is now stale; the eager-checkout pin is not.
expect_refused "workflow pin behind an action change" "nested pin workflows/push-nix-image.yml@${p:0:8} is stale"
[[ ${out} != *"actions/eager-checkout@"* ]] || fail "the untouched eager-checkout pin was refused: ${out}"

# 3. Bumping the stale pin fixes it.
p2="$(git -C "${work}/r" log -1 --format=%H -- .github/actions/other)"
write_outer "${p2}" "${p}"
expect_ok "workflow pin bumped past the action change"

# 4. The commit under test may change the closure itself (a pin cannot name it).
commit_file .github/workflows/push-nix-image.yml "name: nested v2" "nested workflow changed"
expect_ok "the commit under test changes the nested workflow"
# ... and the next commit must carry the bump.
commit_file docs/readme.md again "next commit"
expect_refused "nested workflow changed one commit ago" "stale"
n="$(git -C "${work}/r" log -1 --format=%H -- .github/workflows/push-nix-image.yml)"
write_outer "${n}" "${p}"
expect_ok "bumped to the commit that changed the nested workflow"

# 5. An action pin goes stale on its own directory.
commit_file .github/actions/eager-checkout/main.sh v2 "eager-checkout changed"
commit_file docs/readme.md more "after"
expect_refused "eager-checkout pin behind a change to it" "actions/eager-checkout@${p:0:8} is stale"

# 6. A pin that is not on this history is refused.
new_repo
p="$(head_sha)"
write_outer "1111111111111111111111111111111111111111" "${p}"
expect_refused "a sha that is not on the history" "is not a commit on this history"

# 7. A short or symbolic pin is refused.
new_repo
p="$(head_sha)"
write_outer "v1.2.3" "${p}"
expect_refused "a tag name" "is not a full commit SHA"
# `@main` is the documented floating ref: never stale, never an error.
write_outer "${p}" "${p}"
printf '%s\n' '  floating:' '    uses: jmmaloney4/sector7/.github/actions/other@main' >>"${work}/r/.github/workflows/nix.yml"
git -C "${work}/r" add -A
git -C "${work}/r" commit -q -m "a floating ref"
expect_ok "a @main reference is floating"
write_outer "${p}" "${p}"
write_outer "${p:0:12}" "${p}"
expect_refused "a short sha" "is not a full commit SHA"

# 8. A pin from a commit ahead of the history is refused (cannot be an ancestor).
new_repo
p="$(head_sha)"
write_outer "${p}" "${p}"
git -C "${work}/r" checkout -q -b side
commit_file docs/readme.md side "side commit"
side="$(head_sha)"
git -C "${work}/r" checkout -q main
write_outer "${side}" "${p}"
expect_refused "a pin on another branch" "is not a commit on this history"

# 9. Nothing to check is an error, not a pass.
new_repo
rm -rf "${work}/r/.github/workflows/nix.yml"
git -C "${work}/r" add -A
git -C "${work}/r" commit -q --allow-empty -m "no pins"
if out="$(run)"; then fail "no pins: expected an error"; fi
[[ ${out} == *"found no nested sector7 pin"* ]] || fail "no pins: wrong message: ${out}"

# 10. A shallow checkout is refused (the check would read a truncated history).
new_repo
p="$(head_sha)"
write_outer "${p}" "${p}"
rm -rf "${work}/s"
git clone -q --depth 1 "file://${work}/r" "${work}/s"
if out="$(bash "${check}" "${work}/s" 2>&1)"; then fail "shallow clone: expected a refusal"; fi
[[ ${out} == *"shallow"* ]] || fail "shallow clone: wrong message: ${out}"

echo "check-nested-pins: all cases passed"
