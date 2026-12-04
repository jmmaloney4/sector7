#!/usr/bin/env bash
# Build one or more flake attributes with nix-fast-build, keep going past a failure,
# and say which ones failed.
#
# env   : FLAKE_ATTR  one attribute, or several separated by whitespace (a batch entry
#                     from batch-matrix.sh), e.g. ".#checks.x86_64-linux.foo"
# stdout: build logs; one `::error title=<attr>::` annotation per failed attribute, so
#         a batch keeps per-check failure attribution in the PR's annotations
# file  : $GITHUB_OUTPUT gains `built=<attrs that succeeded, space-separated>`, for the
#         cache push (it runs even when some failed)
# file  : $GITHUB_STEP_SUMMARY gains a result table when there is more than one attr
# exit  : 0 when every attribute built, 1 otherwise
set -euo pipefail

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

built=()
failed=()
rows=()
i=0
for attr in "${attrs[@]}"; do
  echo "::group::$attr"
  echo "Building via nix-fast-build: $attr"
  start=$SECONDS
  i=$((i + 1))
  if [ -n "${CI_GCROOTS_JOB_DIR:-}" ]; then
    link_args=(--out-link "$CI_GCROOTS_JOB_DIR/result-$i")
  fi
  if nix-fast-build --skip-cached --no-nom -j 1 "${link_args[@]}" --flake "$attr"; then
    built+=("$attr")
    rows+=("| \`$attr\` | ✅ | $((SECONDS - start)) s |")
  else
    failed+=("$attr")
    rows+=("| \`$attr\` | ❌ | $((SECONDS - start)) s |")
  fi
  echo "::endgroup::"
done

for attr in "${failed[@]}"; do
  echo "::error title=${attr}::nix build failed for ${attr} (see its log group above)"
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
