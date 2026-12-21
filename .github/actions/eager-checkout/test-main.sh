#!/usr/bin/env bash
# Tests for main.sh and check-workflows.sh. Against local `file://` origins, the
# checkout is complete and sparse, a failed fetch is retried and then fails loudly, a
# stalled fetch is cut at the deadline, the token reaches the fetch alone, and the copy
# of the action that ran is the one the commit ships. check-workflows.sh finds a step's
# input wherever it sits in the step. Needs bash, coreutils, findutils, gawk, sed and git.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fail() {
  echo "FAIL: $*" >&2
  exit 1
}
# copy_action <directory>: a copy of this action that can be changed and removed. The
# directory it comes from may be read-only, as a Nix store path is, and `cp -R` keeps
# that.
copy_action() {
  mkdir -p "$1"
  cp -R "$here/." "$1/"
  chmod -R u+w "$1"
}

# The fixture never reads a config of the machine running the tests.
export HOME="$work/home" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.invalid
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.invalid
mkdir -p "$work/home" "$work/bin" "$work/ws" "$work/host/owner"

# origin is a bare repository with the two settings GitHub's has, so that a fetch by
# commit SHA and a blob filter both really work here.
origin="$work/host/owner/repo"
seed="$work/seed"
git init -q -b main --bare "$origin"
git -C "$origin" config uploadpack.allowFilter true
git -C "$origin" config uploadpack.allowAnySHA1InWant true
git init -q -b main "$seed"
mkdir -p "$seed/.github/actions/example" "$seed/other"
printf 'name: example\n' >"$seed/.github/actions/example/action.yml"
printf 'outside the sparse patterns\n' >"$seed/other/large.txt"
# The commit ships this action, as sector7's commits do: the last check of main.sh
# holds the copy that runs and the commit's equal.
copy_action "$seed/.github/actions/eager-checkout"
git -C "$seed" add -A
git -C "$seed" commit -q -m first
first="$(git -C "$seed" rev-parse HEAD)"
printf 'name: example\nruns:\n  using: composite\n' >"$seed/.github/actions/example/action.yml"
git -C "$seed" commit -q -am second
tip="$(git -C "$seed" rev-parse HEAD)"
hidden_blob="$(git -C "$seed" rev-parse "$tip:other/large.txt")"
git -C "$seed" push -q "$origin" main
# A commit that ships no copy of the action.
git -C "$seed" rm -r -q .github/actions/eager-checkout
git -C "$seed" commit -q -m third
without="$(git -C "$seed" rev-parse HEAD)"
git -C "$seed" push -q "$origin" main
# A commit the origin does not have.
printf 'never pushed\n' >"$seed/other/never-pushed.txt"
git -C "$seed" add -A
git -C "$seed" commit -q -m fourth
unpushed="$(git -C "$seed" rev-parse HEAD)"

# The workflows pass repository and ref alone, so the sparse patterns the checkout
# gets are the action's default: read it from action.yml rather than restating it.
sparse_default="$(sed -n '/^  sparse-checkout:/,/^  token:/p' "$here/action.yml")"
sparse_default="$(sed -n "s/^ *default: '\(.*\)'$/\1/p" <<<"$sparse_default")"
[ -n "$sparse_default" ] || fail "no default for sparse-checkout in action.yml"

checkout="$work/ws/.sector7"
shim_dir="$work/bin"
real_git=
real_git="$(command -v git)"
real_timeout=
real_timeout="$(command -v timeout)"
real_sleep=
real_sleep="$(command -v sleep)"
export REAL_GIT="$real_git" REAL_TIMEOUT="$real_timeout" REAL_SLEEP="$real_sleep"

shim() { # shim <name>: $shim_dir/<name> is bash running the script on stdin
  # An absolute shebang: the Nix build sandbox has no /usr/bin/env.
  printf '#!%s\n' "$(command -v bash)" >"$shim_dir/$1"
  cat >>"$shim_dir/$1"
  chmod +x "$shim_dir/$1"
}

# git: each invocation is one line of git.log ("<subcommand> <git config entries in the
# environment>"), so the second word is 1 when the token's entry is there. A fetch can
# be made to fail (FAIL_FETCH=<n>: the first n), to hang (HANG_FETCH=1), or to carry
# a blob filter (FILTER_FETCH=1); LOSE_BLOB=<object> removes that object after it,
# FAIL_REV_LIST=1 makes the walk over objects fail, and FAIL_INIT=1 the `git init`
# before a fetch. A fetch's entries are named in git-config.log, their names and not
# their values.
shim git <<'EOF'
sub=other
for arg in "$@"; do
  case "$arg" in
    init | remote | config | checkout | rev-parse | rev-list) sub="$arg" ;;
    fetch) sub=fetch; break ;;
  esac
done
echo "$sub ${GIT_CONFIG_COUNT:-0}" >>"$SHIM_DIR/git.log"
# A git command that inherits the input holding the token, as every command did before
# main.sh unset it.
[ -z "${INPUT_TOKEN:-}" ] || echo "$sub" >>"$SHIM_DIR/raw-token.log"
[ "$sub" != fetch ] ||
  env | grep -o '^GIT_CONFIG_KEY_[0-9]*\|^GIT_CONFIG_VALUE_[0-9]*' | sort | tr '\n' ' ' >>"$SHIM_DIR/git-config.log"
if [ "$sub" != fetch ]; then
  if [ "$sub" = rev-list ] && [ -n "${FAIL_REV_LIST:-}" ]; then
    echo "fatal: bad object HEAD" >&2
    exit 128
  fi
  if [ "$sub" = init ] && [ -n "${FAIL_INIT:-}" ]; then
    echo "fatal: cannot make the repository: No space left on device" >&2
    exit 1
  fi
  exec "$REAL_GIT" "$@"
fi
n=$(( $(cat "$SHIM_DIR/fetches" 2>/dev/null || echo 0) + 1 ))
echo "$n" >"$SHIM_DIR/fetches"
if [ -n "${FAIL_FETCH:-}" ] && [ "$n" -le "$FAIL_FETCH" ]; then
  echo "fatal: unable to access 'https://example.invalid/owner/repo/': SSL connection timeout" >&2
  exit 128
fi
if [ -n "${HANG_FETCH:-}" ]; then echo "$$" >>"$SHIM_DIR/hung"; exec "$REAL_SLEEP" 60; fi
if [ -n "${LOSE_BLOB:-}" ]; then
  "$REAL_GIT" "$@" || exit
  prev=
  for arg in "$@"; do [ "$prev" != -C ] || { dir="$arg"; break; }; prev="$arg"; done
  pack="$dir/.git/objects/pack"
  "$REAL_GIT" -C "$dir" unpack-objects -q <"$pack/pack-"*.pack
  rm -f "$pack/pack-"*
  rm -f "$dir/.git/objects/${LOSE_BLOB:0:2}/${LOSE_BLOB:2}"
  exit 0
fi
if [ -n "${FILTER_FETCH:-}" ]; then
  args=()
  for arg in "$@"; do args+=("$arg"); [ "$arg" != fetch ] || args+=(--filter=blob:none); done
  set -- "${args[@]}"
fi
exec "$REAL_GIT" "$@"
EOF
# sleep: the backoff between attempts takes no time.
shim sleep <<'EOF'
exit 0
EOF
# timeout: the deadline of main.sh, cut to one second for the test that stalls.
shim timeout <<'EOF'
args=()
for arg in "$@"; do
  case "$arg" in
    120s) arg=1s ;;
    --kill-after=10s) arg=--kill-after=1s ;;
  esac
  args+=("$arg")
done
exec "$REAL_TIMEOUT" "${args[@]}"
EOF

# run_main [VAR=value ...]: main.sh with a clean environment and only the shims
# added to PATH. Its output is in stdout and stderr, its status in status. `main` is
# the script that runs: the action's own, or a copy of it that differs.
main="$here/main.sh"
run_main() {
  rm -f "$shim_dir"/git.log "$shim_dir"/fetches "$shim_dir"/hung "$shim_dir"/raw-token.log "$shim_dir"/git-config.log
  status=0
  env -i PATH="$shim_dir:$PATH" HOME="$work/home" TMPDIR="${TMPDIR:-/tmp}" \
    GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_TERMINAL_PROMPT=0 \
    GITHUB_WORKSPACE="$work/ws" GITHUB_SERVER_URL="file://$work/host" \
    SHIM_DIR="$shim_dir" REAL_GIT="$REAL_GIT" REAL_TIMEOUT="$REAL_TIMEOUT" REAL_SLEEP="$REAL_SLEEP" \
    INPUT_REPOSITORY=owner/repo INPUT_REF="$tip" INPUT_SPARSE_CHECKOUT="$sparse_default" \
    "$@" bash "$main" >"$work/stdout" 2>"$work/stderr" || status=$?
  return "$status"
}
both() { cat "$work/stdout" "$work/stderr"; }
fetches() { cat "$shim_dir/fetches" 2>/dev/null || echo 0; }

# The checkout the workflows get: the commit, detached, with only the actions on disk.
run_main || fail "checkout: $(both)"
grep -qx "checked out $tip of owner/repo at .sector7 (attempt 1 of 3)" "$work/stdout" ||
  fail "checkout: no summary line: $(both)"
[ "$(git -C "$checkout" rev-parse HEAD)" = "$tip" ] || fail "checkout: HEAD is not the commit"
if git -C "$checkout" symbolic-ref -q HEAD >/dev/null 2>&1; then fail "checkout: on a branch"; fi
[ -f "$checkout/.github/actions/example/action.yml" ] || fail "checkout: action not on disk"
[ ! -e "$checkout/other/large.txt" ] || fail "checkout: a path outside the patterns is on disk"
[ "$(git -C "$checkout" rev-parse --is-shallow-repository)" = true ] || fail "checkout: not shallow"
[ "$(git -C "$checkout" config --get remote.origin.url)" = "file://$work/host/owner/repo" ] ||
  fail "checkout: origin is not the repository"
[ "$(fetches)" = 1 ] || fail "checkout: $(fetches) fetches"
# What git says about a fetch that worked is in the log too, not only of one that
# did not.
grep -q 'FETCH_HEAD' "$work/stderr" || fail "checkout: git's output is not in stderr: $(both)"
# Nothing in it is missing, with the origin gone: no later command can need a fetch.
mv "$origin" "$origin-gone"
missing="$(git -C "$checkout" rev-list --objects --no-object-names --missing=print HEAD |
  grep -c '^?' || true)"
[ "${missing:-0}" = 0 ] || fail "checkout: $missing object(s) missing"
git -C "$checkout" cat-file -e "$hidden_blob" ||
  fail "checkout: the blob outside the sparse patterns was not fetched"
mv "$origin-gone" "$origin"
echo "ok - the checkout is the commit, sparse, and complete without the origin"

# The control for the check above, and the flow it replaces: actions/checkout's
# commands leave a blobless clone, whose `git checkout` is a second fetch, from the
# origin, with nothing bounding it.
old="$work/ws/old"
git init -q -b main "$old"
git -C "$old" remote add origin "file://$work/host/owner/repo"
git -C "$old" fetch -q --no-tags --no-recurse-submodules --depth=1 --filter=blob:none origin "$tip"
git -C "$old" config core.sparseCheckout true
mkdir -p "$old/.git/info"
printf '%s\n' "$sparse_default" >"$old/.git/info/sparse-checkout"
missing="$(git -C "$old" rev-list --objects --no-object-names --missing=print "$tip" |
  grep -c '^?' || true)"
[ "${missing:-0}" -gt 0 ] || fail "control: the blobless clone reports nothing missing"
git -C "$old" -c advice.detachedHead=false checkout -q --force "$tip" 2>"$work/old-stderr" ||
  fail "control: checkout with the origin reachable: $(cat "$work/old-stderr")"
mv "$origin" "$origin-gone"
git -C "$old" checkout -q --force "$first" 2>/dev/null && fail "control: checkout without the origin worked"
mv "$origin-gone" "$origin"
echo "ok - control: the blobless clone's checkout needs the origin a second time"

# An earlier commit than the tip, fetched by its SHA; and a second run replaces the
# checkout that is there instead of layering onto it.
run_main INPUT_REF="$first" || fail "earlier commit: $(both)"
[ "$(git -C "$checkout" rev-parse HEAD)" = "$first" ] || fail "earlier commit: HEAD"
run_main || fail "second run: $(both)"
[ "$(git -C "$checkout" rev-parse HEAD)" = "$tip" ] || fail "second run: HEAD"
echo "ok - an earlier commit by SHA, and a checkout in the way is replaced"

# Empty sparse patterns: the whole tree on disk.
run_main INPUT_SPARSE_CHECKOUT='' || fail "whole tree: $(both)"
[ -f "$checkout/other/large.txt" ] || fail "whole tree: a file is missing"
# Blank lines around the patterns change nothing.
run_main INPUT_SPARSE_CHECKOUT="

${sparse_default}

" || fail "blank lines: $(both)"
[ -f "$checkout/.github/actions/example/action.yml" ] || fail "blank lines: action not on disk"
[ ! -e "$checkout/other/large.txt" ] || fail "blank lines: a path outside the patterns is on disk"
echo "ok - empty sparse patterns check out the whole tree; blank lines change nothing"

# The token: in the environment of the fetch and of no other git command, inherited by
# none of them as the step's input, and in neither the output nor anything written
# under .git.
token=t0k3n-not-a-real-token
basic="$(printf 'x-access-token:%s' "$token" | base64 | tr -d '\n')"
run_main INPUT_TOKEN="$token" || fail "token: $(both)"
[ "$(grep -c '^fetch 1$' "$shim_dir/git.log")" = 1 ] || fail "token: the fetch lacks it: $(cat "$shim_dir/git.log")"
[ "$(grep -c ' 1$' "$shim_dir/git.log")" = 1 ] || fail "token: another git command has it: $(cat "$shim_dir/git.log")"
[ "$(cat "$shim_dir/git-config.log")" = "GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0 " ] ||
  fail "token: the git config of the fetch: $(cat "$shim_dir/git-config.log")"
[ ! -e "$shim_dir/raw-token.log" ] || fail "token: a git command inherited INPUT_TOKEN: $(cat "$shim_dir/raw-token.log")"
[ -z "$(grep -rF -e "$basic" -e "$token" "$checkout/.git" || true)" ] || fail "token: written under .git"
if grep -qF -e "$basic" -e "$token" "$work/stdout" "$work/stderr"; then fail "token: in the output"; fi
echo "ok - the token reaches the fetch alone"

# A git config the job's environment already holds is in the fetch's still: the header
# is the entry after it.
run_main INPUT_TOKEN="$token" GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.pager GIT_CONFIG_VALUE_0=cat ||
  fail "inherited config: $(both)"
[ "$(cat "$shim_dir/git-config.log")" = "GIT_CONFIG_KEY_0 GIT_CONFIG_KEY_1 GIT_CONFIG_VALUE_0 GIT_CONFIG_VALUE_1 " ] ||
  fail "inherited config: the git config of the fetch: $(cat "$shim_dir/git-config.log")"
[ "$(grep -c '^fetch 2$' "$shim_dir/git.log")" = 1 ] || fail "inherited config: $(cat "$shim_dir/git.log")"
echo "ok - a git config the job's environment holds is still in the fetch's, before the token's"

# One failed fetch, then two: each is reported and retried, and the checkout is made.
run_main FAIL_FETCH=1 || fail "one failure: $(both)"
grep -qx "::warning title=eager checkout::attempt 1 of 3 to fetch $tip from owner/repo failed (a command exited with status 128); trying again" \
  "$work/stdout" || fail "one failure: no warning for the attempt: $(both)"
[ "$(grep -c 'SSL connection timeout' "$work/stderr")" = 1 ] || fail "one failure: git's message: $(both)"
grep -qx "checked out $tip of owner/repo at .sector7 (attempt 2 of 3)" "$work/stdout" || fail "one failure: summary"
run_main FAIL_FETCH=2 || fail "two failures: $(both)"
[ "$(grep -c '::warning title=eager checkout::attempt [12] of 3' "$work/stdout")" = 2 ] || fail "two failures: warnings: $(both)"
grep -qx "checked out $tip of owner/repo at .sector7 (attempt 3 of 3)" "$work/stdout" || fail "two failures: summary"
[ "$(fetches)" = 3 ] || fail "two failures: $(fetches) fetches"
[ "$(git -C "$checkout" rev-parse HEAD)" = "$tip" ] || fail "two failures: HEAD"
echo "ok - a failed fetch is retried"

# Every fetch fails: three attempts, then the step fails, and nothing is left behind.
# The error is a workflow command on stdout, so the runner makes an annotation of it.
run_main FAIL_FETCH=99 && fail "give up: succeeded"
[ "$status" = 1 ] || fail "give up: status $status"
[ "$(fetches)" = 3 ] || fail "give up: $(fetches) fetches"
grep -q "^::error title=eager checkout::could not fetch $tip from owner/repo in 3 attempts; the last failed because a command exited with status 128. Nothing is checked out at .sector7, so no action from this commit can run.$" \
  "$work/stdout" || fail "give up: no error: $(both)"
[ "$(grep -c '::error ' "$work/stdout")" = 1 ] || fail "give up: $(grep -c '::error ' "$work/stdout") errors: $(both)"
[ "$(grep -c '::error ' "$work/stderr")" = 0 ] || fail "give up: an error on stderr, where the runner does not read it: $(both)"
[ ! -e "$checkout" ] || fail "give up: something is left at .sector7"
echo "ok - after the last attempt the step fails and leaves no checkout"

# A command that readies the checkout fails: the attempt ends there, before its fetch,
# and what the command said is in the log, as it is for a failed fetch.
run_main FAIL_INIT=1 && fail "setup fails: succeeded"
[ "$status" = 1 ] || fail "setup fails: status $status"
[ "$(fetches)" = 0 ] || fail "setup fails: $(fetches) fetches ran after git init failed"
[ "$(grep -c 'No space left on device' "$work/stderr")" = 3 ] ||
  fail "setup fails: git's message is not in the log once per attempt: $(both)"
grep -qx "::error title=eager checkout::could not fetch $tip from owner/repo in 3 attempts; the last failed because a command exited with status 1. Nothing is checked out at .sector7, so no action from this commit can run." \
  "$work/stdout" || fail "setup fails: no error: $(both)"
[ "$(grep -c '::error ' "$work/stderr")" = 0 ] || fail "setup fails: an error on stderr: $(both)"
[ ! -e "$checkout" ] || fail "setup fails: something is left at .sector7"
echo "ok - a command that fails before the fetch ends the attempt"

# A stalled fetch is cut at the deadline, each time.
started="$(date +%s)"
run_main HANG_FETCH=1 && fail "deadline: succeeded"
[ "$status" = 1 ] || fail "deadline: status $status"
elapsed=$(($(date +%s) - started))
[ "$elapsed" -lt 30 ] || fail "deadline: ${elapsed} s"
[ "$(fetches)" = 3 ] || fail "deadline: $(fetches) fetches"
[ "$(grep -c '^::error title=eager checkout::could not fetch .*did not finish within 120 s' "$work/stdout")" = 1 ] ||
  fail "deadline: the error names no deadline: $(both)"
[ "$(grep -c '^::warning title=eager checkout::attempt [12] of 3 .*did not finish within 120 s' "$work/stdout")" = 2 ] ||
  fail "deadline: the warnings name no deadline: $(both)"
[ "$(sort -u "$shim_dir/hung" | wc -l)" = 3 ] || fail "deadline: $(sort -u "$shim_dir/hung" | wc -l) fetches stalled"
while read -r pid; do
  [ -z "$pid" ] || ! kill -0 "$pid" 2>/dev/null || fail "deadline: fetch $pid is still running"
done <"$shim_dir/hung"
[ ! -e "$checkout" ] || fail "deadline: something is left at .sector7"
echo "ok - a stalled fetch is cut at the deadline"

# A commit the origin does not have.
run_main INPUT_REF="$unpushed" && fail "unpushed: succeeded"
grep -q "^::error title=eager checkout::could not fetch $unpushed from owner/repo in 3 attempts" "$work/stdout" ||
  fail "unpushed: no error: $(both)"
[ ! -e "$checkout" ] || fail "unpushed: something is left at .sector7"
echo "ok - a commit the origin does not have fails loudly"

# Refusals, each before any fetch.

# A branch name for ref.
run_main INPUT_REF=main && fail "branch name: succeeded"
grep -qx "::error title=eager checkout::ref must be a full commit SHA (40 hex characters), not 'main'." \
  "$work/stdout" || fail "branch name: no error: $(both)"
[ ! -e "$shim_dir/git.log" ] || fail "branch name: git ran: $(cat "$shim_dir/git.log")"
echo "ok - a branch name for ref is refused before any fetch"

# A directory that is not a checkout is left alone, and so is a file.
mkdir -p "$checkout"
printf 'keep\n' >"$checkout/keep.txt"
run_main && fail "directory in the way: succeeded"
grep -q "^::error title=eager checkout::.sector7 exists and is not a git checkout; this action replaces only a checkout, so nothing was touched.$" \
  "$work/stdout" || fail "directory in the way: no error: $(both)"
[ "$(cat "$checkout/keep.txt")" = keep ] || fail "directory in the way: the directory was touched"
rm -rf "$checkout"
printf 'keep\n' >"$checkout"
run_main && fail "file in the way: succeeded"
grep -q "^::error title=eager checkout::.sector7 exists and is not a git checkout; this action replaces only a checkout, so nothing was touched.$" \
  "$work/stdout" || fail "file in the way: no error: $(both)"
[ "$(cat "$checkout")" = keep ] || fail "file in the way: the file was touched"
[ ! -e "$shim_dir/git.log" ] || fail "file in the way: git ran: $(cat "$shim_dir/git.log")"
rm -f "$checkout"
echo "ok - a directory or a file that is not a checkout is refused and left alone"

# The failure this action exists for (cavinsresearch/zeus#7549): a fetch that comes
# back blobless. It is refused before the checkout, which is what would wait on the
# network for a blob.
run_main FILTER_FETCH=1 && fail "filter: succeeded"
grep -q "^::error title=eager checkout::the fetch of $tip from owner/repo made a partial clone (remote.origin." \
  "$work/stdout" || fail "filter: no error: $(both)"
[ "$(grep -c '^checkout ' "$shim_dir/git.log")" = 0 ] ||
  fail "filter: the checkout ran before the refusal: $(cat "$shim_dir/git.log")"
[ ! -e "$checkout" ] || fail "filter: something is left at .sector7"
echo "ok - a blobless fetch is refused as a partial clone, before the checkout"

# An object that is not in the repository after the fetch, partial or not.
run_main LOSE_BLOB="$hidden_blob" && fail "missing object: succeeded"
grep -qx "::error title=eager checkout::1 object(s) of $tip from owner/repo are missing, so the checkout at .sector7 was removed." \
  "$work/stdout" || fail "missing object: no error: $(both)"
[ ! -e "$checkout" ] || fail "missing object: something is left at .sector7"
echo "ok - a checkout with a missing object is refused and removed"

# A walk that fails is not read as a walk that found nothing missing.
run_main FAIL_REV_LIST=1 && fail "walk fails: succeeded"
grep -q "^::error title=eager checkout::git could not walk the objects of $tip at .sector7." "$work/stdout" ||
  fail "walk fails: no error: $(both)"
[ ! -e "$checkout" ] || fail "walk fails: something is left at .sector7"
echo "ok - a failed walk over the objects refuses the checkout"

# The copy of the action that ran is the one the commit ships. The commit is read,
# not the disk: a sparse pattern that leaves the action off disk changes nothing.
run_main INPUT_SPARSE_CHECKOUT='/.github/actions/example/' || fail "narrow patterns: $(both)"
[ -f "$checkout/.github/actions/example/action.yml" ] || fail "narrow patterns: the example is not on disk"
[ ! -e "$checkout/.github/actions/eager-checkout" ] || fail "narrow patterns: the action is on disk"
echo "ok - the comparison with the commit does not read the disk"

# File modes are not compared: the runner may not keep the executable bit.
copy_action "$work/mode/eager-checkout"
chmod +x "$work/mode/eager-checkout/action.yml"
main="$work/mode/eager-checkout/main.sh"
run_main || fail "file modes: $(both)"
[ "$(git -C "$checkout" rev-parse HEAD)" = "$tip" ] || fail "file modes: HEAD"
main="$here/main.sh"
echo "ok - file modes are not compared"

# The directory of the running copy is the runner's, and then one with a name of its
# own: the action knows where it lives in the repository, and reads nothing of that
# from the directory.
runner_copy="$work/_actions/jmmaloney4/sector7/$tip/.github/actions/eager-checkout"
copy_action "${runner_copy}"
copy_action "$work/run"
for copy in "${runner_copy}" "$work/run"; do
  main="$copy/main.sh"
  run_main || fail "running copy at $copy: $(both)"
  [ "$(git -C "$checkout" rev-parse HEAD)" = "$tip" ] || fail "running copy at $copy: HEAD"
done
main="$here/main.sh"
echo "ok - the comparison holds whatever the directory of the running copy is called"

# A workflow whose pin of the action is another commit of it: the copy that runs is
# not the one the commit ships.
copy_action "$work/stale/eager-checkout"
printf '\n# one more line than the commit has\n' >>"$work/stale/eager-checkout/main.sh"
main="$work/stale/eager-checkout/main.sh"
run_main && fail "stale pin: succeeded"
[ "$status" = 1 ] || fail "stale pin: status $status"
grep -qx "::error title=eager checkout::the workflows pin a commit of this action whose files are not the ones in $tip of owner/repo at .github/actions/eager-checkout. The checkout at .sector7 was removed: commit the action's change first, then pin that commit in the workflows." \
  "$work/stdout" || fail "stale pin: no error: $(both)"
[ ! -e "$checkout" ] || fail "stale pin: something is left at .sector7"
main="$here/main.sh"
echo "ok - a pinned copy of the action that differs from the commit's is refused"

# A commit that ships no copy of the action.
run_main INPUT_REF="$without" && fail "no copy: succeeded"
[ "$status" = 1 ] || fail "no copy: status $status"
grep -q "^::error title=eager checkout::the workflows pin a commit of this action whose files are not the ones in $without of owner/repo at .github/actions/eager-checkout. " \
  "$work/stdout" || fail "no copy: no error: $(both)"
[ ! -e "$checkout" ] || fail "no copy: something is left at .sector7"
echo "ok - a commit that ships no copy of the action is refused"

# A path that is not a plain directory under the workspace: the directory is removed
# and made again, so `..`, `.` and an absolute path are refused before any git runs.
# `./` and `./.` name the workspace itself.
for bad in .. . ./ ./. .// ././ a/../b a/./b ./.sector7 a//b /tmp/eager-checkout; do
  run_main INPUT_PATH="$bad" && fail "path '$bad': succeeded"
  grep -q "^::error title=eager checkout::path must be a relative directory path under the workspace, not '$bad'.$" \
    "$work/stdout" || fail "path '$bad': no error: $(both)"
  [ ! -e "$shim_dir/git.log" ] || fail "path '$bad': git ran: $(cat "$shim_dir/git.log")"
done
echo "ok - a path outside a directory under the workspace is refused before any fetch"

# check-workflows.sh holds the workflow files to the step this action replaced: an
# actions/checkout step refuses nothing but its own `path` input, wherever it sits.
flows="$work/flows"
run_check() { # run_check <workflow files>...; the status is in `status`
  status=0
  bash "$here/check-workflows.sh" "$@" >"$work/check-out" 2>"$work/check-err" || status=$?
  return 0
}
mkdir -p "$flows/ok" "$flows/far" "$flows/quoted" "$flows/flow" "$flows/two" "$flows/branch"
cat >"$flows/ok/nix.yml" <<'EOF'
      - uses: actions/checkout@v7
      # A comment at the column of the step, between two steps.
      - name: check out sector7 at this workflow's commit
        uses: jmmaloney4/sector7/.github/actions/eager-checkout@1111111111111111111111111111111111111111 # main
        with:
          repository: ${{ job.workflow_repository }}
          ref: ${{ job.workflow_sha }}
      - uses: ./.sector7/.github/actions/nix-setup
        with:
          extra-trusted-public-keys: ${{ inputs.binary-cache-public-key }}
      - uses: actions/upload-artifact@v7
        with:
          name: sector7
          path: .sector7
EOF
run_check "$flows/ok"
[ "$status" = 0 ] || fail "workflows as they should be: status $status: $(cat "$work/check-err")"
cat >"$flows/far/nix.yml" <<'EOF'
      - uses: actions/checkout@v7
        with:
          persist-credentials: false
          # a comment inside the block
          fetch-depth: 1
          fetch-tags: false
          show-progress: true
          sparse-checkout: |
            /.github/actions/
          path: .sector7
      - run: ls
EOF
cat >"$flows/quoted/nix.yml" <<'EOF'
      - uses: actions/checkout@v7
        with:
          # a comment inside the block
          path: "./.sector7"
EOF
cat >"$flows/flow/nix.yml" <<'EOF'
      - uses: actions/checkout@v7
        with: {path: .sector7, sparse-checkout: /.github/actions/}
EOF
for case in far:10 quoted:4 flow:2; do
  run_check "$flows/ok" "$flows/${case%%:*}"
  [ "$status" = 1 ] || fail "workflows, ${case%%:*}: status $status"
  grep -qx "$flows/${case%%:*}/nix.yml:${case##*:}: actions/checkout checks sector7 out at .sector7, which leaves its blobs to a lazy fetch. eager-checkout is that step now (cavinsresearch/zeus#7549)" \
    "$work/check-err" || fail "workflows, ${case%%:*}: no refusal at its line: $(cat "$work/check-err")"
done
cat >"$flows/two/nix.yml" <<'EOF'
      - uses: jmmaloney4/sector7/.github/actions/eager-checkout@1111111111111111111111111111111111111111
      - uses: jmmaloney4/sector7/.github/actions/eager-checkout@2222222222222222222222222222222222222222
EOF
cat >"$flows/branch/nix.yml" <<'EOF'
      - uses: jmmaloney4/sector7/.github/actions/eager-checkout@main
EOF
for case in two branch; do
  run_check "$flows/$case"
  [ "$status" = 1 ] || fail "workflows, $case: status $status"
  grep -q "^the workflows must use one commit of eager-checkout, by its full SHA; found: " "$work/check-err" ||
    fail "workflows, $case: no refusal: $(cat "$work/check-err")"
done
echo "ok - the workflow files are held to the step this action replaced, and to one pin"

# A comment is not a step, an input or a second pin: the old pattern or a pin quoted in
# a comment line, or in a trailing one, is not a finding. A quoted `uses:` is the action
# as much as a bare one.
mkdir -p "$flows/comment" "$flows/quses" "$flows/cpin" "$flows/tpin"
cat >"$flows/comment/nix.yml" <<'EOF'
      - uses: actions/checkout@v7
        with:
          persist-credentials: false
          # This step used to check sector7 out too, with path: .sector7 and
          # sparse-checkout: /.github/actions/. It does not any more.
      # - uses: actions/checkout@v7
      #   with:
      #     path: .sector7
      - name: check out sector7 at this workflow's commit
        uses: jmmaloney4/sector7/.github/actions/eager-checkout@1111111111111111111111111111111111111111 # main
        with:
          repository: ${{ job.workflow_repository }}
          ref: ${{ job.workflow_sha }}
EOF
run_check "$flows/ok" "$flows/comment"
[ "$status" = 0 ] || fail "workflows, a comment naming the old pattern: status $status: $(cat "$work/check-err")"
cat >"$flows/cpin/nix.yml" <<'EOF'
      # Was: uses: jmmaloney4/sector7/.github/actions/eager-checkout@main
      - uses: jmmaloney4/sector7/.github/actions/eager-checkout@1111111111111111111111111111111111111111 # main
EOF
run_check "$flows/ok" "$flows/cpin"
[ "$status" = 0 ] || fail "workflows, a commented-out pin: status $status: $(cat "$work/check-err")"
cat >"$flows/tpin/nix.yml" <<'EOF'
      - uses: jmmaloney4/sector7/.github/actions/eager-checkout@1111111111111111111111111111111111111111 # was eager-checkout@main
EOF
run_check "$flows/ok" "$flows/tpin"
[ "$status" = 0 ] || fail "workflows, a pin in a trailing comment: status $status: $(cat "$work/check-err")"
cat >"$flows/quses/nix.yml" <<'EOF'
      - uses: "actions/checkout@v7"
        with:
          path: .sector7
      - uses: 'actions/checkout@v7'
        with:
          path: .sector7
      - uses: jmmaloney4/sector7/.github/actions/eager-checkout@1111111111111111111111111111111111111111 # main
EOF
run_check "$flows/ok" "$flows/quses"
[ "$status" = 1 ] || fail "workflows, a quoted uses: status $status"
[ "$(grep -c 'actions/checkout checks sector7 out at .sector7' "$work/check-err")" = 2 ] ||
  fail "workflows, a quoted uses: $(cat "$work/check-err")"
for line in 3 6; do
  grep -q "^$flows/quses/nix.yml:${line}: actions/checkout checks sector7 out at .sector7" "$work/check-err" ||
    fail "workflows, a quoted uses: no refusal at line ${line}: $(cat "$work/check-err")"
done
echo "ok - a comment is not read as a step, an input or a second pin, and a quoted uses is"
echo "ok"
