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

# The stub fails any attribute whose name contains "bad" and logs every call.
mkdir "$work/bin"
{
  printf '#!%s\n' "$(command -v bash)"
  cat <<'STUB'
for a in "$@"; do last=$a; done
echo "$last" >>"$STUB_LOG"
[[ $last != *bad* ]]
STUB
} >"$work/bin/nix-fast-build"
chmod +x "$work/bin/nix-fast-build"

run() {
  : >"$work/out"
  : >"$work/summary"
  : >"$work/log"
  rc=0
  PATH="$work/bin:$PATH" STUB_LOG="$work/log" GITHUB_OUTPUT="$work/out" GITHUB_STEP_SUMMARY="$work/summary" \
    FLAKE_ATTR="$1" bash "$here/build-attrs.sh" >"$work/stdout" 2>&1 || rc=$?
}

# One attribute: the single-job behaviour, with no summary table.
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

# A clean batch passes.
run $'.#checks.x.a\n.#checks.x.b'
[ "$rc" = 0 ] || fail "clean batch rc=$rc"
[ "$(cat "$work/out")" = "built=.#checks.x.a .#checks.x.b" ] || fail "clean batch built"

# Nothing to build is an error, not a green no-op.
run ""
[ "$rc" = 1 ] || fail "empty FLAKE_ATTR must fail"

echo "test-build-attrs: ok"
