#!/usr/bin/env bash
# Tests for run-gcroots.sh. Needs only bash.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fail() {
  echo "FAIL: $*" >&2
  exit 1
}
run() {
  rc=0
  out=$(env -i PATH="$PATH" "$@" bash "$here/run-gcroots.sh" 2>"$work/err") || rc=$?
}

# Own store: nothing to root, nothing printed.
run GITHUB_RUN_ID=7
[ "$rc" = 0 ] && [ -z "$out" ] || fail "own store must print nothing (rc=$rc out=$out)"

# Daemon store with a writable base: a run-and-attempt keyed directory under it.
mkdir "$work/base"
run NIX_REMOTE=daemon CI_GCROOTS_BASE="$work/base" GITHUB_RUN_ID=7 GITHUB_RUN_ATTEMPT=2
[ "$rc" = 0 ] || fail "daemon, base: rc=$rc $(cat "$work/err")"
[ "$out" = "$work/base/run-7-2" ] && [ -d "$out" ] || fail "daemon, base: dir $out"

# A job dir is never the home of the run's roots (it dies with its job).
mkdir "$work/job"
run NIX_REMOTE=daemon CI_GCROOTS_BASE="$work/base" CI_GCROOTS_JOB_DIR="$work/job" GITHUB_RUN_ID=8
[ "$out" = "$work/base/run-8-1" ] || fail "CI_GCROOTS_JOB_DIR must be ignored: $out"
[ -z "$(ls -A "$work/job")" ] || fail "something was rooted in the job dir"

# NEGATIVE CONTROL (refuse, never evaluate unrooted): daemon store, no usable base.
run NIX_REMOTE=daemon CI_GCROOTS_BASE="$work/missing" GITHUB_RUN_ID=7
[ "$rc" = 1 ] && [ -z "$out" ] || fail "missing base must refuse (rc=$rc)"
grep -q 'garden#3925' "$work/err" || fail "refusal must say why: $(cat "$work/err")"
chmod 555 "$work/base"
if [ "$(id -u)" != 0 ]; then
  run NIX_REMOTE=daemon CI_GCROOTS_BASE="$work/base" GITHUB_RUN_ID=9
  [ "$rc" = 1 ] || fail "read-only base must refuse (rc=$rc)"
fi
chmod 755 "$work/base"
run NIX_REMOTE=daemon CI_GCROOTS_BASE="$work/base"
[ "$rc" = 1 ] || fail "no run id must refuse (rc=$rc)"

echo "test-run-gcroots: ok"
