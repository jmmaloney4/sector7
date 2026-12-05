#!/usr/bin/env bash
# Drop the build targets a change leaves as they were at its base (zeus#6708, zeus ADR 386
# tier 1). A target whose out path is the same at the base and here builds the same thing
# the base built, so a PR run does not need to: main's run owns it.
#
# stdin : the detect include array (JSON), uncached targets only.
# env   : BASE_OUTS  path to a JSON object {"<category>.<system>.<name>": <out path or null>} for
#                    the same targets evaluated at the base commit (base-outs.sh).
# stdout: the include array without the unchanged targets, in the same order.
# stderr: one line with the counts.
#
# A target is dropped only when the base has an out path for it and that path is equal.
# Absent, null (missing or failed to evaluate at the base), or different: it is kept. So
# an incomplete base map can only cost builds, never skip a changed target.
set -euo pipefail

matrix=$(cat)
out=$(jq -c --slurpfile base "$BASE_OUTS" '
  ($base[0] // {}) as $b
  | map(select(($b[.category + "." + .system + "." + .name] // null) as $p | $p == null or $p != .store_path))
' <<<"$matrix")
total=$(jq length <<<"$matrix")
kept=$(jq length <<<"$out")
echo "affected filter: kept $kept of $total uncached targets; $((total - kept)) unchanged from the base" >&2
printf '%s\n' "$out"
