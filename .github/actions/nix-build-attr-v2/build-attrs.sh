#!/usr/bin/env bash
# Build one or more flake attributes (from detect's derivations when it has them, else
# with nix-fast-build), keep going past a failure,
# and say which ones failed.
#
# env   : FLAKE_ATTR  one attribute, or several separated by whitespace (a batch entry
#                     from batch-matrix.sh), e.g. ".#checks.x86_64-linux.foo"
#         BUILD_ATTR_TIMEOUT  per-attribute time limit in a batch, <integer>[s|m|h]
#                     (default 90m). A batch builds in sequence, so without it one hung
#                     target holds the rest of the batch until the job timeout. A target
#                     over the limit is killed and counts as that target's failure; the
#                     batch moves on. A lone attribute has no per-attribute limit: the
#                     job's timeout-minutes bounds it, and solo/build-first jobs are
#                     where the long builds go.
#         DRV_PATHS   optional, whitespace-separated, one per attribute in order ("-" for
#                     none): the derivations detect already evaluated (seven#1682, ADR 079
#                     Decision 4). An attribute whose derivation is valid in this store is
#                     built with `nix build '<drv>^*'`, which evaluates nothing; any other
#                     attribute (no drv, or one this store lacks, as on a cold runner) goes
#                     through nix-fast-build, which does. A count that differs from the
#                     attributes is an error: pairing by position must never slip.
# stdout: build logs; one `::error title=<attr>::` annotation per failed attribute, so
#         a batch keeps per-check failure attribution in the PR's annotations; a
#         timed-out attribute's annotation says it timed out and after how long
# file  : $GITHUB_OUTPUT gains `built=<installables that succeeded, space-separated>`, for
#         the cache push (it runs even when some failed): the attribute, or `<drv>^*`
#         for one built from detect's derivation
# file  : $GITHUB_STEP_SUMMARY gains a result table when there is more than one attr
# exit  : 0 when every attribute built, 1 otherwise
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# The eval budget of the nix-fast-build fallback: one worker with the pod to itself. An output
# detect could not evaluate lands here (sector7#588), and at detect's own per-worker cap it
# would only be killed again, so the fallback gets everything detect's formula leaves usable
# for ONE worker (eval-resources.sh: the cgroup limit less a reserve), never less than 4096.
# EVAL_RESOURCES_SH is for the test, whose copy of this directory has no sibling action.
read -r _ fallback_eval_mib < <(INPUT_EVAL_WORKERS=1 INPUT_EVAL_MAX_MEMORY_MIB='' bash "${EVAL_RESOURCES_SH:-$here/../compute-flake-build-matrix/eval-resources.sh}")
[ "$fallback_eval_mib" -ge 4096 ] || fallback_eval_mib=4096

# -d '': split on any whitespace, newlines included (read stops at NUL, which never comes).
read -r -d '' -a attrs <<<"${FLAKE_ATTR:-}" || true
if [ "${#attrs[@]}" -eq 0 ]; then
  echo "build-attrs: FLAKE_ATTR names no attribute" >&2
  exit 1
fi

# zeus#6712: on a warm-store runner nix-build-attr-v2 sets CI_GCROOTS_JOB_DIR, a
# directory the host nix-daemon can see. Put nix-fast-build's temp dir (nix-eval-jobs'
# --gc-roots-dir and its result links) there, and keep each attribute's outputs
# rooted until the push step has read them. The link base is per attribute: for a
# single-derivation ref nix-fast-build's link suffix is empty, so a shared base would
# let each attribute overwrite (and unroot) the previous one's link.
link_args=(--no-link)
if [ -n "${CI_GCROOTS_JOB_DIR:-}" ]; then
  mkdir -p "$CI_GCROOTS_JOB_DIR/tmp"
  export TMPDIR="$CI_GCROOTS_JOB_DIR/tmp"
fi

# Detect's derivations, paired with attrs by position.
read -r -d '' -a drvs <<<"${DRV_PATHS:-}" || true
if [ "${#drvs[@]}" -gt 0 ] && [ "${#drvs[@]}" -ne "${#attrs[@]}" ]; then
  echo "build-attrs: DRV_PATHS has ${#drvs[@]} entries for ${#attrs[@]} attributes" >&2
  exit 1
fi

# nix-fast-build evaluates, and resolving it through `nix shell nixpkgs#nix-fast-build`
# evaluates nixpkgs (about 50 s), so it is resolved once, on the first attribute that
# needs it, and reused. timeout cannot run a shell function, so this sets the command
# array `fb`.
fb=()
fast_build_cmd() {
  [ "${#fb[@]}" -eq 0 ] || return 0
  if command -v nix-fast-build >/dev/null 2>&1; then
    fb=(nix-fast-build)
  else
    local p
    p="$(nix build --no-link --print-out-paths nixpkgs#nix-fast-build | head -n 1)"
    fb=("$p/bin/nix-fast-build")
  fi
}

limit=()
if [ "${#attrs[@]}" -gt 1 ]; then
  per_attr="${BUILD_ATTR_TIMEOUT:-90m}"
  # The limit in seconds, to tell timeout's KILL (137, below) from an OOM kill.
  if ! [[ $per_attr =~ ^([0-9]+)([smh]?)$ ]]; then
    echo "build-attrs: BUILD_ATTR_TIMEOUT=$per_attr is not <integer>[s|m|h]" >&2
    exit 1
  fi
  n=$((10#${BASH_REMATCH[1]}))
  case "${BASH_REMATCH[2]}" in
  m) per_attr_s=$((n * 60)) ;;
  h) per_attr_s=$((n * 3600)) ;;
  *) per_attr_s=$n ;;
  esac
  # timeout reads 0 as "no limit", which would drop the cap without a word.
  if [ "$per_attr_s" -eq 0 ]; then
    echo "build-attrs: BUILD_ATTR_TIMEOUT=$per_attr must be more than 0" >&2
    exit 1
  fi
  # --kill-after: nix-fast-build that ignores TERM must not outlive its limit.
  limit=(timeout --kill-after=2m "$per_attr")
fi

built=()
failed=()
rows=()
i=0
for attr in "${attrs[@]}"; do
  echo "::group::$attr"
  start=$SECONDS
  i=$((i + 1))
  if [ -n "${CI_GCROOTS_JOB_DIR:-}" ]; then
    link_args=(--out-link "$CI_GCROOTS_JOB_DIR/result-$i")
  fi
  drv="${drvs[$((i - 1))]:--}"
  # Only a well-formed store path, valid in this store, is built directly.
  if [ "$drv" != "-" ] && ! [[ $drv =~ ^/nix/store/[0-9a-z]{32}-[A-Za-z0-9+._?=-]+\.drv$ ]]; then
    echo "build-attrs: ignoring a malformed derivation path for $attr; evaluating instead"
    drv=-
  fi
  # sector7#577's rule: on a daemon store the output needs a host-visible root. Without
  # one the old path (which warns) is kept, never an unrooted build of detect's drv.
  if [ "$drv" != "-" ] && [ "${NIX_REMOTE:-}" = daemon ] && [ -z "${CI_GCROOTS_JOB_DIR:-}" ]; then
    echo "build-attrs: NIX_REMOTE=daemon without CI_GCROOTS_JOB_DIR: no host-visible root for $attr's outputs; evaluating instead"
    drv=-
  fi
  if [ "$drv" != "-" ] && ! nix-store --check-validity "$drv" 2>/dev/null; then
    echo "build-attrs: $drv is not valid in this store (a runner that never saw it, or the GC took it); evaluating $attr instead"
    drv=-
  fi
  rc=0
  installable=$attr
  if [ "$drv" != "-" ]; then
    echo "Building via nix build: $attr ($drv)"
    "${limit[@]}" nix build --print-build-logs "${link_args[@]}" "${drv}^*" || rc=$?
    # The GC can take the .drv between the check and the build taking its own root, or a
    # re-run can start after the run's roots were dropped: a drv no longer valid is not
    # a failed build, so evaluate and build as before.
    if [ "$rc" -ne 0 ] && ! nix-store --check-validity "$drv" 2>/dev/null; then
      echo "build-attrs: $drv vanished from the store during the build (GC); evaluating $attr instead"
      drv=-
    else
      installable="${drv}^*"
    fi
  fi
  if [ "$drv" = "-" ]; then
    echo "Building via nix-fast-build: $attr"
    fast_build_cmd
    rc=0
    # One worker for one attribute, with the budget computed above (see there).
    "${limit[@]}" "${fb[@]}" --skip-cached --no-nom -j 1 --eval-workers 1 --eval-max-memory-size "$fallback_eval_mib" "${link_args[@]}" --flake "$attr" || rc=$?
  fi
  took=$((SECONDS - start))
  echo "::endgroup::"
  # Each failure is annotated as soon as its target ends, not after the loop: if
  # the job timeout kills a batch mid-loop, the targets that already failed keep
  # their by-name annotation.
  if [ "$rc" -eq 0 ]; then
    # What the cache push realises: a derivation built here is pushed as that same
    # derivation, so the push does not evaluate the checkout either, which may be a
    # later commit than detect's (zeus#4770).
    built+=("$installable")
    rows+=("| \`$attr\` | ✅ | $took s |")
  elif [ "${#limit[@]}" -gt 0 ] && [ "$took" -ge "$per_attr_s" ] && { [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; }; then
    # 124: timeout sent TERM at the limit. 137: it had to KILL after --kill-after.
    # Either can also be the target's own status (timeout passes it through, and a
    # kernel OOM kill is 137), so both count as a timeout only past the limit.
    failed+=("$attr")
    rows+=("| \`$attr\` | ⏱️ timed out | $took s |")
    echo "::error title=${attr}::nix build timed out for ${attr} after ${per_attr} (BUILD_ATTR_TIMEOUT); the rest of the batch went on"
  else
    failed+=("$attr")
    rows+=("| \`$attr\` | ❌ | $took s |")
    echo "::error title=${attr}::nix build failed for ${attr} (see its log group above)"
  fi
done

if [ -n "${GITHUB_OUTPUT:-}" ]; then
  echo "built=${built[*]}" >>"$GITHUB_OUTPUT"
fi
if [ "${#attrs[@]}" -gt 1 ] && [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  {
    echo "### Batch: ${#built[@]} built, ${#failed[@]} failed"
    echo "| target | result | time |"
    echo "|---|---|---|"
    printf '%s\n' "${rows[@]}"
  } >>"$GITHUB_STEP_SUMMARY"
fi

[ "${#failed[@]}" -eq 0 ]
