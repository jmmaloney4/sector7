#!/usr/bin/env bash
# Reservation-ref coverage for check-adr-conflicts (sector7#508).
# Uses local bare repos and a stub gh; does not contact GitHub.
set -euo pipefail

actions_root="${CHECK_ADR_CONFLICTS_ROOT:-$(cd "$(dirname "$0")" && pwd)}"
script="${actions_root}/main.sh"
real_git=$(command -v git)

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

[[ -f $script ]] || fail "script not found: $script"
bash -n "$script"

export GIT_CONFIG_NOSYSTEM=1
export GIT_TERMINAL_PROMPT=0
workdir=$(mktemp -d)
trap 'rm -rf "$workdir"' EXIT
export HOME="$workdir/home"
mkdir -p "$HOME" "$workdir/bin"
git config --global user.name "test"
git config --global user.email "test@example.com"
git config --global commit.gpgsign false
git config --global init.defaultBranch main
git config --global advice.detachedHead false

# Stub gh: record the comment body instead of posting it.
cat >"$workdir/bin/gh" <<EOF
#!/usr/bin/env bash
set -euo pipefail
while [ \$# -gt 0 ]; do
  if [ "\$1" = "--body-file" ]; then cat "\$2" >>"$workdir/comments"; fi
  shift
done
EOF
# Git shim: when \$workdir/stale-listing exists, the next reservation listing
# returns nothing, as if another PR claimed between our listing and our push.
# When \$workdir/fail-push exists, every push fails without reaching the remote.
cat >"$workdir/bin/git" <<EOF
#!/usr/bin/env bash
if [ "\$1" = push ] && [ -e "$workdir/fail-push" ]; then
  echo "shim: push refused" >&2
  exit 1
fi
if [ "\$1" = ls-remote ] && [ "\${3:-}" = 'refs/adr-reservations/*' ] && [ -e "$workdir/stale-listing" ]; then
  rm -f "$workdir/stale-listing"
  exit 0
fi
exec "$real_git" "\$@"
EOF
chmod +x "$workdir/bin/gh" "$workdir/bin/git"
export PATH="$workdir/bin:$PATH"

adr_dir=docs/internal/decisions
origin="$workdir/origin.git"
git init -q --bare "$origin"

base="$workdir/base"
git clone -q "$origin" "$base" 2>/dev/null
mkdir -p "$base/$adr_dir"
printf '# one\n' >"$base/$adr_dir/001-one.md"
printf '# two\n' >"$base/$adr_dir/002-two.md"
git -C "$base" add -A
git -C "$base" commit -qm base
git -C "$base" push -q origin HEAD:main
main_sha=$(git -C "$base" rev-parse HEAD)

# make_pr <pr-number> <adr-file>...: a PR checkout as the workflow sees it.
make_pr() {
  local pr=$1 dir="$workdir/pr-$1"
  shift
  rm -rf "$dir"
  git clone -q "$origin" "$dir"
  git -C "$dir" checkout -q -b "pr-$pr"
  local f
  for f in "$@"; do
    printf '# PR %s\n' "$pr" >"$dir/$adr_dir/$f"
  done
  git -C "$dir" add -A
  git -C "$dir" commit -q --allow-empty -m "pr $pr"
}

# run_check <pr-number> [RESERVE]: run the action; prints its exit code.
run_check() {
  local pr=$1 reserve=${2:-true} rc=0
  : >"$workdir/out"
  : >"$workdir/comments"
  (
    cd "$workdir/pr-$pr"
    BASE_REF=main HEAD_REF="pr-$pr" ADR_GLOB="${GLOB:-$adr_dir/*.md}" PR_NUMBER="$pr" \
      PR_URL="https://github.com/example/repo/pull/$pr" RESERVE="$reserve" \
      GITHUB_OUTPUT="$workdir/out" bash "$script"
  ) >"$workdir/log" 2>&1 || rc=$?
  echo "$rc"
}

ref_sha() {
  git ls-remote "$origin" "refs/adr-reservations/$1" | awk '{ print $1 }'
}

holder_of() {
  git -C "$base" fetch -q origin "refs/adr-reservations/$1"
  git -C "$base" log -1 --format=%B FETCH_HEAD | sed -n 's/^PR-Number: //p'
}

expect_output() {
  grep -qx "$1" "$workdir/out" || {
    cat "$workdir/log" >&2
    fail "$2: expected output '$1', got: $(tr '\n' ' ' <"$workdir/out")"
  }
}

expect_comment() {
  grep -qF -- "$1" "$workdir/comments" || {
    cat "$workdir/comments" >&2
    fail "$2: comment lacks '$1'"
  }
}

# --- audit only: RESERVE=false never creates a ref ---
make_pr 101 003-alpha.md
rc=$(run_check 101 false)
[[ $rc == 0 ]] || fail "audit-only run should pass (rc=$rc)"
[[ -z $(ref_sha 003) ]] || fail "audit-only run must not create a reservation"

# --- case 1: a fresh claim succeeds ---
rc=$(run_check 101)
[[ $rc == 0 ]] || { cat "$workdir/log" >&2; fail "fresh claim should pass (rc=$rc)"; }
expect_output "has_conflict=false" "fresh claim"
expect_output "reserved=003" "fresh claim"
claim_sha=$(ref_sha 003)
[[ -n $claim_sha ]] || fail "fresh claim must create refs/adr-reservations/003"
[[ $(holder_of 003) == 101 ]] || fail "refs/adr-reservations/003 must name PR 101"
echo "ok: fresh claim"

# --- case 2: a re-run by the same PR succeeds and changes nothing ---
rc=$(run_check 101)
[[ $rc == 0 ]] || { cat "$workdir/log" >&2; fail "same-PR re-run should pass (rc=$rc)"; }
expect_output "reserved=003" "same-PR re-run"
[[ $(ref_sha 003) == "$claim_sha" ]] || fail "same-PR re-run must not move the reservation"
echo "ok: same-PR re-run"

# --- case 3: a different PR claiming a held number fails and reports ---
make_pr 202 003-beta.md
rc=$(run_check 202)
[[ $rc == 1 ]] || { cat "$workdir/log" >&2; fail "different-PR claim on a held number must fail (rc=$rc)"; }
expect_output "has_conflict=true" "different-PR claim"
expect_comment "reserved by PR #101" "different-PR claim"
expect_comment "\`$adr_dir/003-beta.md\` → \`004\`" "different-PR claim"
[[ $(ref_sha 003) == "$claim_sha" ]] || fail "a losing PR must not move another PR's reservation"
echo "ok: different-PR claim refused"

# --- case 3b: a lost race (number free at listing, taken at push) reports ---
git -C "$base" push -q origin "$claim_sha:refs/adr-reservations/005"
make_pr 303 005-gamma.md
touch "$workdir/stale-listing"
rc=$(run_check 303)
[[ $rc == 1 ]] || { cat "$workdir/log" >&2; fail "lost race must fail (rc=$rc)"; }
expect_output "has_conflict=true" "lost race"
expect_comment "reserved by PR #101" "lost race"
grep -q "lost the race for ADR 005" "$workdir/log" || fail "lost race must be classified as such"
echo "ok: lost race reported"

# --- case 4: allocation skips reserved numbers ---
# Base uses 001-002; reservations hold 003, 005 and 009. Next free is 010.
git -C "$base" push -q origin "$claim_sha:refs/adr-reservations/009"
make_pr 404 003-delta.md
rc=$(run_check 404)
[[ $rc == 1 ]] || fail "PR 404 should conflict on 003 (rc=$rc)"
expect_comment "\`$adr_dir/003-delta.md\` → \`010\`" "allocation"
echo "ok: next free number skips reservations"

# --- base collision: the PR adds a number main gained after it branched ---
make_pr 505 006-epsilon.md
printf '# six\n' >"$base/$adr_dir/006-six.md"
git -C "$base" add -A
git -C "$base" commit -qm "main gains 006"
git -C "$base" push -q origin HEAD:main
main_sha=$(git -C "$base" rev-parse HEAD)
git -C "$workdir/pr-505" fetch -q origin main
rc=$(run_check 505)
[[ $rc == 1 ]] || fail "number already on main must conflict (rc=$rc)"
expect_comment "\`$adr_dir/006-six.md\` — \`main\`" "base collision"
[[ -z $(ref_sha 006) ]] || fail "a conflicting PR must not reserve"
echo "ok: base collision reported"

# --- renaming an ADR the base branch has is not a conflict ---
make_pr 707
git -C "$workdir/pr-707" mv "$adr_dir/001-one.md" "$adr_dir/001-one-renamed.md"
git -C "$workdir/pr-707" commit -qm "rename 001"
rc=$(run_check 707)
[[ $rc == 0 ]] || { cat "$workdir/log" >&2; fail "renaming a base ADR must not conflict (rc=$rc)"; }
expect_output "has_conflict=false" "rename"
echo "ok: rename is not a conflict"

# --- a failed reservation push still writes defined outputs ---
make_pr 606 020-zeta.md
touch "$workdir/fail-push"
rc=$(run_check 606)
rm -f "$workdir/fail-push"
[[ $rc == 2 ]] || { cat "$workdir/log" >&2; fail "failed reservation push must exit 2 (rc=$rc)"; }
expect_output "has_conflict=error" "failed push"
expect_output "reserved=" "failed push"
[[ -z $(ref_sha 020) ]] || fail "failed push must not leave a reservation"
echo "ok: failed push writes outputs"

# --- an ADR_GLOB with a leading ./ still sees the base branch ---
# The PR branches before main gains 030, so only the base-branch read sees it.
make_pr 808 030-eta.md
printf '# thirty\n' >"$base/$adr_dir/030-thirty.md"
git -C "$base" add -A
git -C "$base" commit -qm "main gains 030"
git -C "$base" push -q origin HEAD:main
main_sha=$(git -C "$base" rev-parse HEAD)
git -C "$workdir/pr-808" fetch -q origin main
rc=$(GLOB="./$adr_dir/*.md" run_check 808)
[[ $rc == 1 ]] || { cat "$workdir/log" >&2; fail "./-prefixed glob must still see main's 030 (rc=$rc)"; }
expect_comment "\`$adr_dir/030-thirty.md\` — \`main\`" "./ glob"
[[ -z $(ref_sha 030) ]] || fail "./-prefixed glob must not reserve a number main uses"
echo "ok: ./-prefixed glob"

# --- an unreadable reservation namespace is an error, not "no reservations" ---
make_pr 909 040-theta.md
git -C "$workdir/pr-909" remote set-url origin "$workdir/missing.git"
rc=$(run_check 909 false)
[[ $rc != 0 ]] || { cat "$workdir/log" >&2; fail "failed reservation listing must fail the run (rc=$rc)"; }
expect_output "has_conflict=error" "failed listing"
echo "ok: failed reservation listing is an error"

# --- nothing ever lands on the base branch ---
[[ $(git ls-remote "$origin" refs/heads/main | awk '{ print $1 }') == "$main_sha" ]] ||
  fail "the action must never push to the base branch"
[[ $(git ls-remote "$origin" 'refs/heads/*' | wc -l) == 1 ]] ||
  fail "the action must not create branches"
echo "ok: base branch untouched"

echo "PASS: check-adr-conflicts"
