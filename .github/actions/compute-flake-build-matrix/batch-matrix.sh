#!/usr/bin/env bash
# Pack the small targets of a build matrix into a few batch entries, so each one
# no longer pays for its own runner, checkout, Nix setup and evaluation.
#
# stdin : matrix include JSON array from main.sh / mark-build-first.sh
# env   : BATCH_SIZE  targets per batch entry. 0 or unset: off, the array is passed
#                     through untouched.
#         SOLO        newline-delimited shell globs, matched against
#                     "<category>.<name>" like build-first's. A match keeps its own
#                     job: name the long builds here (a batch runs its targets one
#                     after another, so one slow target delays the rest).
# stdout: the same array, except that the batchable entries are replaced by batch
#         entries {category: "batch", system, name: "small-<i>-of-<n>",
#         flake_attr: "<attr> <attr> ...", targets: <count>} plus, when any target has
#         one, drv_path: "<drv> <drv> ..." in the same order ("-" for none).
#
# Batchable: not an image, not build-first, no `runs_on` hint (it names its own
# runner), no SOLO match. Everything else passes through as is, in order, ahead of
# the batches. Batches are filled in name order, so the same set of targets always
# packs the same way. Nothing is dropped or duplicated: the targets of all batch
# entries plus the pass-through entries are exactly the input.
#
# Measured (zeus run 47043651918, 2026-12-03): 186 of 205 build jobs ran under five
# minutes, 252 runner-minutes, of which about 66 s each was fixed cost (checkout,
# nix-setup, fetching nix-fast-build, evaluation, cache push), before runner start
# and Kueue admission. A batch pays that once.
set -euo pipefail

matrix="$(cat)"
size="${BATCH_SIZE:-0}"
if ! [[ $size =~ ^[0-9]+$ ]]; then
  echo "batch-matrix: BATCH_SIZE must be a non-negative integer, got '$size'" >&2
  exit 1
fi
if [ "$size" -eq 0 ] || [ "$(jq 'length' <<<"$matrix")" -eq 0 ]; then
  printf '%s\n' "$matrix"
  exit 0
fi

patterns=()
while IFS= read -r line; do
  line="${line//$'\r'/}"
  line="${line#"${line%%[![:space:]]*}"}"
  line="${line%"${line##*[![:space:]]}"}"
  [ -n "$line" ] && patterns+=("$line")
done <<<"${SOLO:-}"

# One flag per entry: 1 when it may go into a batch.
flags=()
# keys: "<category>.<name>" plus include.jq's `aliases` (twins sharing the out path).
while IFS=$'\t' read -r keys fixed; do
  ok=1
  [ "$fixed" = true ] && ok=0
  for p in "${patterns[@]}"; do
    read -r -a karr <<<"$keys"
    for key in "${karr[@]}"; do
      # shellcheck disable=SC2053 # unquoted on purpose: the pattern is a glob
      if [[ $key == $p ]]; then
        ok=0
        break 2
      fi
    done
  done
  flags+=("$ok")
done < <(jq -r '.[] | [(["\(.category).\(.name)"] + (.aliases // []) | join(" ")), ((.is_image == true) or (.first == true) or (.runs_on != null)) | tostring] | @tsv' <<<"$matrix")

flags_json="$(printf '%s\n' "${flags[@]}" | jq -s -c .)"
jq -c --argjson flags "$flags_json" --argjson size "$size" '
  [., $flags] | transpose as $pairs
  | ($pairs | map(select(.[1] == 0) | .[0])) as $keep
  | ($pairs | map(select(.[1] == 1) | .[0]) | sort_by(.category, .name)) as $small
  | (($small | length) + $size - 1) / $size | floor as $n
  | $keep + [range($n) as $i
      | $small[$i * $size:($i + 1) * $size] as $chunk
      | {category: "batch",
         system: $chunk[0].system,
         name: "small-\($i + 1)-of-\($n)",
         flake_attr: ($chunk | map(.flake_attr) | join(" ")),
         targets: ($chunk | length)}
        # drv_path pairs with flake_attr by position, "-" for a target without one;
        # absent when none has one, so an old matrix keeps its shape (seven#1682).
        + (if ($chunk | any(.drv_path != null))
           then {drv_path: ($chunk | map(.drv_path // "-") | join(" "))}
           else {} end)]
' <<<"$matrix"
