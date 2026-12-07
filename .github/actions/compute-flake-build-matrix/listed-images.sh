#!/usr/bin/env bash
# Read the caller's image lists into the matrix of content-tagged images nix.yml publishes.
#
# env   : IMAGE_LISTS  newline-delimited paths, relative to the caller's checkout, of
#                      files naming images: one `images.<name>` attribute name per line,
#                      `#` comments and blank lines ignored. Empty or unset: no images.
#         IMAGES_ONLY  `true` when the run builds nothing else (nix.yml images-only): then
#                      an empty list is refused, since the run would pass having done nothing.
# stdout: one `listed_images=<JSON array>` line for $GITHUB_OUTPUT, sorted by name:
#         [{name, flake_attr: ".#images.<name>"}]
# exit  : 1, naming the file, when a list is missing, a name is not a plain attribute
#         name, a name is listed twice (in one file or across files), or there are more
#         than GitHub's 256 matrix configurations, or IMAGES_ONLY is true and nothing
#         is listed. A list error must not shrink to
#         "publish fewer images": a deploy resolving a missing image fails much later.
set -euo pipefail

readonly MATRIX_LIMIT=256

names=()
declare -A seen=()
while IFS= read -r list; do
  list="${list//$'\r'/}"
  list="${list#"${list%%[![:space:]]*}"}"
  list="${list%"${list##*[![:space:]]}"}"
  [ -n "$list" ] || continue
  if [ ! -f "$list" ]; then
    echo "listed-images: image list $list does not exist" >&2
    exit 1
  fi
  while IFS= read -r raw || [ -n "$raw" ]; do
    name="${raw%%#*}"
    name="${name//$'\r'/}"
    name="${name#"${name%%[![:space:]]*}"}"
    name="${name%"${name##*[![:space:]]}"}"
    [ -n "$name" ] || continue
    if ! [[ $name =~ ^[A-Za-z0-9_-]+$ ]]; then
      echo "listed-images: $list: '$name' is not an images.<name> attribute name" >&2
      exit 1
    fi
    if [ -n "${seen[$name]:-}" ]; then
      echo "listed-images: $list: $name is already listed in ${seen[$name]}" >&2
      exit 1
    fi
    seen[$name]="$list"
    names+=("$name")
  done <"$list"
done <<<"${IMAGE_LISTS:-}"

if [ "${#names[@]}" -gt "$MATRIX_LIMIT" ]; then
  echo "listed-images: ${#names[@]} images listed, over GitHub's matrix limit of $MATRIX_LIMIT" >&2
  exit 1
fi

if [ "${#names[@]}" -eq 0 ]; then
  if [ "${IMAGES_ONLY:-false}" = true ]; then
    echo "listed-images: images-only is set but no image is listed (image-lists: '${IMAGE_LISTS:-}'), so the run would publish nothing and pass" >&2
    exit 1
  fi
  echo 'listed_images=[]'
  exit 0
fi

printf 'listed_images=%s\n' "$(
  printf '%s\n' "${names[@]}" | jq -R -s -c '
    split("\n") | map(select(. != "")) | sort
    | map({name: ., flake_attr: (".#images." + .)})'
)"
