#!/usr/bin/env bash
set -euo pipefail

# Detect current Nix system (e.g., aarch64-darwin, x86_64-linux)
system="$(nix eval --impure --raw --expr 'builtins.currentSystem')"
if [[ ! $system =~ ^[A-Za-z0-9_-]+$ ]]; then
  echo "Invalid system string: $system" >&2
  exit 1
fi

# Set probe timeout from input or default
PROBE_TIMEOUT_SECONDS="${PROBE_TIMEOUT_SECONDS:-180}"
EXTRA_SUBSTITUTERS="${INPUT_EXTRA_SUBSTITUTERS:-}"
EXTRA_TRUSTED_PUBLIC_KEYS="${INPUT_EXTRA_TRUSTED_PUBLIC_KEYS:-}"

tmp_all="$(mktemp)"
select_expr="$(<"${GITHUB_ACTION_PATH}/select.nix")"
echo "Running nix-eval-jobs to detect flake outputs..." >&2

extra_substituters_value="https://nix-community.cachix.org"
extra_trusted_public_keys_value="nix-community.cachix.org-1:mB9FSh9qf2dCimDSUo8Zy7bkq5CX+/rkCWyvRCYg3Fs="

append_option_values() {
  local existing_values="$1"
  local extra_values="$2"
  local merged="$existing_values"
  local value=""

  if [ -z "$extra_values" ]; then
    printf '%s\n' "$merged"
    return 0
  fi

  while IFS= read -r value; do
    [ -n "$value" ] || continue
    merged+=" $value"
  done < <(printf '%s\n' "$extra_values" | tr -s '[:space:]' '\n')

  printf '%s\n' "$merged"
}

if [ -n "$EXTRA_SUBSTITUTERS" ]; then
  extra_substituters_value="$(append_option_values "$extra_substituters_value" "$EXTRA_SUBSTITUTERS")"
fi

if [ -n "$EXTRA_TRUSTED_PUBLIC_KEYS" ]; then
  extra_trusted_public_keys_value="$(append_option_values "$extra_trusted_public_keys_value" "$EXTRA_TRUSTED_PUBLIC_KEYS")"
fi

nix_eval_args=(
  --option extra-substituters "$extra_substituters_value"
  --option extra-trusted-public-keys "$extra_trusted_public_keys_value"
)

# --max-memory-size is each eval worker's memory budget. Since nix-eval-jobs
# v2.36 it is a HARD budget enforced DURING an attribute: a worker over it is
# KILLED and its attribute retried alone on a fresh worker (work thrown away;
# an attribute that does not fit even alone is given up on and evaluated again
# later by its own build job). Before v2.36 the check ran only between
# attributes and recycled the worker, so 3072 MiB was a safe recycle point under
# the warm-store runner's 5Gi cgroup limit (garden#1046/#1047). Under the
# kill semantics a budget that is too small is the failure: seven's heavy
# nixos-*-eval checks never fit in 3072 MiB (sector7#589). So the budget and
# the worker count come from the pod's cgroup limit minus a reserve for the
# runner agent and nix (eval-resources.sh); 1 worker x 3072 MiB is the floor
# for a 5Gi pod and for a pod with no readable limit. Callers can pin both with
# the eval-workers and eval-max-memory-mib inputs.
# Run the eval at the lowest CPU/IO priority so it can't starve the GitHub
# runner agent. The agent (Runner.Listener) shares this pod's cgroup with the
# eval; a heavy nix-eval-jobs run (garden: 143 nodes) can peg CPU + disk and
# stall the agent's heartbeats, which GitHub reports as "the self-hosted runner
# lost communication with the server" -- often WITHOUT a clean OOM, because the
# agent loses the scheduler race before the kernel acts (garden#1046). nice +
# ionice keep the normal-priority agent winning CPU/IO so it stays connected.
# Built as a prefix array so it degrades gracefully if either tool is absent.
lowprio=()
command -v nice >/dev/null 2>&1 && lowprio+=(nice -n 19)
command -v ionice >/dev/null 2>&1 && lowprio+=(ionice -c2 -n7)
# Root every derivation detect evaluates for the life of the run (seven#1682, ADR 079
# Decision 4). Build jobs build these .drv paths instead of evaluating the flake again,
# and goyle's timer GC must not collect them between detect and build, or during this
# evaluation (garden#3925). run-gcroots.sh holds the convention, shared with
# sector7#577: host-visible /nix/var/ci-gcroots on a daemon store, and a refusal when
# there is none. The gate job drops the directory (nix.yml).
run_gcroots="$(bash "${GITHUB_ACTION_PATH}/run-gcroots.sh")"
gcroots_args=()
if [ -n "$run_gcroots" ]; then
  gcroots_args=(--gc-roots-dir "$run_gcroots")
  echo "Rooting this run's derivations in $run_gcroots" >&2
fi
# Workers and the per-worker budget come from the pod's cgroup limit unless the caller pinned
# them (eval-workers / eval-max-memory-mib); eval-resources.sh holds the rule and its floor.
read -r eval_workers eval_max_memory < <(bash "${GITHUB_ACTION_PATH}/eval-resources.sh")
echo "nix-eval-jobs: --workers $eval_workers --max-memory-size $eval_max_memory" >&2
"${lowprio[@]}" nix run github:nix-community/nix-eval-jobs/v2.36.0 "${nix_eval_args[@]}" -- --flake . --check-cache-status --meta --workers "$eval_workers" --max-memory-size "$eval_max_memory" "${gcroots_args[@]}" --select "(${select_expr}) \"${system}\"" >"$tmp_all"

# Transform nix-eval-jobs output to matrix format
echo "Processing nix-eval-jobs output..." >&2
all_outputs=$(nix -L run nixpkgs#jq -- -s -c --arg system "$system" -f "${GITHUB_ACTION_PATH}/annotate.jq" "$tmp_all")

echo "All detected outputs: $all_outputs"

# An output nix-eval-jobs could not evaluate stays in the matrix, as its own entry with no
# derivation: its build job evaluates it again and fails if the error is real (sector7#588).
# Say so here, one warning per output.
nix -L run nixpkgs#jq -- -r -f "${GITHUB_ACTION_PATH}/unevaluated-warnings.jq" <<<"$all_outputs"

# Build include array from only uncached, buildable outputs OR container images (which must be pushed regardless of cache)
include_array=$(nix -L run nixpkgs#jq -- -c -f "${GITHUB_ACTION_PATH}/include.jq" <<<"$all_outputs")

# Caller-specified first stage: mark these targets (see mark-build-first.sh).
# jq is not on the runner's PATH, so run it under `nix shell` like the other steps.
if [ -n "${INPUT_BUILD_FIRST//[[:space:]]/}" ]; then
  include_array=$(BUILD_FIRST="$INPUT_BUILD_FIRST" nix -L shell nixpkgs#jq -c bash "${GITHUB_ACTION_PATH}/mark-build-first.sh" <<<"$include_array")
fi

echo "Computed include (uncached only, build-first marked): $include_array"

# Compute boolean flag indicating whether there is any work to do
has_work=$(nix -L run nixpkgs#jq -- -rc 'if (length > 0) then "true" else "false" end' <<<"$include_array")
echo "Has work: $has_work"

# Expose outputs for downstream jobs
delim="MATRIX_INCLUDE_$(date +%s)"
if [ -n "${GITHUB_OUTPUT:-}" ]; then
  {
    echo "matrix_include<<$delim"
    echo "$include_array"
    echo "$delim"
  } >>"$GITHUB_OUTPUT"
  echo "has_work=$has_work" >>"$GITHUB_OUTPUT"
else
  echo "GITHUB_OUTPUT not set, skipping GitHub Actions output"
fi

# Cleanup temp files
rm -f "$tmp_all"

# Write a human-readable summary to the GitHub Actions run summary
if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  {
    echo "### Detected flake outputs"
    if [ -n "$all_outputs" ] && [ "$all_outputs" != "null" ] && [ "$all_outputs" != "[]" ]; then
      nix -L run nixpkgs#jq -- -rc '
        ["| Category | System | Name | Attr | Store Path | Status |",
         "|---|---|---|---|---|---|"]
        + ( .
            | map("| " + (if .is_image then "container-image" else .category end) + " | " + .system + " | **" + .name + "** | " + .flake_attr + " | `" + .store_path + "` | " + (if .ci_skip then "⏭️  skipped" elif .unevaluated then "⚠️  not evaluated; its job evaluates it" elif .cached then "📦  cached" else "🏗️  build" end) + " |")
          )
        | .[]
      ' <<<"$all_outputs"
    else
      echo "No outputs detected for this system."
    fi
    echo
  } >>"$GITHUB_STEP_SUMMARY"
else
  echo "GITHUB_STEP_SUMMARY not set, skipping summary output"
fi
