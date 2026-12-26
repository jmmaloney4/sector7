#!/usr/bin/env bash
# Refuses a nested pin of sector7 inside sector7 that is stale (sector7#602).
#
# A reusable workflow here calls others (`uses: .../workflows/<w>.yml@<sha>`) and
# actions (`uses: .../actions/<a>@<sha>`) by commit. A called workflow checks out
# sector7 at ITS OWN commit, so a pin older than a change to what it runs keeps the
# old behavior in every job it starts: seven's image jobs stayed off the
# installer-root step for a day because push-nix-image.yml was pinned before #601.
#
# The rule: a nested pin must be a commit on this history whose closure is unchanged
# since, up to and including the commit before the one under test. The closure of
#   - a workflow pin is that workflow file plus .github/actions
#   - an action pin  is that action's directory.
# The commit under test may itself change the closure (a pin cannot name the commit
# that contains it), so the comparison ends at its first parent; the next commit on
# main then has to carry the bump. Needs the full history (fetch-depth: 0).
#
# Usage: check-nested-pins.sh [repo-dir] (default: the current directory)
# Each refusal names its file and line.
set -euo pipefail

repo="${1:-.}"
cd "${repo}"

git rev-parse --git-dir >/dev/null 2>&1 || {
  echo "check-nested-pins: ${repo} is not a git checkout" >&2
  exit 2
}
if [ "$(git rev-parse --is-shallow-repository)" = true ]; then
  echo "check-nested-pins: shallow checkout; run it with fetch-depth: 0" >&2
  exit 2
fi

# The commit the closures are compared against: the first parent of HEAD (the base
# of a pull request's merge commit, the previous commit on main), or HEAD itself for
# a root commit.
base="$(git rev-parse -q --verify 'HEAD^1' || git rev-parse HEAD)"

status=0
checked=0
# file:line:kind:name:sha for every nested pin of this repository, comments excluded.
pins="$(
  grep -rnE '^[[:space:]]*(-[[:space:]]+)?uses:[[:space:]]*["'"'"']?jmmaloney4/sector7/\.github/(workflows|actions)/[A-Za-z0-9._-]+(\.yml)?@' \
    .github/workflows .github/actions 2>/dev/null |
    grep -vE '^[^:]+:[0-9]+:[[:space:]]*#' |
    sed -E 's#^([^:]+):([0-9]+):.*jmmaloney4/sector7/\.github/(workflows|actions)/([A-Za-z0-9._-]+)(\.yml)?@([^[:space:]"'"'"']*).*#\1:\2:\3:\4:\6#' |
    LC_ALL=C sort -u
)" || true

while IFS=: read -r file line kind name sha; do
  [ -n "${file}" ] || continue
  # A test fixture writes made-up shas on purpose; the check is not about those.
  case "${file}" in */test-*.sh) continue ;; esac
  # `@main` is the floating reference AGENTS.md prescribes for a composite action's
  # own nested actions and for the dogfood callers: it follows the branch, so it
  # cannot be stale. Any other non-SHA ref (a tag, another branch) is refused below.
  [ "${sha}" = main ] && continue
  checked=$((checked + 1))
  if ! [[ ${sha} =~ ^[0-9a-f]{40}$ ]]; then
    printf '%s:%d: nested pin %s/%s is not a full commit SHA (%s)\n' "${file}" "${line}" "${kind}" "${name}" "${sha}" >&2
    status=1
    continue
  fi
  if ! git cat-file -e "${sha}^{commit}" 2>/dev/null || ! git merge-base --is-ancestor "${sha}" "${base}" 2>/dev/null; then
    printf '%s:%d: nested pin %s/%s@%s is not a commit on this history before %s\n' "${file}" "${line}" "${kind}" "${name}" "${sha:0:8}" "${base:0:8}" >&2
    status=1
    continue
  fi
  if [ "${kind}" = workflows ]; then
    paths=(".github/workflows/${name%.yml}.yml" ".github/actions")
  else
    paths=(".github/actions/${name}")
  fi
  if ! git diff --quiet "${sha}" "${base}" -- "${paths[@]}"; then
    changed="$(git diff --name-only "${sha}" "${base}" -- "${paths[@]}" | head -3 | tr '\n' ' ')"
    printf '%s:%d: nested pin %s/%s@%s is stale: %s changed since it (e.g. %s). Bump every nested pin to a commit at or after %s.\n' \
      "${file}" "${line}" "${kind}" "${name}" "${sha:0:8}" "${paths[*]}" "${changed}" "$(git log -1 --format=%h "${base}" -- "${paths[@]}")" >&2
    status=1
  fi
done <<<"${pins}"

[ "${checked}" -gt 0 ] || {
  echo "check-nested-pins: found no nested sector7 pin to check (did the pattern or the directory change?)" >&2
  exit 2
}
exit "${status}"
