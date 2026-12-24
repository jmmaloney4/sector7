#!/usr/bin/env bash
# Tests for batch-matrix.sh. Needs only bash and jq.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
batch() { BATCH_SIZE="$1" SOLO="${2:-}" bash "$here/batch-matrix.sh"; }
fail() {
  echo "FAIL: $*" >&2
  exit 1
}
entries() {
  jq -nc --argjson n "$1" --arg c "$2" --argjson extra "${3:-{\}}" \
    '[range($n) | {category: $c, system: "x", name: "t\(. + 100)", flake_attr: ".#\($c).x.t\(. + 100)"} + $extra]'
}
# every attr the matrix will build, sorted: batches expanded
attrs() { jq -r '.[] | .flake_attr | split(" ")[]' | sort; }

checks="$(entries 10 checks)"

# Off: unset, 0 -> untouched.
[ "$(batch 0 <<<"$checks")" = "$checks" ] || fail "size 0 is not a pass-through"
[ "$(BATCH_SIZE='' bash "$here/batch-matrix.sh" <<<"$checks")" = "$checks" ] || fail "unset is not a pass-through"
if BATCH_SIZE=x bash "$here/batch-matrix.sh" <<<"$checks" 2>/dev/null; then fail "a non-integer size is accepted"; fi

# 10 targets at 4 per batch -> 3 batches of 4, 4, 2, named in order.
out="$(batch 4 <<<"$checks")"
[ "$(jq -r 'map(.name) | join(" ")' <<<"$out")" = "small-1-of-3 small-2-of-3 small-3-of-3" ] || fail "batch names: $out"
[ "$(jq -r 'map(.targets) | join(" ")' <<<"$out")" = "4 4 2" ] || fail "batch sizes"
[ "$(jq -r 'map(.category) | unique | join(" ")' <<<"$out")" = "batch" ] || fail "batch category"
[ "$(attrs <<<"$out")" = "$(attrs <<<"$checks")" ] || fail "targets lost or duplicated"

# Solo globs, build-first, images and runner hints pass through and are not batched.
mixed="$(jq -nc --argjson c "$checks" \
  --argjson f "$(entries 1 packages '{"first":true}')" \
  --argjson i "$(jq -c 'map(.name = "img")' <<<"$(entries 1 packages '{"is_image":true}')")" \
  --argjson r "$(jq -c 'map(.name = "pinned")' <<<"$(entries 1 checks '{"runs_on":"[\"big\"]"}')")" \
  '$f + $c + $i + $r')"
out="$(batch 3 'checks.t10[01]' <<<"$mixed")"
[ "$(jq -r '[.[] | select(.category != "batch") | "\(.category).\(.name)"] | join(" ")' <<<"$out")" = \
  "packages.t100 checks.t100 checks.t101 packages.img checks.pinned" ] || fail "pass-through set/order: $out"
[ "$(jq '[.[] | select(.category == "batch") | .targets] | add' <<<"$out")" = 8 ] || fail "8 left to batch"
[ "$(attrs <<<"$out")" = "$(attrs <<<"$mixed")" ] || fail "mixed: targets lost or duplicated"

# Packing does not depend on input order.
a="$(batch 3 <<<"$checks")"
b="$(jq -c reverse <<<"$checks" | batch 3)"
[ "$a" = "$b" ] || fail "packing depends on input order"

# Nothing to batch: no batch entries, input unchanged.
[ "$(batch 5 'checks.*' <<<"$checks")" = "$checks" ] || fail "all-solo is not a pass-through"
[ "$(batch 5 <<<'[]')" = "[]" ] || fail "empty"

# The real shape: 186 small checks at 32 a batch -> 6 jobs instead of 186.
[ "$(entries 186 checks | batch 32 | jq length)" = 6 ] || fail "186/32"

# drv_path (seven#1682): a batch entry carries its targets' derivations in flake_attr's
# order, "-" for a target without one, so build-attrs.sh can pair them by position.
withdrv="$(jq -c 'to_entries | map(.value + (if .key % 3 == 2 then {} else {drv_path: "/nix/store/d\(.key).drv"} end))' <<<"$(entries 6 checks)")"
out="$(batch 6 <<<"$withdrv")"
[ "$(jq -r '.[0].drv_path' <<<"$out")" = "/nix/store/d0.drv /nix/store/d1.drv - /nix/store/d3.drv /nix/store/d4.drv -" ] ||
  fail "batch drv_path order: $out"
[ "$(jq -r '.[0].flake_attr | split(" ") | length' <<<"$out")" = "$(jq -r '.[0].drv_path | split(" ") | length' <<<"$out")" ] ||
  fail "drv_path and flake_attr must pair one to one"
# No target has one: the key is absent (old matrices keep their shape).
[ "$(batch 6 <<<"$checks" | jq -r '.[0] | has("drv_path")')" = false ] || fail "absent drv_path must stay absent"
# A pass-through entry keeps its own drv_path untouched.
solo="$(batch 6 'checks.t100' <<<"$withdrv")"
[ "$(jq -r '.[] | select(.name == "t100") | .drv_path' <<<"$solo")" = "/nix/store/d0.drv" ] || fail "solo drv_path lost"

echo "test-batch-matrix: ok"
