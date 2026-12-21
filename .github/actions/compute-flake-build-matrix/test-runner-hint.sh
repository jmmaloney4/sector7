#!/usr/bin/env bash
# Tests for include.jq (meta.ci.runner -> runs_on). Needs only bash and jq.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
inc() { jq -c -f "$here/include.jq"; }
fail() {
  echo "FAIL: $*" >&2
  exit 1
}

base='{"attr":"packages.a","category":"packages","system":"x","name":"a","flake_attr":".#packages.x.a","cached":false,"store_path":"/nix/store/aaa-a","is_image":false,"ci_skip":false}'
with() { jq -c --argjson r "$1" '. + {runner: $r}' <<<"$base"; }

# No hint (absent or null): byte-identical to the pre-hint output.
want='[{"category":"packages","system":"x","name":"a","flake_attr":".#packages.x.a","store_path":"/nix/store/aaa-a"}]'
[ "$(inc <<<"[$base]")" = "$want" ] || fail "absent hint changed output"
[ "$(inc <<<"[$(with null)]")" = "$want" ] || fail "null hint changed output"

# String -> single-label array; list verbatim.
[ "$(inc <<<"[$(with '"heavy"')]" | jq -r '.[0].runs_on')" = '["heavy"]' ] || fail "string hint"
[ "$(inc <<<"[$(with '["self-hosted","heavy"]')]" | jq -r '.[0].runs_on')" = '["self-hosted","heavy"]' ] || fail "list hint"
# runs_on is a JSON string that fromJson would accept.
[ "$(inc <<<"[$(with '["self-hosted","heavy"]')]" | jq -r '.[0].runs_on | fromjson | length')" = 2 ] || fail "runs_on not JSON"

# Images keep is_image and carry the hint too.
img="$(jq -c '. + {is_image:true, cached:true, runner:"heavy"}' <<<"$base")"
[ "$(inc <<<"[$img]" | jq -c '.[0] | [.is_image, .runs_on]')" = '[true,"[\"heavy\"]"]' ] || fail "image hint"

# An entry without an out path is an error naming the attr: the affected filter and the
# warm gate key on it, and a null would silently turn both off.
if out="$(inc <<<"[$(jq -c 'del(.store_path)' <<<"$base")]" 2>&1)"; then fail "missing store_path accepted: $out"; fi
case $out in *"packages.a: missing store_path"*) ;; *) fail "missing store_path error lacks attr: $out" ;; esac

# Skipped and cached entries are still dropped.
[ "$(inc <<<"[$(jq -c '. + {ci_skip:true, runner:"heavy"}' <<<"$base")]")" = '[]' ] || fail "skip not honoured"

# Invalid hints fail loudly and name the attr, even for a cached entry.
for bad in '""' '[]' '[""]' '[1]' '["a",null]' '{"cpu":2}' '3' 'true'; do
  if out="$(inc <<<"[$(jq -c --argjson r "$bad" '. + {runner: $r, cached: true}' <<<"$base")]" 2>&1)"; then
    fail "invalid hint $bad accepted: $out"
  fi
  case $out in *"packages.a"*"invalid meta.ci.runner"*) ;; *) fail "error for $bad lacks attr/message: $out" ;; esac
done

# The jq extraction in main.sh keeps `false` (jq's `//` would drop it).
ext='(.meta.ci? | if type == "object" and has("runner") then .runner else null end)'
[ "$(jq -c "$ext" <<<'{"meta":{"ci":{"runner":false}}}')" = false ] || fail "false lost in extraction"
[ "$(jq -c "$ext" <<<'{"meta":{}}')" = null ] || fail "absent not null"
[ "$(jq -c "$ext" <<<'{"meta":{"ci":{"skip":true}}}')" = null ] || fail "no runner not null"
if inc <<<"[$(jq -c '. + {runner: false}' <<<"$base")]" 2>/dev/null; then fail "false accepted"; fi

# The hint survives the later stages (mark-build-first, split-matrix).
hinted="$(jq -c '[{category:"packages",system:"x",name:"a",flake_attr:"a",runs_on:"[\"heavy\"]"}]' <<<null)"
[ "$(BUILD_FIRST='packages.a' bash "$here/mark-build-first.sh" <<<"$hinted" | jq -r '.[0].runs_on')" = '["heavy"]' ] || fail "mark-build-first drops runs_on"
out="$(bash "$here/split-matrix.sh" <<<"$(BUILD_FIRST='packages.a' bash "$here/mark-build-first.sh" <<<"$hinted")")"
[ "$(sed -n 's/^first_matrix_include=//p' <<<"$out" | jq -r '.[0].runs_on')" = '["heavy"]' ] || fail "split drops runs_on (first)"
out="$(bash "$here/split-matrix.sh" <<<"$hinted")"
[ "$(sed -n 's/^build_matrix_include=//p' <<<"$out" | jq -r '.[0].runs_on')" = '["heavy"]' ] || fail "split drops runs_on (build)"

# Two attrs with one out path build once (zeus#7194): `checks` wins over `packages`,
# input order is kept, and distinct paths and images are untouched.
dup_pkg="$(jq -c '. + {attr:"packages.d", name:"d", flake_attr:".#packages.x.d", store_path:"/nix/store/ddd-d"}' <<<"$base")"
dup_chk="$(jq -c '. + {attr:"checks.d", category:"checks", name:"d", flake_attr:".#checks.x.d", store_path:"/nix/store/ddd-d"}' <<<"$base")"
got="$(inc <<<"[$base,$dup_pkg,$dup_chk]" | jq -c 'map(.flake_attr)')"
[ "$got" = '[".#packages.x.a",".#checks.x.d"]' ] || fail "duplicate store_path not collapsed to the check: $got"
img_dup="$(jq -c '. + {is_image:true, cached:true, flake_attr:".#packages.x.img"}' <<<"$base")"
got="$(inc <<<"[$base,$img_dup]" | jq -c 'map(.flake_attr)')"
[ "$got" = '[".#packages.x.a",".#packages.x.img"]' ] || fail "image sharing a store_path was dropped: $got"

# The survivor carries its twins as aliases, and their runner hint; build-first and
# solo patterns naming a dropped twin still find it. Conflicting hints are an error.
got="$(inc <<<"[$dup_pkg,$dup_chk]" | jq -c '.[0] | [.flake_attr, .aliases]')"
[ "$got" = '[".#checks.x.d",["packages.d"]]' ] || fail "survivor lacks aliases: $got"
got="$(inc <<<"[$(jq -c '. + {runner:"heavy"}' <<<"$dup_pkg"),$dup_chk]" | jq -r '.[0].runs_on')"
[ "$got" = '["heavy"]' ] || fail "twin runner hint dropped: $got"
if out="$(inc <<<"[$(jq -c '. + {runner:"heavy"}' <<<"$dup_pkg"),$(jq -c '. + {runner:"light"}' <<<"$dup_chk")]" 2>&1)"; then
  fail "conflicting twin hints accepted: $out"
fi
case $out in
*"cannot be added"*) fail "jq join type error instead of conflict diagnostic: $out" ;;
*".#checks.x.d"*".#packages.x.d"*"different meta.ci.runner"*heavy*light*) ;;
*) fail "conflicting hints error unclear: $out" ;;
esac
if out="$(inc <<<"[$(jq -c '. + {runner:["self-hosted","heavy"]}' <<<"$dup_pkg"),$(jq -c '. + {runner:["self-hosted","light"]}' <<<"$dup_chk")]" 2>&1)"; then
  fail "conflicting list-runner hints accepted: $out"
fi
case $out in
*"cannot be added"*) fail "jq join type error on list hints: $out" ;;
*"different meta.ci.runner"*heavy*light*) ;;
*) fail "list-runner conflicting hints error unclear: $out" ;;
esac
got="$(inc <<<"[$base,$dup_pkg,$dup_chk]" | BUILD_FIRST='packages.d' bash "$here/mark-build-first.sh" 2>/dev/null | jq -c 'map([.flake_attr, .first])')"
[ "$got" = '[[".#checks.x.d",true],[".#packages.x.a",false]]' ] || fail "build-first misses an alias: $got"
got="$(inc <<<"[$base,$dup_pkg,$dup_chk]" | SOLO='packages.d' BATCH_SIZE=32 bash "$here/batch-matrix.sh" | jq -c 'map(.flake_attr)')"
[ "$got" = '[".#checks.x.d",".#packages.x.a"]' ] || fail "solo misses an alias: $got"

echo "ok"
