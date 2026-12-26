#!/usr/bin/env bash
# Tests for build-attrs.sh with a stub nix-fast-build. Needs bash and coreutils.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fail() {
  echo "FAIL: $*" >&2
  exit 1
}

# The stub fails any attribute whose name contains "bad", hangs on one containing
# "hang", and logs every call.
mkdir "$work/bin"
{
  printf '#!%s\n' "$(command -v bash)"
  cat <<'STUB'
for a in "$@"; do last=$a; done
echo "$last" >>"$STUB_LOG"
echo "TMPDIR=${TMPDIR:-} $*" >>"$STUB_LOG.args"
if [[ $last == *hang* ]]; then sleep 5; fi
if [[ $last == *oom* ]]; then kill -9 $$; fi
if [[ $last == *exit124* ]]; then exit 124; fi
[[ $last != *bad* ]]
STUB
} >"$work/bin/nix-fast-build"
chmod +x "$work/bin/nix-fast-build"

# build-attrs.sh sizes the fallback's eval budget with the matrix action's eval-resources.sh. In the
# flake check this directory is its own store path with no sibling action, so the script's path
# is passed in (MATRIX_ACTION), and the pod's memory limit and CPU count are injected, never read
# from the host: every invocation below, direct or through run(), sees the 5Gi heavy runner pod.
export EVAL_RESOURCES_SH="${MATRIX_ACTION:-$here/../compute-flake-build-matrix}/eval-resources.sh"
export EVAL_CGROUP_MEMORY_MAX_FILE="$work/memory.max" EVAL_CPU_COUNT=8
printf '%s\n' $((5 * 1024 * 1024 * 1024)) >"$work/memory.max"
run() {
  : >"$work/out"
  : >"$work/summary"
  : >"$work/log"
  : >"$work/log.args"
  rc=0
  PATH="$work/bin:$PATH" STUB_LOG="$work/log" EVAL_CGROUP_MEMORY_MAX_FILE="$work/memory.max" EVAL_CPU_COUNT=8 GITHUB_OUTPUT="$work/out" GITHUB_STEP_SUMMARY="$work/summary" \
    FLAKE_ATTR="$1" bash "$here/build-attrs.sh" >"$work/stdout" 2>&1 || rc=$?
}

# One attribute: the single-job behavior, with no summary table.
run ".#checks.x.ok"
[ "$rc" = 0 ] || fail "single ok rc=$rc"
[ "$(cat "$work/out")" = "built=.#checks.x.ok" ] || fail "single built output"
[ ! -s "$work/summary" ] || fail "single wrote a summary"

# A batch with failures: every attr is attempted, each failure is annotated by name,
# the successes are handed to the push, and the step fails.
run ".#checks.x.a .#checks.x.bad1 .#checks.x.b .#checks.x.bad2"
[ "$rc" = 1 ] || fail "batch with failures must fail (rc=$rc)"
[ "$(wc -l <"$work/log" | tr -d ' ')" = 4 ] || fail "keep-going: not every attr was attempted"
[ "$(cat "$work/out")" = "built=.#checks.x.a .#checks.x.b" ] || fail "built list: $(cat "$work/out")"
grep -Fqx "::error title=.#checks.x.bad1::nix build failed for .#checks.x.bad1 (see its log group above)" "$work/stdout" ||
  fail "bad1 not annotated"
grep -Fq "::error title=.#checks.x.bad2::" "$work/stdout" || fail "bad2 not annotated"
[ "$(grep -c '::error' "$work/stdout")" = 2 ] || fail "only the failures are annotated"
grep -Fq "### Batch: 2 built, 2 failed" "$work/summary" || fail "summary header"
# Each failure is annotated when its target ends, before the next target starts, so
# a job timeout mid-batch cannot drop the annotations of targets already failed.
err_line=$(grep -n '::error title=.#checks.x.bad1::' "$work/stdout" | cut -d: -f1)
next_line=$(grep -n 'Building via nix-fast-build: .#checks.x.b$' "$work/stdout" | cut -d: -f1)
[ "$err_line" -lt "$next_line" ] || fail "bad1 annotated only after later targets ran"

# A clean batch passes.
run $'.#checks.x.a\n.#checks.x.b'
[ "$rc" = 0 ] || fail "clean batch rc=$rc"
[ "$(cat "$work/out")" = "built=.#checks.x.a .#checks.x.b" ] || fail "clean batch built"

# A hung target in a batch is killed at BUILD_ATTR_TIMEOUT and fails by name, as a
# timeout; the batch goes on to the targets after it.
t0=$SECONDS
BUILD_ATTR_TIMEOUT=1s run ".#checks.x.a .#checks.x.hang .#checks.x.b .#checks.x.bad1"
[ $((SECONDS - t0)) -lt 4 ] || fail "hung target was not cut off at its limit"
[ "$rc" = 1 ] || fail "batch with a timeout must fail (rc=$rc)"
[ "$(wc -l <"$work/log" | tr -d ' ')" = 4 ] || fail "timeout: the batch did not go on past the hung target"
[ "$(cat "$work/out")" = "built=.#checks.x.a .#checks.x.b" ] || fail "timeout built list: $(cat "$work/out")"
grep -Fq "::error title=.#checks.x.hang::nix build timed out for .#checks.x.hang after 1s" "$work/stdout" ||
  fail "hung target not annotated as a timeout: $(cat "$work/stdout")"
grep -Fqx "::error title=.#checks.x.bad1::nix build failed for .#checks.x.bad1 (see its log group above)" "$work/stdout" ||
  fail "an ordinary failure next to a timeout must keep its own message"
[ "$(grep -c '::error' "$work/stdout")" = 2 ] || fail "timeout batch: only the failures are annotated"
# shellcheck disable=SC2016 # literal backticks: the summary's markdown
grep -Fq '| `.#checks.x.hang` | ⏱️ timed out |' "$work/summary" || fail "summary does not mark the timeout"

# A target SIGKILLed before its limit (an OOM kill: also exit 137) is an ordinary
# failure, not a timeout.
BUILD_ATTR_TIMEOUT=1h run ".#checks.x.a .#checks.x.oom"
[ "$rc" = 1 ] || fail "oom batch rc=$rc"
grep -Fqx "::error title=.#checks.x.oom::nix build failed for .#checks.x.oom (see its log group above)" "$work/stdout" ||
  fail "a SIGKILL before the limit must not read as a timeout: $(cat "$work/stdout")"

# A target that exits 124 itself, before its limit, is not a timeout either.
BUILD_ATTR_TIMEOUT=1h run ".#checks.x.a .#checks.x.exit124"
[ "$rc" = 1 ] || fail "exit124 batch rc=$rc"
grep -Fqx "::error title=.#checks.x.exit124::nix build failed for .#checks.x.exit124 (see its log group above)" "$work/stdout" ||
  fail "a target's own exit 124 before the limit must not read as a timeout"

# A limit this script cannot read in seconds is refused, never replaced by a default.
for bad in soon a1m 5d 0 00s; do
  BUILD_ATTR_TIMEOUT=$bad run ".#checks.x.a .#checks.x.b"
  [ "$rc" = 1 ] || fail "BUILD_ATTR_TIMEOUT=$bad must fail (rc=$rc)"
  [ ! -s "$work/log" ] || fail "BUILD_ATTR_TIMEOUT=$bad must fail before building"
done

# A lone attribute has no per-attribute limit (the job timeout bounds it), so a slow
# solo or build-first target is not cut off: the same slow stub runs to success.
BUILD_ATTR_TIMEOUT=1s run ".#checks.x.hang"
[ "$rc" = 0 ] || fail "lone slow attr must not be timed out (rc=$rc)"
[ "$(cat "$work/out")" = "built=.#checks.x.hang" ] || fail "lone slow attr built"

# Nothing to build is an error, not a green no-op.
run ""
[ "$rc" = 1 ] || fail "empty FLAKE_ATTR must fail"

# Own store (no CI_GCROOTS_JOB_DIR): no out-links, TMPDIR untouched.
run ".#checks.x.a .#checks.x.b"
grep -q -- '--out-link' "$work/log.args" && fail "own store must not make out-links"
[ "$(grep -c -- '--no-link' "$work/log.args")" = 2 ] || fail "own store passes --no-link"

# Warm-store runner (zeus#6712): nix-fast-build's temp dir and every attribute's
# out-link live under the host-visible job dir, one distinct link base per attribute.
gc="$work/gcroots"
mkdir "$gc"
CI_GCROOTS_JOB_DIR="$gc" run ".#checks.x.a .#checks.x.b .#checks.x.c"
[ "$rc" = 0 ] || fail "gcroots batch rc=$rc"
[ "$(grep -c "^TMPDIR=$gc/tmp " "$work/log.args")" = 3 ] || fail "TMPDIR not under the job dir: $(cat "$work/log.args")"
[ -d "$gc/tmp" ] || fail "job tmp dir not created"
[ "$(grep -o -- "--out-link $gc/result-[0-9]*" "$work/log.args" | sort -u | wc -l | tr -d ' ')" = 3 ] ||
  fail "out-link bases must be distinct per attribute: $(cat "$work/log.args")"
grep -q -- '--no-link' "$work/log.args" && fail "warm-store run must not pass --no-link"

# --- seven#1682: build detect's derivations, no evaluation -------------------------
# A valid .drv is built with `nix build '<drv>^*'`; a missing or unknown one falls
# back to nix-fast-build, so a cold runner whose store lacks it still builds.
d1=/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-one.drv
d2=/nix/store/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-two.drv
d3=/nix/store/cccccccccccccccccccccccccccccccc-bad.drv
{
  printf '#!%s\n' "$(command -v bash)"
  cat <<'STUB'
# nix-store --check-validity <drv>: valid unless the name says "missing"
[[ $2 != *missing* ]]
STUB
} >"$work/bin/nix-store"
{
  printf '#!%s\n' "$(command -v bash)"
  cat <<'STUB'
echo "nix $*" >>"$STUB_NIX_LOG"
for a in "$@"; do last=$a; done
[[ $last != *bad* ]]
STUB
} >"$work/bin/nix"
chmod +x "$work/bin/nix-store" "$work/bin/nix"
drvrun() {
  : >"$work/out"
  : >"$work/summary"
  : >"$work/log"
  : >"$work/log.args"
  : >"$work/nixlog"
  rc=0
  PATH="$work/bin:$PATH" STUB_LOG="$work/log" STUB_NIX_LOG="$work/nixlog" GITHUB_OUTPUT="$work/out" GITHUB_STEP_SUMMARY="$work/summary" \
    FLAKE_ATTR="$1" DRV_PATHS="$2" bash "$here/build-attrs.sh" >"$work/stdout" 2>&1 || rc=$?
}

# A valid derivation: built by nix build, nix-fast-build (which evaluates) never runs.
drvrun ".#checks.x.a" "$d1"
[ "$rc" = 0 ] || fail "drv build rc=$rc: $(cat "$work/stdout")"
[ ! -s "$work/log" ] || fail "nix-fast-build ran for a valid derivation: $(cat "$work/log")"
grep -Fq "nix build" "$work/nixlog" && grep -Fq -- "${d1}^*" "$work/nixlog" || fail "nix build of ${d1}^*: $(cat "$work/nixlog")"
# The cache push gets the derivation, not the attribute: it must not evaluate the checkout.
[ "$(cat "$work/out")" = "built=${d1}^*" ] || fail "drv built output: $(cat "$work/out")"

# A derivation the store lacks (a cold runner): the old path, with a visible note.
drvrun ".#checks.x.a" "/nix/store/dddddddddddddddddddddddddddddddd-missing.drv"
[ "$rc" = 0 ] || fail "fallback rc=$rc"
[ ! -s "$work/nixlog" ] || fail "nix build ran for a derivation the store lacks"
[ "$(wc -l <"$work/log" | tr -d ' ')" = 1 ] || fail "fallback did not run nix-fast-build"
grep -Fq "not valid in this store" "$work/stdout" || fail "fallback is silent: $(cat "$work/stdout")"

# A batch pairs derivations by position; "-" is an attribute without one. A failing
# derivation fails by name and the batch goes on.
drvrun ".#checks.x.a .#checks.x.b .#checks.x.bad .#checks.x.c" "$d1 - $d3 $d2"
[ "$rc" = 1 ] || fail "drv batch with a failure must fail (rc=$rc)"
[ "$(cat "$work/out")" = "built=${d1}^* .#checks.x.b ${d2}^*" ] || fail "drv batch built: $(cat "$work/out")"
[ "$(wc -l <"$work/nixlog" | tr -d ' ')" = 3 ] || fail "three derivations are built by nix build: $(cat "$work/nixlog")"
[ "$(wc -l <"$work/log" | tr -d ' ')" = 1 ] || fail "only the attr without a derivation uses nix-fast-build"
grep -Fqx "::error title=.#checks.x.bad::nix build failed for .#checks.x.bad (see its log group above)" "$work/stdout" ||
  fail "failed derivation not annotated by attribute"

# NEGATIVE CONTROL: a malformed path (no whitespace, so it reaches the check) is never
# passed to nix: it falls back, and the build succeeds the old way.
for bad in '/nix/store/x;id.drv' 'relative.drv' '/nix/store/short-x.drv'; do
  drvrun ".#checks.x.a" "$bad"
  [ "$rc" = 0 ] || fail "malformed $bad: rc=$rc"
  [ ! -s "$work/nixlog" ] || fail "a malformed derivation reached nix build: $bad"
  [ "$(wc -l <"$work/log" | tr -d ' ')" = 1 ] || fail "malformed $bad did not fall back"
  grep -Fq "malformed derivation path" "$work/stdout" || fail "malformed $bad: silent"
done
# A count that does not match the attributes is a loud error, not a silent mispairing.
drvrun ".#checks.x.a .#checks.x.b" "$d1"
[ "$rc" = 1 ] || fail "mismatched DRV_PATHS count must fail (rc=$rc)"
[ ! -s "$work/log" ] && [ ! -s "$work/nixlog" ] || fail "mismatched count built something"

# The GC takes the .drv between the check and the build (nix build fails, and the drv is
# no longer valid): not a build failure; the attribute is built the old way.
mkdir -p "$work/vanish"
cat >"$work/vanish/nix-store" <<STUB
#!$(command -v bash)
# valid on the first check, gone after the build ran
if [ -e "$work/vanish/built" ]; then exit 1; fi
exit 0
STUB
cat >"$work/vanish/nix" <<STUB
#!$(command -v bash)
echo "nix \$*" >>"\$STUB_NIX_LOG"
: >"$work/vanish/built"
exit 1
STUB
chmod +x "$work/vanish/nix-store" "$work/vanish/nix"
: >"$work/log"
: >"$work/nixlog"
rc=0
PATH="$work/vanish:$work/bin:$PATH" STUB_LOG="$work/log" STUB_NIX_LOG="$work/nixlog" GITHUB_OUTPUT="$work/out" \
  FLAKE_ATTR=".#checks.x.a" DRV_PATHS="$d1" bash "$here/build-attrs.sh" >"$work/stdout" 2>&1 || rc=$?
[ "$rc" = 0 ] || fail "GC mid-build must fall back, not fail (rc=$rc): $(cat "$work/stdout")"
[ "$(wc -l <"$work/log" | tr -d ' ')" = 1 ] || fail "GC mid-build did not fall back to nix-fast-build"
[ "$(cat "$work/out")" = "built=.#checks.x.a" ] || fail "GC fallback built output: $(cat "$work/out")"
# A real build failure with the drv still valid stays a failure (no retry through eval).
drvrun ".#checks.x.bad" "$d3"
[ "$rc" = 1 ] && [ ! -s "$work/log" ] || fail "a failing valid drv must fail without evaluating (rc=$rc)"

# nix-fast-build absent from PATH: resolved ONCE for all fallbacks, not per attribute.
mkdir -p "$work/nobin"
cat >"$work/nobin/nix" <<STUB
#!$(command -v bash)
echo "nix \$*" >>"\$STUB_NIX_LOG"
if [ "\$1 \$2" = "build --no-link" ]; then
  mkdir -p "$work/ffb/bin"
  cp "$work/bin/nix-fast-build" "$work/ffb/bin/nix-fast-build"
  echo "$work/ffb"
fi
STUB
chmod +x "$work/nobin/nix"
ln -sf "$(command -v bash)" "$work/nobin/bash"
for c in dirname cat mkdir cp head wc tr ls timeout; do ln -sf "$(command -v $c)" "$work/nobin/$c" 2>/dev/null || true; done
: >"$work/log"
: >"$work/nixlog"
rc=0
env -i PATH="$work/nobin" HOME="$work" EVAL_RESOURCES_SH="$EVAL_RESOURCES_SH" EVAL_CGROUP_MEMORY_MAX_FILE="$EVAL_CGROUP_MEMORY_MAX_FILE" EVAL_CPU_COUNT=8 STUB_LOG="$work/log" STUB_NIX_LOG="$work/nixlog" GITHUB_OUTPUT="$work/out" \
  FLAKE_ATTR=".#checks.x.a .#checks.x.b .#checks.x.c" "$(command -v bash)" "$here/build-attrs.sh" >"$work/stdout" 2>&1 || rc=$?
[ "$rc" = 0 ] || fail "absent nix-fast-build: rc=$rc $(cat "$work/stdout")"
[ "$(grep -c 'nixpkgs#nix-fast-build' "$work/nixlog")" = 1 ] || fail "nix-fast-build resolved more than once: $(cat "$work/nixlog")"
[ "$(wc -l <"$work/log" | tr -d ' ')" = 3 ] || fail "three fallbacks must run three builds"

# Warm-store runner: the derivation build roots its outputs in the job dir like the old path.
CI_GCROOTS_JOB_DIR="$gc" drvrun ".#checks.x.a .#checks.x.b" "$d1 $d2"
[ "$rc" = 0 ] || fail "gcroots drv rc=$rc"
[ "$(grep -o -- "--out-link $gc/result-[0-9]*" "$work/nixlog" | sort -u | wc -l | tr -d ' ')" = 2 ] ||
  fail "drv builds need distinct out-links in the job dir: $(cat "$work/nixlog")"

# sector7#577's rule: a daemon store with no host-visible root for the outputs never gets
# an unrooted build of detect's drv; the old path (which warns) is used.
NIX_REMOTE=daemon drvrun ".#checks.x.a" "$d1"
[ "$rc" = 0 ] && [ ! -s "$work/nixlog" ] || fail "daemon store without a job dir must not nix build the drv (rc=$rc)"
grep -Fq "no host-visible root" "$work/stdout" || fail "daemon store without a job dir: silent"

# nix-fast-build defaults --eval-workers to the CPU count (80 on goyle) and nix-eval-jobs
# before v2.35 starts every worker, each loading the flake root, for ONE attribute
# (seven#1682). Every attribute is evaluated by one worker. Its memory cap must be at least
# detect's per-worker cap: at a smaller cap, an output detect killed would be killed here too.
matrix_action="${MATRIX_ACTION:-$here/../compute-flake-build-matrix}"
detect_cap() { # memory.max in bytes: detect's per-worker budget
  printf '%s\n' "$1" >"$work/detect.max"
  EVAL_CGROUP_MEMORY_MAX_FILE="$work/detect.max" EVAL_CPU_COUNT=8 INPUT_EVAL_WORKERS='' INPUT_EVAL_MAX_MEMORY_MIB='' \
    bash "$matrix_action/eval-resources.sh" | cut -d' ' -f2
}
fallback_cap() { grep -oE -- '--eval-max-memory-size [0-9]+' "$work/log.args" | head -1 | tr -dc 0-9; }
for gib in 5 10 16; do
  bytes=$((gib * 1024 * 1024 * 1024))
  printf '%s\n' "$bytes" >"$work/memory.max"
  run ".#checks.x.a .#checks.x.b"
  [ "$(grep -c -- '--eval-workers 1 ' "$work/log.args")" = 2 ] ||
    fail "${gib}Gi: nix-fast-build must run with one eval worker: $(cat "$work/log.args")"
  fb="$(fallback_cap)"
  [ -n "$fb" ] && [ "$fb" -ge "$(detect_cap "$bytes")" ] ||
    fail "${gib}Gi: the fallback's eval cap ($fb) must be at least detect's ($(detect_cap "$bytes"))"
  case "$gib" in
  5) [ "$fb" = 4096 ] || fail "5Gi pod: fallback cap $fb, expected the old 4096" ;;
  10) [ "$fb" = 8192 ] || fail "10Gi pod: fallback cap $fb, expected 8192 (limit less 2 GiB)" ;;
  esac
done

echo "test-build-attrs: ok"
