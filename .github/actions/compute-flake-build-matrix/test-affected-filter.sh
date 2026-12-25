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
  '{"checks.x86_64-linux.same":"/nix/store/aaa-same","checks.x86_64-linux.changed":"/nix/store/zzz-changed","checks.x86_64-linux.broken":null,"packages.x86_64-linux.set.leaf":"/nix/store/eee-leaf"}')
[ "$got" = "changed,added,broken" ] || fail "keep changed, added and unevaluable, drop unchanged (got '$got')"

# Negative control: an empty base map drops nothing.
got=$(filter "[$same,$changed]" '{}')
[ "$got" = "same,changed" ] || fail "an empty base map must keep everything (got '$got')"

# The same name in another category is a different target.
got=$(filter "[$same]" '{"packages.x86_64-linux.same":"/nix/store/aaa-same"}')
[ "$got" = "same" ] || fail "category must be part of the key (got '$got')"

# The same category and name on another system is a different target: an unchanged
# Darwin out path must not drop a Linux target (PR-Agent on sector7#506).
darwin='{"category":"checks","system":"aarch64-darwin","name":"same","store_path":"/nix/store/fff-same"}'
got=$(filter "[$same,$darwin]" '{"checks.aarch64-darwin.same":"/nix/store/fff-same","checks.x86_64-linux.same":"/nix/store/zzz-same"}')
[ "$got" = "same" ] || fail "system must be part of the key (got '$got')"
got=$(filter "[$darwin]" '{"checks.x86_64-linux.same":"/nix/store/fff-same"}')
[ "$got" = "same" ] || fail "another system's path must not match (got '$got')"

got=$(filter "[]" '{}')
[ "$got" = "" ] || fail "empty matrix stays empty (got '$got')"

# sector7#588: an output detect could not evaluate carries a store_path of its own, never a
# real out path, so no base value drops it: the base also failed (null), lacks it, or has
# a path. A failed output must be built (its job evaluates it again) or it is skipped
# by omission.
unev='{"category":"checks","system":"x86_64-linux","name":"unev","store_path":"unevaluated:.#checks.x86_64-linux.unev"}'
got=$(filter "[$unev]" '{"checks.x86_64-linux.unev":null}')
[ "$got" = "unev" ] || fail "an unevaluated output must survive when the base is also unevaluated (got '$got')"
got=$(filter "[$unev]" '{}')
[ "$got" = "unev" ] || fail "an unevaluated output must survive when the base lacks it (got '$got')"
got=$(filter "[$unev]" '{"checks.x86_64-linux.unev":"/nix/store/aaa-unev"}')
[ "$got" = "unev" ] || fail "an unevaluated output must survive when the base has a path (got '$got')"

echo "affected-filter: all tests passed"
