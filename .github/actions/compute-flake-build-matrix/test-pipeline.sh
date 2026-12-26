#!/usr/bin/env bash
# End-to-end test of detect's matrix chain, as nix.yml runs it: raw nix-eval-jobs lines
# -> annotate.jq -> include.jq -> mark-build-first.sh -> affected-filter.sh / warm-gate.sh.
# Each consumer is tested alone in its own test-*.sh, on hand-built entries; this one
# feeds them what the stage before them really emits, so a field one stage drops and a
# later stage reads fails here. (include.jq once dropped store_path: the affected filter
# kept every target and the warm gate never fired, while both unit tests passed.)
# Run: nix shell nixpkgs#jq -c bash test-pipeline.sh
# Negative control: INCLUDE_JQ=<a store_path-less include.jq> bash test-pipeline.sh must fail.
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
include_jq=${INCLUDE_JQ:-$here/include.jq}

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

# What nix-eval-jobs --check-cache-status --meta prints, one object per line.
evals=$(
  cat <<'EOF'
{"attr":"packages.seed","drvPath":"/nix/store/d1-seed.drv","outputs":{"out":"/nix/store/aaa-seed"},"cacheStatus":"notBuilt","meta":{}}
{"attr":"checks.same","drvPath":"/nix/store/d2-same.drv","outputs":{"out":"/nix/store/bbb-same"},"cacheStatus":"notBuilt","meta":{}}
{"attr":"checks.changed","drvPath":"/nix/store/d3-changed.drv","outputs":{"out":"/nix/store/ccc-changed"},"cacheStatus":"notBuilt","meta":{}}
{"attr":"checks.cached","drvPath":"/nix/store/d4-cached.drv","outputs":{"out":"/nix/store/ddd-cached"},"cacheStatus":"cached","meta":{}}
EOF
)

# detect: the same programs, in the same order, as main.sh.
stage_err=$(mktemp)
matrix=$(jq -s -c --arg system x86_64-linux -f "$here/annotate.jq" <<<"$evals" |
  jq -c -f "$include_jq" |
  BUILD_FIRST=packages.seed bash "$here/mark-build-first.sh" 2>"$stage_err") ||
  fail "detect chain failed: $(cat "$stage_err")"
[ "$(jq -r 'map(.name) | sort | join(",")' <<<"$matrix")" = "changed,same,seed" ] ||
  fail "detect must keep exactly the uncached targets (got $(jq -c 'map(.name)' <<<"$matrix"))"

# affected filter: the base built `same` and `seed` at the same out paths.
base=$(mktemp)
trap 'rm -f "$base" "$stage_err"' EXIT
printf '%s' '{"checks.x86_64-linux.same":"/nix/store/bbb-same","checks.x86_64-linux.changed":"/nix/store/zzz-changed","packages.x86_64-linux.seed":"/nix/store/aaa-seed"}' >"$base"
counts=$(BASE_OUTS=$base bash "$here/affected-filter.sh" <<<"$matrix" 2>&1 >/dev/null)
kept=$(BASE_OUTS=$base bash "$here/affected-filter.sh" <<<"$matrix" 2>/dev/null)
[ "$(jq -r 'map(.name) | join(",")' <<<"$kept")" = "changed" ] ||
  fail "the filter must drop targets unchanged from the base (got $(jq -c 'map(.name)' <<<"$kept"); $counts)"
grep -Fq "kept 1 of 3 uncached targets; 2 unchanged from the base" <<<"$counts" || fail "counts line: $counts"

# warm gate, on the detect matrix: the base is warming this run's seed right now.
export WARM_NOW=1796385600
rc=0
out=$(WARM_GATE=packages.seed \
  WARM_STATUS='{"state":"pending","description":"warming /nix/store/aaa-seed","target_url":"https://run/1","updated_at":"2026-12-04T11:30:00Z"}' \
  bash "$here/warm-gate.sh" <<<"$matrix" 2>&1) || rc=$?
[ "$rc" = 1 ] || fail "the warm gate must fail fast on the seed its base is warming (rc=$rc): $out"

# The field both consumers key on (checked last, so the behavior above reports first).
[ "$(jq -r 'map(.store_path) | all(type == "string" and startswith("/nix/store/"))' <<<"$matrix")" = true ] ||
  fail "every include entry must carry its out path as store_path (got $(jq -c 'map(.store_path)' <<<"$matrix"))"

# lever 2 (seven#1682): build jobs build detect's derivations, so the .drv rides the
# matrix. A stage that drops it silently sends every build job back to evaluating.
[ "$(jq -r 'map(.drv_path) | all(type == "string" and startswith("/nix/store/") and endswith(".drv"))' <<<"$matrix")" = true ] ||
  fail "every include entry must carry its derivation as drv_path (got $(jq -c 'map(.drv_path)' <<<"$matrix"))"
[ "$(jq -r '.[] | select(.name == "changed") | .drv_path' <<<"$matrix")" = "/nix/store/d3-changed.drv" ] ||
  fail "drv_path must be the entry's own derivation"
kept_drv=$(BASE_OUTS=$base bash "$here/affected-filter.sh" <<<"$matrix" 2>/dev/null)
[ "$(jq -r '.[0].drv_path' <<<"$kept_drv")" = "/nix/store/d3-changed.drv" ] ||
  fail "the affected filter must not drop drv_path"
# An evaluation without a drvPath (an old nix-eval-jobs) yields no drv_path key, not null.
none=$(jq -s -c --arg system x86_64-linux -f "$here/annotate.jq" <<<'{"attr":"checks.a","outputs":{"out":"/nix/store/q-a"},"cacheStatus":"notBuilt","meta":{}}' |
  jq -c -f "$include_jq")
[ "$(jq -r '.[0] | has("drv_path")' <<<"$none")" = false ] || fail "no drvPath must leave drv_path absent: $none"

# sector7#588: an output detect could not evaluate (nix-eval-jobs prints {attr, error}: no
# drvPath, no outputs, no cacheStatus) must neither merge with other failed outputs nor
# vanish. include.jq keeps one job per store_path, and "unknown" was every failed
# output's store_path, so N failed outputs became one job for the first and the rest rode
# along as aliases, never built (seven: nixos-deploy-eval and nixos-rke2-eval, green
# without them for two days).
failed_evals=$(
  cat <<'EOF'
{"attr":"checks.bad-a","error":"evaluation exceeded the memory budget of 3072 MiB (workers * max-memory-size) even when run alone: checks.bad-a"}
{"attr":"checks.bad-b","error":"error: r640-eval failed: goyle"}
{"attr":"checks.bad-c","error":"killed"}
{"attr":"packages.bad-d","error":"killed"}
{"attr":"checks.twin-1","drvPath":"/nix/store/t-twin.drv","outputs":{"out":"/nix/store/ttt-twin"},"cacheStatus":"notBuilt","meta":{}}
{"attr":"checks.twin-2","drvPath":"/nix/store/t-twin.drv","outputs":{"out":"/nix/store/ttt-twin"},"cacheStatus":"notBuilt","meta":{}}
{"attr":"checks.fine","drvPath":"/nix/store/f-fine.drv","outputs":{"out":"/nix/store/fff-fine"},"cacheStatus":"notBuilt","meta":{}}
EOF
)
annotated=$(jq -s -c --arg system x86_64-linux -f "$here/annotate.jq" <<<"$failed_evals")
fmatrix=$(jq -c -f "$include_jq" <<<"$annotated")
# Four failed outputs give four build entries; the twin pair still dedupes to one; fine stays.
[ "$(jq -r 'map(.name) | sort | join(",")' <<<"$fmatrix")" = "bad-a,bad-b,bad-c,bad-d,fine,twin-1" ] ||
  fail "four failed outputs, one twin pair and one fine output must give six entries (got $(jq -c 'map(.name)' <<<"$fmatrix"))"
[ "$(jq -r '[.[] | select(.aliases != null)] | map(.name) | join(",")' <<<"$fmatrix")" = "twin-1" ] ||
  fail "only the real twins may carry aliases (got $(jq -c 'map({name, aliases})' <<<"$fmatrix"))"
[ "$(jq -r '[.[] | select(.name | startswith("bad-"))] | map(.store_path) | unique | length' <<<"$fmatrix")" = 4 ] ||
  fail "each failed output needs its own store_path"
# They carry no derivation, so their build jobs evaluate (nix-fast-build, 4096 MiB cap).
[ "$(jq -r '[.[] | select(.name | startswith("bad-")) | has("drv_path")] | any' <<<"$fmatrix")" = false ] ||
  fail "a failed output has no drv_path"
# A failed output never counts as cached, even if a stray cacheStatus rides along.
errcached=$(jq -s -c --arg system x86_64-linux -f "$here/annotate.jq" <<<'{"attr":"checks.weird","error":"boom","cacheStatus":"cached"}' | jq -c -f "$include_jq")
[ "$(jq -r 'map(.name) | join(",")' <<<"$errcached")" = "weird" ] || fail "an output that errors must never be dropped as cached (got $errcached)"
# Through batching, none is lost: every one is built.
batched=$(BATCH_SIZE=2 bash "$here/batch-matrix.sh" <<<"$fmatrix")
[ "$(jq -r '[.[].flake_attr | split(" ")[]] | map(select(contains("bad-"))) | length' <<<"$batched")" = 4 ] ||
  fail "batching must keep all four failed outputs (got $(jq -c . <<<"$batched"))"
# The affected filter keeps them whether the base has the output (null: it failed there
# too) or lacks it entirely.
fbase=$(mktemp)
printf '%s' '{"checks.x86_64-linux.bad-a":null,"checks.x86_64-linux.bad-b":null}' >"$fbase"
fkept=$(BASE_OUTS=$fbase bash "$here/affected-filter.sh" <<<"$fmatrix" 2>/dev/null)
[ "$(jq -r '[.[] | select(.name | startswith("bad-"))] | length' <<<"$fkept")" = 4 ] ||
  fail "the affected filter must keep failed outputs, also when the base failed too (got $(jq -c 'map(.name)' <<<"$fkept"))"
rm -f "$fbase"
# An error at the parent attribute (a perSystem throw) must name a real attribute, not "..system.".
parent=$(jq -s -c --arg system x86_64-linux -f "$here/annotate.jq" <<<'{"attr":"checks","error":"boom"}' | jq -c -f "$include_jq")
[ "$(jq -r '.[0].flake_attr' <<<"$parent")" = ".#checks.x86_64-linux" ] || fail "a parent-attr error needs a well-formed flake_attr (got $parent)"
# detect says so: one warning per failed output, naming it and why, on one line.
warns=$(jq -r -f "$here/unevaluated-warnings.jq" <<<"$annotated")
[ "$(grep -c '^::warning ' <<<"$warns")" = 4 ] || fail "one warning per failed output (got: $warns)"
grep -Fq 'checks.bad-a' <<<"$warns" && grep -Fq 'memory budget' <<<"$warns" || fail "the warning names the output and the reason: $warns"
[ "$(wc -l <<<"$warns")" = 4 ] || fail "each warning is a single line (got: $warns)"

# leave-main-only, in its chain position (after the affected filter, before the warm gate):
# a meta.ci.gate = "main" target must ride annotate -> include -> filter, and only when asked.
gated=$(jq -s -c --arg system x86_64-linux -f "$here/annotate.jq" <<<'{"attr":"checks.gated","drvPath":"/nix/store/g.drv","outputs":{"out":"/nix/store/ggg-gated"},"cacheStatus":"notBuilt","meta":{"ci":{"gate":"main"}}}
{"attr":"checks.plain","drvPath":"/nix/store/p.drv","outputs":{"out":"/nix/store/ppp-plain"},"cacheStatus":"notBuilt","meta":{}}' |
  jq -c -f "$include_jq")
[ "$(LEAVE_MAIN_ONLY=true bash "$here/main-only-filter.sh" <<<"$gated" 2>/dev/null | jq -r 'map(.name) | join(",")')" = "plain" ] ||
  fail "leave-main-only must drop the gated target through the real chain"
[ "$(LEAVE_MAIN_ONLY=false bash "$here/main-only-filter.sh" <<<"$gated" 2>/dev/null | jq -r 'map(.name) | sort | join(",")')" = "gated,plain" ] ||
  fail "without leave-main-only the gated target must stay"

echo "pipeline: all tests passed"
