#!/usr/bin/env bash
# Coverage for reserve-adr-numbers: a local git remote and a fake `gh` stand in
# for GitHub, so nothing here contacts it.
#
# Each pull request is a clone whose HEAD is the PR head, published as
# refs/pull/<n>/head. run_pr derives the added-ADR list the way the workflow
# does (git diff --diff-filter=A against the base branch) and leaves the exit
# status in LAST_RC, the outputs in LAST_OUT and the log in LAST_LOG.
#
# shellcheck disable=SC2016 # expected output holds literal Markdown backticks
set -euo pipefail

actions_root="${ADR_RESERVE_ROOT:-$(cd "$(dirname "$0")" && pwd)}"
script="${actions_root}/script.sh"
action_yml="${actions_root}/action.yml"
GLOB='docs/internal/decisions/*.md'
RESERVATION_REF=adr-reservations
ADR_DIR=docs/internal/decisions
BOT="GitHub Actions ADR Bot <actions@github.com>"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

[[ -f $script ]] || fail "script not found: $script"
[[ -f $action_yml ]] || fail "action.yml not found: $action_yml"
bash -n "$script"
# An output the workflow reads must be declared here, or it is always empty.
grep -q '^  reservation_ref:' "$action_yml" || fail "action.yml must declare reservation_ref"
for name in has_conflict reserved_numbers released_numbers message stale; do
  grep -q "^  ${name}:" "$action_yml" || fail "action.yml must declare the ${name} output"
done
# An input the script requires must be declared and passed through.
grep -q '^  expected_head:' "$action_yml" || fail "action.yml must declare expected_head"
grep -q '^        EXPECTED_HEAD: ${{ inputs.expected_head }}$' "$action_yml" ||
  fail "action.yml must pass expected_head to the script as EXPECTED_HEAD"
# The workflow hands this action two diffs' output, and an empty added list
# releases a pull request's claims. A failed diff must fail the job, so each of
# those two statements has to end where its command does: nothing may follow
# that turns a failure into an empty list. Rename either variable and this
# pin, together.
workflow_yml="${ADR_WORKFLOW:-$actions_root/../../workflows/adr-management.yml}"
[[ -f $workflow_yml ]] || fail "workflow not found: $workflow_yml"
grep -q '^      expected_head:' "$workflow_yml" ||
  fail "workflow must declare expected_head input"
grep -q 'expected_head: \${{ inputs.expected_head || github.event.pull_request.head.sha }}' "$workflow_yml" ||
  fail "workflow must pass expected_head from input or pull_request head"
diff_lines=$(grep -c -E '^[[:space:]]*(TOUCHED_ADRS|NEW_ADRS)=\$\(git diff ' "$workflow_yml" || true)
whole_lines=$(grep -c -E '^[[:space:]]*(TOUCHED_ADRS|NEW_ADRS)=\$\(git diff .*"\$ADR_GLOB"\)$' "$workflow_yml" || true)
if [ "$diff_lines" -ne 2 ] || [ "$whole_lines" -ne 2 ]; then
  fail "the workflow must not swallow a failed diff, an empty list releases claims: ${whole_lines} of ${diff_lines} diff statements end at their command; expected 2 of 2"
fi

export GIT_CONFIG_NOSYSTEM=1
export GIT_TERMINAL_PROMPT=0
workdir=$(mktemp -d)
trap 'rm -rf "$workdir"' EXIT
export HOME="$workdir/home"
mkdir -p "$HOME"
git config --global user.name "test"
git config --global user.email "test@example.com"
git config --global commit.gpgsign false
git config --global init.defaultBranch main
git config --global --add safe.directory '*'
REAL_GIT=$(command -v git)
export REAL_GIT
# An empty added-ADR list, for the by-hand runs.
empty_list="$workdir/empty.txt"
: >"$empty_list"

# The fake `gh` answers `gh pr view <n> --json state --jq .state` from a file
# per pull request, lists added files for `gh api repos/.../pulls/<n>/files`,
# and refuses every other call. A missing state file is a failed lookup.
pr_states="$workdir/pr-states"
pr_files="$workdir/pr-files"
pr_changed="$workdir/pr-changed"
pr_files_calls="$workdir/pr-files-calls"
mkdir -p "$pr_states" "$pr_files" "$pr_changed"
: >"$pr_files_calls"
bin="$workdir/bin"
mkdir -p "$bin"
# Writes a bash script to stdout with an interpreter path that also works in a
# Nix build sandbox, where /usr/bin/env does not exist.
bash_script() {
  printf '#!%s\n' "$(command -v bash)"
  cat
}
bash_script >"$bin/gh" <<'FAKE'
set -euo pipefail
if [[ $1 == pr && $2 == view && $4 == --json && $5 == state && $6 == --jq && $7 == .state ]]; then
  exec cat "$PR_STATES/$3"
fi
if [[ $1 == pr && $2 == view && $4 == --json && $5 == changedFiles && $6 == --jq && $7 == .changedFiles ]]; then
  exec cat "$PR_CHANGED/$3"
fi
if [[ $1 == api && $2 =~ ^repos/[^/]+/[^/]+/pulls/([0-9]+)/files$ ]]; then
  pr=${BASH_REMATCH[1]}
  echo "$pr" >>"$PR_FILES_CALLS"
  if [[ -n ${PR_FILES_FAIL:-} && ( ${PR_FILES_FAIL} == all || ${PR_FILES_FAIL} == "$pr" ) ]]; then
    echo "fatal: simulated files API failure" >&2
    exit 1
  fi
  json="$PR_FILES/$pr.json"
  if [[ ${PR_FILES_EMPTY:-} == "$pr" ]]; then
    json_payload='[]'
  elif [[ -f $json ]]; then
    json_payload=
  else
    json_payload='[]'
  fi
  shift 2
  jq_filter='.'
  while (("$#")); do
    case $1 in
    --paginate) shift ;;
    --jq) jq_filter=$2; shift 2 ;;
    *) shift ;;
    esac
  done
  if [[ -n ${json_payload:-} ]]; then
    exec jq -r "$jq_filter" <<<"$json_payload"
  fi
  exec jq -r "$jq_filter" "$json"
fi
echo "fake gh: unexpected call: $*" >&2
exit 1
FAKE
chmod +x "$bin/gh"
export PR_STATES="$pr_states"
export PR_FILES="$pr_files"
export PR_CHANGED="$pr_changed"
export PR_FILES_CALLS="$pr_files_calls"

# A base branch that already holds two numbered ADRs.
remote="$workdir/remote"
mkdir -p "$remote/$ADR_DIR"
git init -q -b main "$remote"
printf '# ADR 001\n' >"$remote/$ADR_DIR/001-first.md"
printf '# ADR 425\n' >"$remote/$ADR_DIR/425-on-base.md"
git -C "$remote" add -A
git -C "$remote" commit -q -m init
git init -q --bare -b main "$remote.origin.git"
git -C "$remote" remote add origin "$remote.origin.git"
git -C "$remote" push -q origin main
main_sha=$(git -C "$remote" ls-remote origin refs/heads/main | awk '{print $1}')

# A pull request: a clone named $1 whose HEAD is the head of PR $2.
new_pr() {
  git clone -q "$remote.origin.git" "$workdir/$1"
  printf 'OPEN\n' >"$pr_states/$2"
}

add_adr() {
  mkdir -p "$workdir/$1/$ADR_DIR"
  printf -- '# %s\n' "$2" >"$workdir/$1/$ADR_DIR/$2"
  git -C "$workdir/$1" add -A
  git -C "$workdir/$1" commit -q -m "add $2"
}

record_pr_added_files() {
  local clone="$1" pr="$2" list path json
  list=$(added_list "$clone")
  json='[]'
  while IFS= read -r path || [ -n "$path" ]; do
    [ -n "$path" ] || continue
    json=$(jq -c --arg f "$path" '. + [{filename: $f, status: "added"}]' <<<"$json")
  done <"$list"
  removed=$(git -C "$workdir/$clone" diff --name-only --diff-filter=D origin/main..HEAD -- "$GLOB" || true)
  while IFS= read -r path || [ -n "$path" ]; do
    [ -n "$path" ] || continue
    json=$(jq -c --arg f "$path" '. + [{filename: $f, status: "removed"}]' <<<"$json")
  done <<<"$removed"
  printf '%s\n' "$json" >"$pr_files/$pr.json"
  git -C "$workdir/$clone" diff --name-only origin/main..HEAD | wc -l | tr -d ' ' >"$pr_changed/$pr"
}

publish() {
  git -C "$workdir/$1" push -q --force origin "HEAD:refs/pull/$2/head"
  record_pr_added_files "$1" "$2"
}

pr_files_api_calls() {
  [ -f "$pr_files_calls" ] || return 0
  grep -cxF -- "$1" "$pr_files_calls" || true
}

LAST_RC=0
LAST_OUT=""
LAST_LOG=""

run_action() {
  local clone="$workdir/$1" out="$workdir/out-$1-$RANDOM" log="$workdir/log-$1-$RANDOM"
  LAST_RC=0
  LAST_OUT="$out"
  LAST_LOG="$log"
  : >"$out"
  (
    cd "$clone"
    ADR_FILES="$3" PR_NUMBER="$2" PR_URL="https://github.com/example/repo/pull/$2" \
      EXPECTED_HEAD="${EXPECTED_HEAD:-$(git -C "$clone" rev-parse HEAD)}" \
      BASE_REF="${BASE_REF:-main}" RESERVATION_REF="${RESERVATION_REF:-adr-reservations}" ADR_GLOB="$GLOB" \
      GH_TOKEN=fake-token GH_REPO=example/repo GITHUB_OUTPUT="$out" PATH="$bin:$PATH" bash "$script" >"$log" 2>&1
  ) || LAST_RC=$?
}

# The list the workflow's detect step writes: the ADR files this PR adds
# relative to the base branch.
added_list() {
  local list="$workdir/adrs-$1-$RANDOM.txt"
  git -C "$workdir/$1" fetch -q origin main
  git -C "$workdir/$1" diff --name-only --diff-filter=A origin/main..HEAD -- "$GLOB" >"$list"
  printf '%s\n' "$list"
}

# Runs the action for a published PR, as an event for its checked-out head
# would. Set EXPECTED_HEAD before the call to name another head, or
# RESERVATION_REF or PATH to vary the inputs.
run_pr() {
  run_action "$1" "$2" "$(added_list "$1")"
}

# Runs the script by hand, without GITHUB_OUTPUT, on a complete default
# environment; the VAR=value arguments that follow the clone override it.
run_raw() {
  local clone="$workdir/$1" arg
  shift
  # The event named the clone's HEAD, unless a VAR=value argument says else.
  local -a expected=("EXPECTED_HEAD=$(git -C "$clone" rev-parse HEAD)")
  for arg in "$@"; do
    [[ $arg == EXPECTED_HEAD=* ]] && expected=()
  done
  LAST_RC=0
  LAST_OUT=/dev/null
  LAST_LOG="$workdir/raw-log-$RANDOM"
  : >"$LAST_LOG"
  (
    cd "$clone"
    env ADR_FILES="$empty_list" PR_NUMBER=7610 BASE_REF=main RESERVATION_REF=adr-reservations ADR_GLOB="$GLOB" \
      GH_TOKEN=fake-token GH_REPO=example/repo "${expected[@]}" "$@" PATH="$bin:$PATH" bash "$script" >"$LAST_LOG" 2>&1
  ) || LAST_RC=$?
}

expect_rc() {
  [ "$LAST_RC" = "$1" ] || fail "expected exit $1, got $LAST_RC; log:
$(cat "$LAST_LOG")"
}

expect_output() {
  grep -qF -- "$1" "$LAST_OUT" || fail "expected an output containing '$1'; got:
$(cat "$LAST_OUT")"
}

expect_no_output() {
  ! grep -qF -- "$1" "$LAST_OUT" || fail "expected no output containing '$1'; got:
$(cat "$LAST_OUT")"
}

expect_log() {
  grep -qF -- "$1" "$LAST_LOG" || fail "expected the log to contain '$1'; got:
$(cat "$LAST_LOG")"
}

expect_no_log() {
  ! grep -qF -- "$1" "$LAST_LOG" || fail "expected the log not to contain '$1'; got:
$(cat "$LAST_LOG")"
}

reservation_tip() {
  git -C "$remote" ls-remote origin "refs/heads/$RESERVATION_REF" | awk '{print $1}'
}

fetch_reservation() {
  git -C "$remote" fetch -q origin "refs/heads/$RESERVATION_REF"
}

row() {
  printf '%s\t%s\t%s\tDATE' "$1" "$2" "$3"
}

# Asserts the registry's rows (dates replaced by DATE); no arguments means none.
expect_rows() {
  local actual expected
  actual=$(fetch_reservation && git -C "$remote" show FETCH_HEAD:reservations.tsv | sed -e '/^#/d' -e 's/[0-9]\{4\}-[0-9]\{2\}-[0-9]\{2\}$/DATE/')
  expected=$(
    [ $# -gt 0 ] && printf '%s\n' "$@"
    true
  )
  [ "$actual" = "$expected" ] || fail "unexpected registry rows; got:
$actual
---
expected:
$expected"
}

# Asserts the reservation tip's commit: author, then the message with each line
# end replaced by '|'.
expect_commit() {
  local got
  got=$(git -C "$remote" show -s --format='%an <%ae>%n%cn <%ce>' FETCH_HEAD)
  [ "$got" = "$BOT
$BOT" ] || fail "unexpected commit identity; got:
$got"
  got=$(git -C "$remote" show -s --format=%B FETCH_HEAD)
  got=${got//$'\n'/|}
  [ "$got" = "$1" ] || fail "unexpected commit message; got:
$got
---
expected:
$1"
}

base_sha() {
  git -C "$remote" ls-remote origin refs/heads/main | awk '{print $1}'
}

# ── The claims ───────────────────────────────────────────────────────────────

# --- first claim: an orphan branch with one row; the base branch is untouched
new_pr pr1 7514
add_adr pr1 426-new-design.md
publish pr1 7514
run_pr pr1 7514
expect_rc 0
expect_output 'has_conflict=false'
expect_output 'reserved_numbers=426'
first_tip=$(reservation_tip)
[ -n "$first_tip" ] || fail "the first claim must create $RESERVATION_REF"
fetch_reservation
[ "$(git -C "$remote" ls-tree -r --name-only FETCH_HEAD)" = reservations.tsv ] ||
  fail "the reservation branch must hold reservations.tsv and nothing else"
if git -C "$remote" rev-parse -q --verify 'FETCH_HEAD^' >/dev/null 2>&1; then
  fail "the first claim must be a root commit"
fi
expect_commit 'chore(docs): reserve ADR 426 for PR #7514||Related PR: https://github.com/example/repo/pull/7514'
expect_rows "$(row 426 docs/internal/decisions/426-new-design.md 7514)"
[ "$(base_sha)" = "$main_sha" ] || fail "the base branch must not be written"

# --- a re-run of the same head pushes nothing
run_pr pr1 7514
expect_rc 0
expect_output 'reserved_numbers=426'
expect_log 'nothing to push'
[ "$(reservation_tip)" = "$first_tip" ] || fail "an unchanged claim must not push"

# --- a claim made on an earlier day keeps its date, so a re-run still pushes nothing
git clone -q -b "$RESERVATION_REF" "$remote.origin.git" "$workdir/registry-old"
registry="$workdir/registry-old/reservations.tsv"
row_line=$(grep -v '^#' "$registry")
{
  grep '^#' "$registry"
  printf '%s\t2026-01-01\n' "${row_line%$'\t'*}"
} >"$registry.new"
mv "$registry.new" "$registry"
git -C "$workdir/registry-old" commit -q -am 'backdate the claim'
git -C "$workdir/registry-old" push -q origin HEAD
first_tip=$(reservation_tip)
run_pr pr1 7514
expect_rc 0
expect_log 'nothing to push'
[ "$(reservation_tip)" = "$first_tip" ] || fail "a re-run must not rewrite the date of a claim"
fetch_reservation
grep -qF $'426\tdocs/internal/decisions/426-new-design.md\t7514\t2026-01-01' <(git -C "$remote" show FETCH_HEAD:reservations.tsv) || fail "the claim's date was not kept"

# --- a second PR with another number adds a row on top
new_pr pr2 7533
add_adr pr2 427-second.md
publish pr2 7533
run_pr pr2 7533
expect_rc 0
expect_output 'reserved_numbers=427'
fetch_reservation
[ "$(git -C "$remote" rev-parse 'FETCH_HEAD^')" = "$first_tip" ] ||
  fail "a claim must sit on the tip that was read"
expect_rows "$(row 426 docs/internal/decisions/426-new-design.md 7514)" "$(row 427 docs/internal/decisions/427-second.md 7533)"

# --- the same number while its holder is open: a conflict, nothing written
new_pr pr3 7540
add_adr pr3 426-other.md
publish pr3 7540
second_tip=$(reservation_tip)
run_pr pr3 7540
expect_rc 1
expect_output 'has_conflict=true'
expect_output 'is reserved by #7514 (`docs/internal/decisions/426-new-design.md`); this pull request adds `docs/internal/decisions/426-other.md`'
expect_no_output 'reserved_numbers'
[ "$(reservation_tip)" = "$second_tip" ] || fail "a conflict must not write"

# --- a number already on the base branch
new_pr pr4 7541
add_adr pr4 425-copy.md
publish pr4 7541
run_pr pr4 7541
expect_rc 1
expect_output 'has_conflict=true'
expect_output 'is already on `main` as `docs/internal/decisions/425-on-base.md`'

# --- the holder closed: the number is released, and the next PR gets it
printf 'CLOSED\n' >"$pr_states/7514"
run_pr pr3 7540
expect_rc 0
expect_output 'reserved_numbers=426'
fetch_reservation
expect_commit 'chore(docs): reserve ADR 426 for PR #7540||Related PR: https://github.com/example/repo/pull/7540||Released: 426 (#7514 CLOSED)'
expect_rows "$(row 426 docs/internal/decisions/426-other.md 7540)" "$(row 427 docs/internal/decisions/427-second.md 7533)"

# --- a failed lookup of a holder is an error, not a free number
new_pr pr5 7550
add_adr pr5 428-fifth.md
publish pr5 7550
rm "$pr_states/7533"
third_tip=$(reservation_tip)
run_pr pr5 7550
expect_rc 1
expect_log 'could not look up pull request #7533, which holds ADR 427'
[ "$(reservation_tip)" = "$third_tip" ] || fail "a failed lookup must not write"
printf 'OPEN\n' >"$pr_states/7533"

# --- renumbering drops the old row and adds the new one
git -C "$workdir/pr2" mv "$ADR_DIR/427-second.md" "$ADR_DIR/429-second.md"
git -C "$workdir/pr2" commit -q -m 'renumber to 429'
publish pr2 7533
run_pr pr2 7533
expect_rc 0
expect_output 'reserved_numbers=429'
expect_output 'released_numbers=427'
fetch_reservation
expect_commit 'chore(docs): reserve ADR 429 for PR #7533||Related PR: https://github.com/example/repo/pull/7533||Released: 427 (#7533 no longer adds it)'
expect_rows "$(row 426 docs/internal/decisions/426-other.md 7540)" "$(row 429 docs/internal/decisions/429-second.md 7533)"

# --- a PR that stops adding its ADR loses its row, with nothing new to add
git -C "$workdir/pr2" rm -q "$ADR_DIR/429-second.md"
git -C "$workdir/pr2" commit -q -m 'drop the ADR'
publish pr2 7533
run_pr pr2 7533
expect_rc 0
expect_no_output 'reserved_numbers'
expect_output 'released_numbers=429'
fetch_reservation
expect_commit 'chore(docs): release ADR 429||Released: 429 (#7533 no longer adds it)'
expect_rows "$(row 426 docs/internal/decisions/426-other.md 7540)"

# --- a number that reached the base branch is dropped without a lookup
cp "$workdir/pr3/$ADR_DIR/426-other.md" "$remote/$ADR_DIR/"
git -C "$remote" add -A
git -C "$remote" commit -q -m 'land PR 7540'
git -C "$remote" push -q origin main
rm "$pr_states/7540"
new_pr pr6 7560
add_adr pr6 430-sixth.md
publish pr6 7560
run_pr pr6 7560
expect_rc 0
expect_output 'reserved_numbers=430'
fetch_reservation
expect_commit 'chore(docs): reserve ADR 430 for PR #7560||Related PR: https://github.com/example/repo/pull/7560||Released: 426 (now on main)'
expect_rows "$(row 430 docs/internal/decisions/430-sixth.md 7560)"

# --- a lost race on another number: re-read, then both rows on the winner
new_pr pra 7570
add_adr pra 431-ours.md
publish pra 7570
new_pr prb 7580
add_adr prb 432-theirs.md
publish prb 7580
before_b=$(reservation_tip)
run_pr prb 7580
expect_rc 0
fetch_reservation
competitor=$(git -C "$remote" rev-parse FETCH_HEAD)
# Put the branch back, so that 7580's claim lands while 7570 is between its
# read and its push.
git -C "$remote" push -q --force origin "${before_b}:refs/heads/$RESERVATION_REF"

# The git shim runs $RACE_HOOK before the script's first push.
shim="$workdir/shim"
hook="$workdir/race-hook.sh"
mkdir -p "$shim"
bash_script >"$shim/git" <<'SHIM'
if [[ $1 == push && ! -e "$RACE_FIRED" ]]; then
  : >"$RACE_FIRED"
  "$RACE_HOOK"
fi
exec "$REAL_GIT" "$@"
SHIM
bash_script >"$hook" <<'HOOK'
"$REAL_GIT" -C "$RACE_REMOTE" push -q origin "$RACE_COMMIT:refs/heads/$RACE_REF"
HOOK
chmod +x "$shim/git" "$hook"
# The Nix build sandbox has no /usr/bin/env, so a script made here must carry
# the interpreter path bash_script wrote.
grep -l '/usr/bin/env' "$bin/gh" "$shim/git" "$hook" 2>/dev/null &&
  fail "a script made by this test uses /usr/bin/env, which the Nix sandbox lacks"
race() {
  PATH="$shim:$PATH" RACE_FIRED="$workdir/race-fired-$RANDOM" RACE_HOOK="$hook" RACE_REMOTE="$remote" \
    RACE_COMMIT="$1" RACE_REF="$RESERVATION_REF" run_pr "$2" "$3"
}
race "$competitor" pra 7570
expect_rc 0
expect_output 'reserved_numbers=431'
expect_log 'Another run moved adr-reservations'
fetch_reservation
[ "$(git -C "$remote" rev-parse 'FETCH_HEAD^')" = "$competitor" ] ||
  fail "the retried claim must sit on the commit that won the race"
expect_rows "$(row 430 docs/internal/decisions/430-sixth.md 7560)" "$(row 431 docs/internal/decisions/431-ours.md 7570)" \
  "$(row 432 docs/internal/decisions/432-theirs.md 7580)"

# --- a lost race on the same number: the loser reports the winner
printf 'CLOSED\n' >"$pr_states/7570"
new_pr prc 7590
add_adr prc 431-theirs.md
publish prc 7590
run_pr prc 7590
expect_rc 0
race_base=$(reservation_tip)
fetch_reservation
competitor=$(git -C "$remote" rev-parse FETCH_HEAD)
git -C "$remote" push -q --force origin "${race_base}^:refs/heads/$RESERVATION_REF"
new_pr prd 7591
add_adr prd 431-ours-too.md
publish prd 7591
race "$competitor" prd 7591
expect_rc 1
expect_output 'has_conflict=true'
expect_output 'is reserved by #7590 (`docs/internal/decisions/431-theirs.md`); this pull request adds `docs/internal/decisions/431-ours-too.md`'
[ "$(reservation_tip)" = "$competitor" ] || fail "the loser of a race must not write"

# --- a refused push whose second read fails is an error, not a lost race.
# That read used to sit inside the comparison, which dropped its exit status:
# a failed one read as an empty tip, which is "another run moved the branch"
# whenever a tip had been read before, and the log blamed a race that did not
# happen. The shim moves the branch before the script's first push, as the
# race shim does, and fails every read of the branch after it.
reread="$workdir/reread"
mkdir -p "$reread"
bash_script >"$reread/git" <<'REREAD'
if [[ $1 == push && ! -e "$RACE_FIRED" ]]; then
  : >"$RACE_FIRED"
  "$RACE_HOOK"
  : >"$RACE_SEEN"
fi
if [[ $1 == ls-remote && -e "$RACE_SEEN" && ${!#} == refs/heads/adr-reservations ]]; then
  echo "fatal: simulated network failure" >&2
  exit 128
fi
exec "$REAL_GIT" "$@"
REREAD
chmod +x "$reread/git"
grep -l '/usr/bin/env' "$reread/git" 2>/dev/null &&
  fail "a script made by this test uses /usr/bin/env, which the Nix sandbox lacks"
reread_base=$(reservation_tip)
git -C "$remote" push -q --force origin "${reread_base}^:refs/heads/$RESERVATION_REF"
new_pr pre 7635
add_adr pre 433-ours.md
publish pre 7635
PATH="$reread:$PATH" RACE_FIRED="$workdir/reread-fired-$RANDOM" RACE_HOOK="$hook" RACE_REMOTE="$remote" \
  RACE_COMMIT="$reread_base" RACE_REF="$RESERVATION_REF" RACE_SEEN="$workdir/push-seen-$RANDOM" run_pr pre 7635
expect_rc 1
expect_log 'could not read adr-reservations after the refused push'
expect_log 'simulated network failure'
expect_no_log 'Another run moved'
[ "$(reservation_tip)" = "$reread_base" ] || fail "a failed read after a refused push must not write"

# --- a failed first read of the registry tip ends with the action's message
first_read="$workdir/first-read"
mkdir -p "$first_read"
bash_script >"$first_read/git" <<'FIRSTREAD'
if [[ $1 == ls-remote && ${!#} == refs/heads/adr-reservations ]]; then
  echo "fatal: simulated network failure" >&2
  exit 128
fi
exec "$REAL_GIT" "$@"
FIRSTREAD
chmod +x "$first_read/git"
grep -l '/usr/bin/env' "$first_read/git" 2>/dev/null &&
  fail "a script made by this test uses /usr/bin/env, which the Nix sandbox lacks"
first_read_tip=$(reservation_tip)
new_pr prf 7645
add_adr prf 434-first-read.md
publish prf 7645
PATH="$first_read:$PATH" run_pr prf 7645
expect_rc 1
expect_log 'could not read adr-reservations; nothing was written. Re-run the job'
expect_log 'simulated network failure'
[ "$(reservation_tip)" = "$first_read_tip" ] || fail "a failed first registry read must not write"

# --- several numbers in one PR
new_pr pr8 7610
add_adr pr8 442-first.md
add_adr pr8 443-second.md
publish pr8 7610
run_pr pr8 7610
expect_rc 0
expect_output 'reserved_numbers=442, 443'
fetch_reservation
expect_commit 'chore(docs): reserve ADR 442, 443 for PR #7610||Related PR: https://github.com/example/repo/pull/7610'

# --- a file without a number is left alone
add_adr pr8 glossary.md
publish pr8 7610
glossary_tip=$(reservation_tip)
run_pr pr8 7610
expect_rc 0
expect_output 'reserved_numbers=442, 443'
expect_log 'no ADR number in docs/internal/decisions/glossary.md'
[ "$(reservation_tip)" = "$glossary_tip" ] || fail "a file without a number must not change the registry"

# --- nothing to claim and no registry yet: the branch is not created
list="$workdir/unnumbered.txt"
printf '%s\n' "$ADR_DIR/glossary.md" >"$list"
RESERVATION_REF=fresh-registry run_action pr8 7610 "$list"
expect_rc 0
expect_log 'nothing to push'
expect_no_output 'reserved_numbers'
[ -z "$(git -C "$remote" ls-remote origin refs/heads/fresh-registry)" ] ||
  fail "a run with nothing to claim must not create the reservation branch"

# --- a run for a head the PR has moved past writes nothing
new_pr pr7 7600
add_adr pr7 440-seventh.md
publish pr7 7600
stale_head=$(git -C "$workdir/pr7" rev-parse HEAD)
add_adr pr7 441-also-seventh.md
publish pr7 7600
git -C "$workdir/pr7" reset -q --hard "$stale_head"
stale_tip=$(reservation_tip)
run_pr pr7 7600
expect_rc 0
expect_output 'stale=true'
expect_no_output 'reserved_numbers'
[ "$(reservation_tip)" = "$stale_tip" ] || fail "a stale run must not write"

# --- a read of the PR head that fails is an error, not "not moved"
# HEAD_LOOKUP=fail makes that one ls-remote fail as a network error does;
# HEAD_LOOKUP=absent makes it report no such ref, HEAD_LOOKUP=noise prints a
# warning before the real answer.
lookup="$workdir/head-lookup"
mkdir -p "$lookup"
bash_script >"$lookup/git" <<'LOOKUP'
if [[ $1 == ls-remote && ${!#} == refs/pull/*/head ]]; then
  case ${HEAD_LOOKUP:-} in
  fail) echo "fatal: simulated network failure" >&2; exit 128 ;;
  absent) exit 2 ;;
  noise) echo "warning: redirected to another URL" >&2 ;;
  esac
fi
exec "$REAL_GIT" "$@"
LOOKUP
chmod +x "$lookup/git"
HEAD_LOOKUP=fail PATH="$lookup:$PATH" run_pr pr7 7600
expect_rc 1
expect_log 'could not read refs/pull/7600/head'
expect_log 'simulated network failure'
[ "$(reservation_tip)" = "$stale_tip" ] || fail "a failed read of the head must not write"

# --- a PR with no head ref to compare against is not stale
HEAD_LOOKUP=absent PATH="$lookup:$PATH" run_pr pr7 7600
expect_rc 0
expect_output 'reserved_numbers=440'
expect_no_output 'stale=true'

# --- a warning printed before the head must not read as a moved head
HEAD_LOOKUP=noise PATH="$lookup:$PATH" run_pr pr8 7610
expect_rc 0
expect_output 'reserved_numbers=442, 443'
expect_no_output 'stale=true'

# --- a checkout that is not the PR head is refused, not read as superseded.
# EXPECTED_HEAD is the head the event named. A caller that checked out the
# merge ref (a merge of the PR head, as refs/pull/<n>/merge is) once read as
# superseded on every run: the job stayed green and nothing was reserved.
new_pr pr9 7620
add_adr pr9 444-ninth.md
publish pr9 7620
event_head=$(git -C "$workdir/pr9" rev-parse HEAD)
git clone -q "$workdir/pr9" "$workdir/pr9-merge"
git -C "$workdir/pr9-merge" remote set-url origin "$remote.origin.git"
git -C "$workdir/pr9-merge" switch -q -c side 'HEAD^'
printf 'side\n' >"$workdir/pr9-merge/side.txt"
git -C "$workdir/pr9-merge" add -A
git -C "$workdir/pr9-merge" commit -q -m 'side'
git -C "$workdir/pr9-merge" switch -q main
git -C "$workdir/pr9-merge" merge -q --no-ff side -m 'merge side'
[ "$(git -C "$workdir/pr9-merge" rev-parse HEAD)" != "$event_head" ] ||
  fail "the merge fixture must not be the PR head"
merge_tip=$(reservation_tip)
EXPECTED_HEAD="$event_head" run_pr pr9-merge 7620
expect_rc 1
expect_log 'neither the pull request head this run is for'
expect_log "(${event_head})"
expect_no_output 'stale=true'
[ "$(reservation_tip)" = "$merge_tip" ] || fail "a checkout that is not the PR head must not write"

# --- a checkout that is newer than the head the event named is accepted: the
# pull request moved on before the checkout, and the checkout is its head
add_adr pr9 445-tenth.md
publish pr9 7620
EXPECTED_HEAD="$event_head" run_pr pr9 7620
expect_rc 0
expect_output 'reserved_numbers=444, 445'
expect_log 'newer than the head this run was triggered for'

# --- a number on the base branch under a path this action cannot repeat: the
# number is still taken, and the path is not echoed
printf -- '# ADR 446\n' >"$remote/$ADR_DIR/446-with\`tick\`.md"
git -C "$remote" add -A
git -C "$remote" commit -q -m 'land an ADR whose path cannot be repeated'
git -C "$remote" push -q origin main
new_pr pr10 7630
add_adr pr10 446-copy.md
publish pr10 7630
unsafe_tip=$(reservation_tip)
run_pr pr10 7630
expect_rc 1
expect_output 'has_conflict=true'
expect_output 'is already on `main` as `(omitted: not a path this action can repeat)`'
expect_no_output 'with`tick`'
[ "$(reservation_tip)" = "$unsafe_tip" ] || fail "a conflict must not write"

# --- numbers on the base branch under names git quotes: still taken. Listed
# one name per line, git puts quotes round a name with a character outside
# ASCII or a quote in it. The quoted form missed the pattern, so the number
# read as free and another pull request could reserve it.
printf -- '# ADR 447\n' >"$remote/$ADR_DIR/447-café.md"
printf -- '# ADR 448\n' >"$remote/$ADR_DIR/448-a\"b.md"
git -C "$remote" add -A
git -C "$remote" commit -q -m 'land ADRs under names git quotes'
git -C "$remote" push -q origin main
new_pr pr11 7640
add_adr pr11 447-copy.md
add_adr pr11 448-copy.md
publish pr11 7640
quoted_tip=$(reservation_tip)
run_pr pr11 7640
expect_rc 1
expect_output 'has_conflict=true'
expect_output '- ADR `447` is already on `main` as `(omitted: not a path this action can repeat)`'
expect_output '- ADR `448` is already on `main` as `(omitted: not a path this action can repeat)`'
expect_no_output 'reserved_numbers'
expect_no_output 'caf'
[ "$(reservation_tip)" = "$quoted_tip" ] || fail "a conflict must not write"

# --- an open holder that still adds its file blocks another PR
new_pr pr_blocker 7650
add_adr pr_blocker 453-block.md
publish pr_blocker 7650
run_pr pr_blocker 7650
expect_rc 0
new_pr pr_blocked 7651
add_adr pr_blocked 453-other.md
publish pr_blocked 7651
block_tip=$(reservation_tip)
run_pr pr_blocked 7651
expect_rc 1
expect_output 'is reserved by #7650'
[ "$(reservation_tip)" = "$block_tip" ] || fail "open owner that still adds must block"

# --- an open holder that no longer adds its reserved file releases it
new_pr pr_stale 7555
add_adr pr_stale 435-stale.md
publish pr_stale 7555
run_pr pr_stale 7555
expect_rc 0
git -C "$workdir/pr_stale" rm -q "$ADR_DIR/435-stale.md"
git -C "$workdir/pr_stale" commit -q -m 'drop ADR but leave PR open'
publish pr_stale 7555
new_pr pr_stale2 7556
add_adr pr_stale2 435-takeover.md
publish pr_stale2 7556
files_fail_tip=$(reservation_tip)
PR_FILES_FAIL=all run_pr pr_stale2 7556
expect_rc 1
expect_log 'could not list files for pull request #'
[ "$(reservation_tip)" = "$files_fail_tip" ] || fail "a failed file listing must not write"
unset PR_FILES_FAIL
: >"$pr_files_calls"
run_pr pr_stale2 7556
expect_rc 0
expect_output 'reserved_numbers=435'
expect_output 'released_numbers=435'
[ "$(pr_files_api_calls 7555)" = 1 ] ||
  fail "open owner with one row should be queried once for added files"

# --- two rows on one open owner: one files lookup for both rows
new_pr pr_multi 7700
add_adr pr_multi 450-a.md
add_adr pr_multi 451-b.md
publish pr_multi 7700
run_pr pr_multi 7700
expect_rc 0
new_pr pr_next 7701
add_adr pr_next 452-c.md
publish pr_next 7701
: >"$pr_files_calls"
run_pr pr_next 7701
expect_rc 0
[ "$(pr_files_api_calls 7700)" = 1 ] ||
  fail "an open owner holding two numbers should be queried once per run"

# ── Refusals: nothing is written ─────────────────────────────────────────────

refusal_tip=$(reservation_tip)
refusal_main=$(base_sha)
fetch_reservation

# The reservation ref must never be the base branch, and must be a branch name.
for bad in 'main' 'master main' 'refs/heads/reservations' 'a..b' '-flag' 'dir/' 'a:b'; do
  RESERVATION_REF="$bad" run_pr pr8 7610
  expect_rc 1
  expect_log 'Error:'
done
RESERVATION_REF=main run_pr pr8 7610
expect_log 'must not be the base branch'

# A branch that is not a registry.
git -C "$remote" push -q origin "main:refs/heads/not-a-registry"
RESERVATION_REF=not-a-registry run_pr pr8 7610
expect_rc 1
expect_log 'is not a reservation registry'
[ "$(git -C "$remote" ls-remote origin refs/heads/not-a-registry | awk '{print $1}')" = "$refusal_main" ] ||
  fail "a branch that is not a registry must be left alone"

# A registry with a malformed row.
git -C "$remote" push -q origin "${refusal_tip}:refs/heads/broken-registry"
git clone -q -b broken-registry "$remote.origin.git" "$workdir/registry"
printf 'not\ta\trow\n' >>"$workdir/registry/reservations.tsv"
git -C "$workdir/registry" commit -q -am 'break the registry'
git -C "$workdir/registry" push -q origin HEAD
RESERVATION_REF=broken-registry run_pr pr8 7610
expect_rc 1
expect_log 'is malformed'

# A registry with two rows for one number.
git -C "$remote" push -q origin "${refusal_tip}:refs/heads/double-registry"
git clone -q -b double-registry "$remote.origin.git" "$workdir/double-registry"
printf '431\tdocs/internal/decisions/431-theirs.md\t9999\t2026-01-01\n' >>"$workdir/double-registry/reservations.tsv"
git -C "$workdir/double-registry" commit -q -am 'double a row'
git -C "$workdir/double-registry" push -q origin HEAD
RESERVATION_REF=double-registry run_pr pr8 7610
expect_rc 1
expect_log 'has two rows for ADR 431'

# Paths this action refuses to repeat. The last two are matched bytewise: in
# a UTF-8 locale with a collation order the first would pass the ASCII rule
# and the second would read as ADR number 44٣.
for bad_path in '../escape.md' '/absolute.md' 'docs/with space.md' 'docs/with`tick`.md' 'docs/with@mention.md' 'docs/../../escape.md' 'docs/café.md' 'docs/44٣-x.md'; do
  list="$workdir/bad-path.txt"
  printf '%s\n' "$bad_path" >"$list"
  run_action pr8 7610 "$list"
  expect_rc 1
  expect_log 'is not a path this action can reserve'
done

# Two files with one number in the same PR.
list="$workdir/duplicate.txt"
printf '%s\n' "$ADR_DIR/445-one.md" "$ADR_DIR/445-two.md" >"$list"
run_action pr8 7610 "$list"
expect_rc 1
expect_log 'two files in this pull request use ADR number 445'

# Missing inputs.
run_raw pr8 ADR_FILES=
expect_rc 1
expect_log 'ADR_FILES env var is required'
run_raw pr8 GH_TOKEN=
expect_rc 1
expect_log 'GH_TOKEN env var is required'
run_raw pr8 PR_NUMBER=abc
expect_rc 1
expect_log 'PR_NUMBER must be numeric'
run_raw pr8 EXPECTED_HEAD=
expect_rc 1
expect_log 'EXPECTED_HEAD is required'
run_raw pr8 EXPECTED_HEAD=abc123
expect_rc 1
expect_log 'EXPECTED_HEAD must be a full commit sha'
run_raw pr8 ADR_FILES="$workdir/does-not-exist.txt"
expect_rc 1
expect_log "does not exist"

# The base branch must be readable; a missing one is an error, not "no ADRs".
run_raw pr8 BASE_REF=no-such-branch
expect_rc 1
expect_log 'could not list origin/no-such-branch'

# By hand, without GITHUB_OUTPUT, for a PR that holds nothing: nothing to push.
run_raw pr1 PR_NUMBER=7514
expect_rc 0
expect_log 'nothing to push'

[ "$(base_sha)" = "$refusal_main" ] || fail "a refusal must not write the base branch"
[ "$(reservation_tip)" = "$refusal_tip" ] || fail "a refusal must not write $RESERVATION_REF"

echo "gha-reserve-adr-numbers ok"
