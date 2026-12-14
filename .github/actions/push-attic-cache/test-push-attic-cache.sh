#!/usr/bin/env bash
# Tests for push-attic-cache/main.sh with stub attic and nix clients: the typed
# outcome of each push class, the deadline, the retry, and the per-path host
# lock (zeus#7196). Does not talk to a server.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
main="${here}/main.sh"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

mkdir -p "$work/bin" "$work/locks"
# Stub nix: `nix build ... --print-out-paths` prints $STUB_PATHS, or fails.
# The shebang is the running bash: the nix build sandbox has no /usr/bin/env.
{
  printf '#!%s\n' "$BASH"
  cat <<'EOF'
[ -n "${STUB_REALIZE_FAIL:-}" ] && { echo "stub nix: build failed" >&2; exit 1; }
printf '%s\n' $STUB_PATHS
EOF
} >"$work/bin/nix"
# Stub attic: logs each call; `push` fails while the counter is at or below
# $STUB_FAILS, and sleeps $STUB_SLEEP seconds first.
{
  printf '#!%s\n' "$BASH"
  cat <<'EOF'
echo "$*" >>"$STUB_LOG"
[ "$1" = push ] || exit 0
n=$(($(cat "$STUB_COUNT" 2>/dev/null || echo 0) + 1))
echo "$n" >"$STUB_COUNT"
if [ "$n" -ge "${STUB_SLEEP_FROM:-1}" ]; then sleep "${STUB_SLEEP:-0}"; fi
if [ -n "${STUB_KILL_ONCE:-}" ] && [ "$n" -eq 1 ]; then exit 137; fi
if [ "$n" -le "${STUB_FAILS:-0}" ]; then exit 1; fi
exit 0
EOF
} >"$work/attic"
chmod +x "$work/bin/nix" "$work/attic"

p1=/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-one
p2=/nix/store/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-two

# run: runs main.sh with the stubs; leaves output in $work/out, the step
# outputs in $work/gh and its exit status in $rc.
run() {
  rm -f "$work/count" "$work/log" "$work/gh" "$work/out"
  rc=0
  env PATH="$work/bin:$PATH" GITHUB_OUTPUT="$work/gh" STUB_LOG="$work/log" STUB_COUNT="$work/count" \
    ATTIC_PUSH_BIN="$work/attic" ATTIC_PUSH_RETRY_DELAY=0 ATTIC_PUSH_LOCK_DIR="$work/locks" \
    INPUT_FLAKE_ATTR=".#a .#b" INPUT_ATTIC_ENDPOINT=http://attic INPUT_ATTIC_CACHE_NAME=cache \
    INPUT_ATTIC_TOKEN=tok INPUT_SERVER_NAME=ci STUB_PATHS="$p1 $p2" \
    "$@" bash "$main" >"$work/out" 2>&1 || rc=$?
}
outcome() { sed -n 's/^outcome=//p' "$work/gh" 2>/dev/null; }

# No token: nothing attempted.
run INPUT_ATTIC_TOKEN=
[ "$rc" = 0 ] || fail "no token should exit 0, got $rc: $(cat "$work/out")"
[ "$(outcome)" = skipped ] || fail "no token should be skipped, got '$(outcome)'"

# No outputs: skipped before the client is resolved or logs in.
run INPUT_FLAKE_ATTR=
[ "$rc" = 0 ] || fail "no outputs should exit 0, got $rc"
[ "$(outcome)" = skipped ] || fail "no outputs should be skipped, got '$(outcome)'"
[ ! -e "$work/log" ] || fail "no outputs should not call attic: $(cat "$work/log")"

# A deadline that is not a positive integer is refused, before any push.
run INPUT_DEADLINE_SECONDS=soon
[ "$rc" = 1 ] || fail "invalid deadline should exit 1, got $rc"
grep -q 'Invalid deadline-seconds' "$work/out" || fail "invalid deadline should say so: $(cat "$work/out")"
[ ! -e "$work/log" ] || fail "invalid deadline should not call attic"

# A leading zero is refused (bash arithmetic would read 08 as bad octal).
run INPUT_DEADLINE_SECONDS=08
[ "$rc" = 1 ] || fail "a leading-zero deadline should exit 1, got $rc"

# Happy path: each output pushed once, -j 1, under its own lock file.
run
[ "$rc" = 0 ] || fail "push should exit 0, got $rc: $(cat "$work/out")"
[ "$(outcome)" = pushed ] || fail "push should be pushed, got '$(outcome)'"
grep -qx "push -j 1 ci:cache $p1" "$work/log" || fail "p1 should be pushed with -j 1: $(cat "$work/log")"
grep -qx "push -j 1 ci:cache $p2" "$work/log" || fail "p2 should be pushed: $(cat "$work/log")"
[ -e "$work/locks/.attic-push-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.lock" ] || fail "p1 lock file should be keyed by its hash"

# One failure is retried and the output still counts as pushed.
run STUB_FAILS=1
[ "$rc" = 0 ] || fail "retry should exit 0, got $rc"
[ "$(outcome)" = pushed ] || fail "a retried push should be pushed, got '$(outcome)': $(cat "$work/out")"
grep -q 'retrying once' "$work/out" || fail "retry should be logged: $(cat "$work/out")"

# Failing twice: warns, stays green, and goes on to the next output.
run STUB_FAILS=2
[ "$rc" = 0 ] || fail "a failed push must not fail the step, got $rc"
[ "$(outcome)" = failed ] || fail "two failures should be failed, got '$(outcome)'"
grep -q '::warning title=Attic push failed::1 of 2' "$work/out" || fail "failure warning missing: $(cat "$work/out")"
grep -qx "push -j 1 ci:cache $p2" "$work/log" || fail "a failed output must not stop the next: $(cat "$work/log")"

# A failure with no time left to retry is the deadline's doing, not a
# second failure: timed-out, and attic is called once.
run STUB_FAILS=9 ATTIC_PUSH_RETRY_DELAY=100 INPUT_DEADLINE_SECONDS=50
[ "$rc" = 0 ] || fail "an unretried failure must not fail the step, got $rc"
[ "$(outcome)" = timed-out ] || fail "a failure with no time to retry should be timed-out, got '$(outcome)': $(cat "$work/out")"
[ "$(grep -c '^push' "$work/log")" = 1 ] || fail "no retry should mean one push call: $(cat "$work/log")"

# A client killed (137) well before the deadline, as an OOM kill does, is a
# failure that gets its retry, not a timeout.
run STUB_KILL_ONCE=1
[ "$(outcome)" = pushed ] || fail "a 137 before the deadline should be retried and pushed, got '$(outcome)': $(cat "$work/out")"
grep -q 'failed (rc 137); retrying once' "$work/out" || fail "a 137 before the deadline should be retried: $(cat "$work/out")"

# A stalled upload is stopped at the deadline: warns, stays green, and the
# outputs after it are counted as not pushed.
start=$SECONDS
run STUB_SLEEP=30 INPUT_DEADLINE_SECONDS=2
took=$((SECONDS - start))
[ "$rc" = 0 ] || fail "a timed-out push must not fail the step, got $rc"
[ "$(outcome)" = timed-out ] || fail "a stalled push should be timed-out, got '$(outcome)': $(cat "$work/out")"
[ "$took" -lt 15 ] || fail "the deadline should stop the push within ~2 s (+10 s kill), took ${took}s"
grep -q '::warning title=Attic push timed out::2 of 2' "$work/out" || fail "timeout warning should count both outputs: $(cat "$work/out")"

# p1 fails twice, then p2 stalls past the deadline: the timed-out warning
# also names the earlier failure.
run STUB_FAILS=2 STUB_SLEEP_FROM=3 STUB_SLEEP=30 INPUT_DEADLINE_SECONDS=3
[ "$(outcome)" = timed-out ] || fail "fail-then-stall should be timed-out, got '$(outcome)': $(cat "$work/out")"
grep -q 'Before that, 1 output(s) failed twice (first: aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-one)' "$work/out" || fail "the timed-out warning should name the earlier failure: $(cat "$work/out")"

# Another job holds p1's lock past the deadline: this job waits, then times
# out without uploading p1.
lock1="$work/locks/.attic-push-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.lock"
flock "$lock1" sleep 6 &
holder=$!
sleep 0.5
run INPUT_DEADLINE_SECONDS=2
wait "$holder"
[ "$rc" = 0 ] || fail "a lock wait timeout must not fail the step, got $rc"
[ "$(outcome)" = timed-out ] || fail "a lock held past the deadline should be timed-out, got '$(outcome)'"
grep -q 'Another job on this host is pushing aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-one' "$work/out" || fail "the wait should be logged: $(cat "$work/out")"
if grep -q "$p1" "$work/log" 2>/dev/null; then fail "p1 must not be uploaded while another job holds its lock"; fi

# Another job releases p1's lock in time: this job waits, then pushes. The
# holder keeps it 3 s, so main.sh reaches the lock while it is still held.
flock "$lock1" sleep 3 &
holder=$!
sleep 0.5
run
wait "$holder"
[ "$(outcome)" = pushed ] || fail "after the lock is released the push should complete, got '$(outcome)': $(cat "$work/out")"
grep -q 'Waited [0-9]*s for aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-one' "$work/out" || fail "the wait time should be logged: $(cat "$work/out")"

# No lock dir (a runner with its own store): pushes without locking.
run ATTIC_PUSH_LOCK_DIR=
[ "$(outcome)" = pushed ] || fail "unlocked push should be pushed, got '$(outcome)'"

# A realize failure fails the step and pushes nothing.
run STUB_REALIZE_FAIL=1
[ "$rc" != 0 ] || fail "a realize failure must fail the step"
if grep -q '^push' "$work/log" 2>/dev/null; then fail "a realize failure must push nothing"; fi

echo "push-attic-cache tests passed"
