#!/usr/bin/env bash
# Decide whether a PR run may build a target that its base branch warms into the binary
# cache (zeus#6731). `nix-warm.yml` on the base commit posts a commit status, `context`
# WARM_CONTEXT, whose description is `warming <out path>` (pending) or `warmed <out path>`
# (success/failure), before and after it builds and pushes the target.
#
# stdin : the detect include array (JSON), uncached targets only.
# env   : WARM_GATE    "<category>.<name>" of the warmed target (e.g. packages.rust-test-deps)
#         WARM_STATUS  the base commit's newest status for that context, as the REST
#                      object ({state, description, target_url, updated_at}), or empty.
#         WARM_MAX_PENDING_MINUTES  a pending status older than this is stale (its warm
#                      run died without clearing it, e.g. a lost runner): warn and build.
#                      Default 180, longer than a cold seed build.
#         WARM_NOW     epoch seconds for "now" (tests); default the clock.
# exit  : 0 to let the run go on (and build the target if it is uncached);
#         1 when the PR would rebuild exactly what its base is warming right now.
#
# The out path's store hash is the key, not a list of input files: a PR that changes the target gets a
# different out path and builds it, as it must; only a PR sharing the base's target waits.
set -euo pipefail

matrix=$(cat)
mine=$(jq -r --arg g "$WARM_GATE" \
  'map(select((.category + "." + .name) == $g)) | (.[0].store_path // "")' <<<"$matrix")

if [ -z "$mine" ]; then
  echo "warm gate: $WARM_GATE is cached or not in this flake; nothing to decide"
  exit 0
fi
if [ -z "${WARM_STATUS:-}" ] || [ "$WARM_STATUS" = "null" ]; then
  echo "warm gate: the base has no warm status; this run builds $WARM_GATE"
  exit 0
fi

state=$(jq -r '.state // ""' <<<"$WARM_STATUS")
base_path=$(jq -r '(.description // "") | split(" ") | .[1] // ""' <<<"$WARM_STATUS")
url=$(jq -r '.target_url // ""' <<<"$WARM_STATUS")
updated=$(jq -r '(.updated_at // "") | if . == "" then 0 else fromdateiso8601 end' <<<"$WARM_STATUS")
age_min=$(((${WARM_NOW:-$(date +%s)} - updated) / 60))

# Compare store hashes, not whole paths: GitHub caps a status description at 140 chars,
# so post-status.sh may cut a long path short, but "warming /nix/store/<hash>" always fits.
store_hash() { basename "$1" | cut -d- -f1; }
if [ -z "$base_path" ] || [ "$(store_hash "$base_path")" != "$(store_hash "$mine")" ]; then
  echo "warm gate: this PR changes $WARM_GATE (base warms ${base_path:-nothing}); building it here"
  exit 0
fi
case "$state" in
pending)
  if [ "$age_min" -gt "${WARM_MAX_PENDING_MINUTES:-180}" ]; then
    echo "::warning title=${WARM_GATE} warm stale::The base's warm (${url}) has been pending ${age_min} min, so its run likely died; building ${WARM_GATE} here."
    exit 0
  fi
  echo "::error title=${WARM_GATE} is being warmed::The base commit is building ${WARM_GATE} (${mine}) into the binary cache in ${url}. This run would build the same thing cold; re-run it once that run is green."
  exit 1
  ;;
success)
  echo "::warning title=${WARM_GATE} evicted::The base warmed ${mine} (${url}) but it is not in the cache now; building it here."
  ;;
*)
  echo "::warning title=${WARM_GATE} warm ${state}::The base's warm run ended ${state} (${url}); building ${WARM_GATE} here."
  ;;
esac
