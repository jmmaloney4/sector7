#!/usr/bin/env bash
# push-attic-cache against a nix daemon that accepts and never answers, with the
# REAL nix client (sector7#598). On 2026-12-25 goyle's daemon queued every job's
# fetch of the attic client behind an auto-GC holding gc.lock; jobs whose build had
# passed sat in this step for 1800 s and then failed. What must hold:
#   - the whole step, client fetch included, ends within deadline-seconds (+10 s
#     to stop it), whichever phase the daemon stalls;
#   - it ends green, with a warning that names the stalled phase, and
#     outcome=timed-out;
#   - no nix client is left running against the daemon afterwards;
#   - with the pinned client in the store, getting it makes no daemon call;
#   - the default deadline is 180 s.
# PUSH_ATTIC_MAIN runs another main.sh (the negative control against an older one).
# HUNG_DAEMON_FULL=1 also runs one case at the real 180 s default.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
main="${PUSH_ATTIC_MAIN:-$here/main.sh}"
resolver="$(cd "$(dirname "$main")/../nix-setup" && pwd)/resolve-attic-client.sh"
work="$(mktemp -d)"
daemon=""
cleanup() {
  [ -z "$daemon" ] || kill "$daemon" 2>/dev/null || true
  rm -rf "$work"
}
trap cleanup EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

python3 -I "$here/fake-hung-daemon.py" "$work/daemon.sock" "$work/accepts" "$work/open" &
daemon=$!
for _ in $(seq 50); do
  [ -S "$work/daemon.sock" ] && [ -e "$work/open" ] && break
  sleep 0.1
done
[ -S "$work/daemon.sock" ] || fail "the fake daemon did not start"

mkdir -p "$work/home" "$work/sector7"
export NIX_REMOTE="unix://$work/daemon.sock"
export HOME="$work/home" XDG_CACHE_HOME="$work/home/cache" XDG_STATE_HOME="$work/home/state"
export NIX_CONFIG="experimental-features = nix-command flakes
flake-registry =
"
# A flake for the realize step and for the old resolver's `path:` build.
cat >"$work/sector7/flake.nix" <<'EOF'
{ outputs = _: { out = builtins.derivation { name = "out"; system = "x86_64-linux"; builder = "/bin/sh"; }; }; }
EOF

accepts() { cat "$work/accepts"; }
open_conns() { cat "$work/open"; }
# settle: wait until every client the test started has gone from the daemon.
settle() {
  for _ in $(seq 30); do
    [ "$(open_conns)" = 0 ] && return 0
    sleep 0.2
  done
  return 1
}

# Positive control: the real client really hangs against this daemon, so the
# cases below measure a stall and not an early error.
rc=0
timeout 3 nix build --no-link --print-out-paths "path:$work/sector7#out" >/dev/null 2>&1 || rc=$?
[ "$rc" = 124 ] || fail "positive control: nix against the hung daemon should hang (124), got rc $rc"
[ "$(accepts)" -ge 1 ] || fail "positive control: nix never reached the fake daemon"
settle || fail "positive control: the timed-out nix still holds $(open_conns) connection(s)"

# The resolver's own name for this system (arm64 is aarch64), so the pins match.
# This tree's resolver, also in the negative control (an older one lacks --system).
sys="$(bash "$here/../nix-setup/resolve-attic-client.sh" --system)" || fail "resolve-attic-client.sh --system failed"
mkdir -p "$work/store/fake-attic/bin"
{
  printf '#!%s\n' "$BASH"
  # shellcheck disable=SC2016 # expanded by the stub
  printf '%s\n' 'echo "$*" >>"'"$work"'/attic.log"'
} >"$work/store/fake-attic/bin/attic"
chmod +x "$work/store/fake-attic/bin/attic"
printf '%s %s\n' "$sys" "$work/store/fake-attic" >"$work/pins-present"
printf '%s %s\n' "$sys" /nix/store/00000000000000000000000000000000-absent-attic >"$work/pins-absent"

# run DEADLINE PINS: main.sh under a watchdog well past its own bound. Leaves the
# output in $work/out, step outputs in $work/gh, status in $rc, seconds in $took.
run() {
  local deadline="$1" pins="$2" watchdog
  watchdog=$((${deadline:-180} + 10 + 20))
  rm -f "$work/gh" "$work/out" "$work/attic.log"
  rc=0
  local start=$SECONDS
  env ${deadline:+INPUT_DEADLINE_SECONDS=$deadline} GITHUB_OUTPUT="$work/gh" \
    SECTOR7_ROOT="$work/sector7" ATTIC_CLIENT_STORE_PATHS="$pins" ATTIC_PUSH_LOCK_DIR= \
    INPUT_FLAKE_ATTR="path:$work/sector7#out" INPUT_ATTIC_ENDPOINT=http://attic.invalid \
    INPUT_ATTIC_CACHE_NAME=cache INPUT_ATTIC_TOKEN=tok INPUT_SERVER_NAME=ci \
    timeout "$watchdog" bash "$main" >"$work/out" 2>&1 || rc=$?
  took=$((SECONDS - start))
  [ "$rc" != 124 ] || fail "not bounded: the step was still running when the ${watchdog}s watchdog stopped it (deadline ${deadline:-default}). Output: $(cat "$work/out")"
}
outcome() { sed -n 's/^outcome=//p' "$work/gh" 2>/dev/null | tail -n1; }
# expect_timed_out DEADLINE PHASE: green, bounded, warned, nothing left running.
expect_timed_out() {
  local deadline="$1" phase="$2"
  [ "$rc" = 0 ] || fail "a stalled daemon must leave the job green, got rc $rc: $(cat "$work/out")"
  [ "$took" -le $((deadline + 10 + 3)) ] || fail "the step took ${took}s, past its ${deadline}s bound (+10 s to stop)"
  [ "$(outcome)" = timed-out ] || fail "outcome should be timed-out, got '$(outcome)': $(cat "$work/out")"
  grep -q "^::warning title=Attic push timed out::.*while ${phase}" "$work/out" ||
    fail "the warning should name the stalled phase '${phase}': $(cat "$work/out")"
  if grep -q '^::error' "$work/out"; then fail "a green timeout must not carry an error annotation: $(cat "$work/out")"; fi
  settle || fail "a nix client is still connected to the daemon after the step ended ($(open_conns) open)"
}

# 1. The client is not in the store and its fetch stalls on the daemon: the
#    12-25 failure. Today's code waits 1800 s here and then fails the job.
run 6 "$work/pins-absent"
expect_timed_out 6 "getting the patched attic client"
if [ -e "$work/attic.log" ]; then fail "nothing should run attic before a client was had: $(cat "$work/attic.log")"; fi

# 2. The pinned client is in the store: getting it asks the daemon nothing.
before="$(accepts)"
out="$(ATTIC_CLIENT_STORE_PATHS="$work/pins-present" timeout 10 bash "$resolver" 2>"$work/resolver.err")" ||
  fail "the pinned client should resolve: $(cat "$work/resolver.err")"
[ "$out" = "$work/store/fake-attic/bin/attic" ] || fail "the resolver should return the pinned client, got '$out'"
[ "$(accepts)" = "$before" ] || fail "the pinned client must not cost a daemon connection ($before -> $(accepts))"

# 3. Same, through the step: login runs, then the realize stalls on the daemon.
run 6 "$work/pins-present"
expect_timed_out 6 "realizing the outputs"
grep -q '^login ci http://attic.invalid tok' "$work/attic.log" || fail "the pinned client should log in: $(cat "$work/attic.log" 2>/dev/null)"
if grep -q '^push' "$work/attic.log"; then fail "nothing should be pushed when the outputs never realized"; fi

# 4. The default deadline is 180 s, in the action and in the script.
grep -q "default: '180'" "$here/action.yml" || fail "action.yml deadline-seconds should default to 180"
grep -q 'INPUT_DEADLINE_SECONDS:-180}' "$(dirname "$main")/main.sh" || fail "main.sh should default to 180"
if [ "${HUNG_DAEMON_FULL:-}" = 1 ]; then
  run "" "$work/pins-absent"
  expect_timed_out 180 "getting the patched attic client"
  echo "full default run: ${took}s"
fi

echo "push-attic-cache hung-daemon tests passed"
