#!/usr/bin/env bash
# Tests for eval-resources.sh. Needs only bash.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

GIB=$((1024 * 1024 * 1024))

# resolve <memory.max contents|-> <cpus> [workers input] [memory input]: prints "<workers> <mib>"
resolve() {
  local limit="$1" cpus="$2" file="$tmp/memory.max"
  if [ "$limit" = - ]; then file="$tmp/missing"; else printf '%s\n' "$limit" >"$file"; fi
  EVAL_CGROUP_MEMORY_MAX_FILE="$file" EVAL_CPU_COUNT="$cpus" \
    INPUT_EVAL_WORKERS="${3:-}" INPUT_EVAL_MAX_MEMORY_MIB="${4:-}" bash "$here/eval-resources.sh"
}
expect() { # description expected actual
  [ "$2" = "$3" ] || fail "$1: expected '$2', got '$3'"
}

# The old behaviour is the floor: unreadable or absent limit, and the 5Gi heavy runner pod.
expect "no file" "1 3072" "$(resolve - 8)"
expect "max" "1 3072" "$(resolve max 8)"
expect "5Gi pod" "1 3072" "$(resolve $((5 * GIB)) 8)"
expect "tiny pod never goes below the old budget" "1 3072" "$(resolve $((2 * GIB)) 8)"

# A bigger pod buys more workers, up to the cap and the CPU count.
expect "10Gi pod" "2 4096" "$(resolve $((10 * GIB)) 8)"
expect "64Gi pod is capped" "2 31744" "$(resolve $((64 * GIB)) 8)"
expect "one CPU pod keeps one worker" "1 8192" "$(resolve $((10 * GIB)) 1)"

# Explicit inputs win over the derived values, each independently.
expect "workers input splits the budget" "4 3072" "$(resolve $((10 * GIB)) 8 4)"
expect "one pinned worker gets the whole usable budget" "1 8192" "$(resolve $((10 * GIB)) 8 1)"
expect "memory input" "2 6144" "$(resolve $((10 * GIB)) 8 "" 6144)"
expect "both inputs, no limit" "3 5000" "$(resolve - 8 3 5000)"

# Negative control: a set but malformed input must fail loudly, not fall back.
for bad in 0 -1 abc 1.5 "1 2"; do
  if resolve - 8 "$bad" >/dev/null 2>&1; then fail "workers '$bad' was accepted"; fi
  if resolve - 8 "" "$bad" >/dev/null 2>&1; then fail "memory '$bad' was accepted"; fi
done

echo "test-eval-resources: ok"
