#!/usr/bin/env bash
# Tests for affected-filter.sh. Run: nix shell nixpkgs#jq -c bash test-affected-filter.sh
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

same='{"category":"checks","system":"x86_64-linux","name":"same","store_path":"/nix/store/aaa-same"}'
changed='{"category":"checks","system":"x86_64-linux","name":"changed","store_path":"/nix/store/bbb-changed"}'
added='{"category":"packages","system":"x86_64-linux","name":"added","store_path":"/nix/store/ccc-added"}'
broken='{"category":"checks","system":"x86_64-linux","name":"broken","store_path":"/nix/store/ddd-broken"}'
nested='{"category":"packages","system":"x86_64-linux","name":"set.leaf","store_path":"/nix/store/eee-leaf"}'
base=$(mktemp)

# filter <matrix> <base map> -> names kept, comma-separated
filter() {
  printf '%s' "$2" >"$base"
  BASE_OUTS=$base bash "$here/affected-filter.sh" <<<"$1" 2>/dev/null | jq -r 'map(.name) | join(",")'
}

got=$(filter "[$same,$changed,$added,$broken,$nested]" \
  '{"checks.same":"/nix/store/aaa-same","checks.changed":"/nix/store/zzz-changed","checks.broken":null,"packages.set.leaf":"/nix/store/eee-leaf"}')
[ "$got" = "changed,added,broken" ] || fail "keep changed, added and unevaluable, drop unchanged (got '$got')"

# Negative control: an empty base map drops nothing.
got=$(filter "[$same,$changed]" '{}')
[ "$got" = "same,changed" ] || fail "an empty base map must keep everything (got '$got')"

# The same name in another category is a different target.
got=$(filter "[$same]" '{"packages.same":"/nix/store/aaa-same"}')
[ "$got" = "same" ] || fail "category must be part of the key (got '$got')"

got=$(filter "[]" '{}')
[ "$got" = "" ] || fail "empty matrix stays empty (got '$got')"

echo "affected-filter: all tests passed"
