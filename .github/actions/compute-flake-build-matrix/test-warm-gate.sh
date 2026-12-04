#!/usr/bin/env bash
# Tests for warm-gate.sh. Run: nix shell nixpkgs#jq -c bash test-warm-gate.sh
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

seed='{"category":"packages","name":"rust-test-deps","store_path":"/nix/store/aaa-seed"}'
other='{"category":"checks","name":"x","store_path":"/nix/store/bbb-x"}'

# run <matrix> <status-json> -> sets rc and out
run() {
  rc=0
  out=$(WARM_GATE=packages.rust-test-deps WARM_STATUS="$2" bash "$here/warm-gate.sh" <<<"$1" 2>&1) || rc=$?
}
# status <state> <description> [updated_at]; "now" is fixed at 2026-12-04T12:00:00Z.
export WARM_NOW=1796385600
status() { printf '{"state":"%s","description":"%s","target_url":"https://run/1","updated_at":"%s"}' "$1" "$2" "${3:-2026-12-04T11:30:00Z}"; }

run "[$other]" "$(status pending 'warming /nix/store/aaa-seed')"
[ "$rc" = 0 ] || fail "cached seed must pass (rc=$rc)"

run "[$seed,$other]" ""
[ "$rc" = 0 ] || fail "no status must pass (rc=$rc)"

run "[$seed]" "$(status pending 'warming /nix/store/zzz-other')"
[ "$rc" = 0 ] || fail "a PR that changes the seed must build it (rc=$rc)"

# Negative control: the one case that must refuse.
run "[$seed]" "$(status pending 'warming /nix/store/aaa-seed')"
[ "$rc" = 1 ] || fail "same seed being warmed must fail fast (rc=$rc)"
grep -Fq "https://run/1" <<<"$out" || fail "fail-fast message must name the warm run: $out"
grep -Fq "::error title=packages.rust-test-deps" <<<"$out" || fail "fail-fast must annotate: $out"

# A description truncated at GitHub's 140-char cap still matches on the store hash.
run "[$seed]" "$(status pending 'warming /nix/store/aaa-se')"
[ "$rc" = 1 ] || fail "a truncated description must still match its store hash (rc=$rc)"

# A pending status older than the bound is stale (its warm run died): build.
run "[$seed]" "$(status pending 'warming /nix/store/aaa-seed' 2026-12-04T08:00:00Z)"
[ "$rc" = 0 ] || fail "stale pending must build (rc=$rc)"
grep -Fq "warm stale" <<<"$out" || fail "stale pending must warn: $out"

run "[$seed]" "$(status success 'warmed /nix/store/aaa-seed')"
[ "$rc" = 0 ] || fail "evicted seed must build (rc=$rc)"
grep -Fq "::warning title=packages.rust-test-deps evicted" <<<"$out" || fail "eviction must warn: $out"

run "[$seed]" "$(status failure 'warmed /nix/store/aaa-seed')"
[ "$rc" = 0 ] || fail "failed warm must fall back to building (rc=$rc)"

echo "warm-gate: all tests passed"
