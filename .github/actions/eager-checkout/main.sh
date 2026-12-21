#!/usr/bin/env bash
# Eager checkout: one commit of one repository, with every object it names already
# here, so nothing later in the job can wait on the network for an object.
#
# actions/checkout fetches a sparse checkout with `--filter=blob:none`; `git checkout`
# then fetches the blobs it needs lazily: a second network call with no deadline and
# no retry (cavinsresearch/zeus#7549). Here one depth-1 fetch with no filter brings
# the commit, its trees and all of its blobs, under a deadline, and is retried. When
# the commit cannot be had, or any object of it is missing, the step fails. It never
# leaves a checkout for the next step to run from.
set -euo pipefail

repository="${INPUT_REPOSITORY:?}"
ref="${INPUT_REF:?}"
path="${INPUT_PATH:-.sector7}"
sparse="${INPUT_SPARSE_CHECKOUT:-}"
token="${INPUT_TOKEN:-}"
# The inputs are this step's environment, which every command started below would
# inherit. The token stays in this shell: it is not exported, and it is unset here.
unset INPUT_REPOSITORY INPUT_REF INPUT_PATH INPUT_SPARSE_CHECKOUT INPUT_TOKEN

# The fetch moves about 1 MB and takes seconds. A stalled TLS handshake is what the
# deadline cuts (libcurl otherwise waits 300 s). Three tries, then the job stops.
attempts=3
deadline_seconds=120
backoff_seconds=(5 15)

# The runner reads workflow commands from stdout alone: on stderr an error is text
# in the log, and no annotation.
fail() {
  echo "::error title=eager checkout::$*"
  exit 1
}

fail_checkout() {
  rm -rf -- "${dir}"
  fail "$*"
}

[[ ${repository} =~ ^[[:alnum:]_.-]+/[[:alnum:]_.-]+$ ]] ||
  fail "repository must be owner/repo, not '${repository}'."
# A branch or tag moves under a job that runs for hours, and the checks below
# compare HEAD with it, so only a commit will do.
[[ ${ref} =~ ^[0-9a-f]{40}$ ]] ||
  fail "ref must be a full commit SHA (40 hex characters), not '${ref}'."
# The directory is removed and made again below, so it is a plain path under the
# workspace: one or more segments, none of them `.` or `..`. So the workspace itself,
# its parent and anything outside it cannot be named.
IFS=/ read -r -a segments <<<"${path%/}"
under_workspace=true
for segment in "${segments[@]}"; do
  [[ ${segment} =~ ^[[:alnum:]_.-]+$ && ${segment} != "." && ${segment} != ".." ]] || under_workspace=false
done
[ "${#segments[@]}" -gt 0 ] && [ "${under_workspace}" = true ] ||
  fail "path must be a relative directory path under the workspace, not '${path}'."

server="${GITHUB_SERVER_URL:-https://github.com}"
url="${server}/${repository}"
dir="${GITHUB_WORKSPACE:?}/${path}"

# The copy of this action that is running, and where it lives in the repository it
# checks out. The last check holds the two equal.
action_path="${GITHUB_ACTION_PATH:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
[ -d "${action_path}" ] || fail "the directory of this action, '${action_path}', is not there."
in_repository=.github/actions/eager-checkout

# The token is a variable of this shell, which it leaves once. The fetch process, and
# nothing else this step starts, gets the header derived from it, as an environment
# variable; nothing of it is written under .git. The entry comes after the git config
# the job's environment may already hold, which stays as it is.
auth=()
if [ -n "${token}" ]; then
  basic="$(printf 'x-access-token:%s' "${token}" | base64 | tr -d '\n')"
  n="${GIT_CONFIG_COUNT:-0}"
  auth=(
    "GIT_CONFIG_COUNT=$((n + 1))"
    "GIT_CONFIG_KEY_${n}=http.${server}/.extraheader"
    "GIT_CONFIG_VALUE_${n}=AUTHORIZATION: basic ${basic}"
  )
fi

# Only a directory this action created is replaced: one that is empty or holds a
# git checkout. Anything else at `path` is left alone and named.
if [ -e "${dir}" ]; then
  { [ -d "${dir}" ] && { [ -d "${dir}/.git" ] || [ -z "$(ls -A "${dir}")" ]; }; } ||
    fail "${path} exists and is not a git checkout; this action replaces only a checkout, so nothing was touched."
  rm -rf -- "${dir}"
fi

# An attempt runs in a command substitution that a `||` list holds (below), where bash
# ignores `set -e`: so each command here hands off to the next, and the first to fail
# ends the attempt with its status.
# No `--filter`: the pack that comes back is everything the commit names.
fetch_pin() {
  rm -rf -- "${dir}" &&
    mkdir -p -- "${dir}" &&
    git -c init.defaultBranch=main init -q "${dir}" &&
    git -C "${dir}" remote add origin "${url}" &&
    env "${auth[@]}" timeout --kill-after=10s "${deadline_seconds}s" \
      git -C "${dir}" fetch --no-tags --no-recurse-submodules --depth=1 origin "${ref}"
}

succeeded=false
for ((attempt = 1; attempt <= attempts; attempt++)); do
  status=0
  # What git prints goes to the log, whichever way the attempt went.
  output="$(fetch_pin 2>&1)" || status=$?
  [ -z "${output}" ] || printf '%s\n' "${output}" >&2
  if [ "${status}" = 0 ]; then
    succeeded=true
    break
  fi
  case "${status}" in
  124) reason="it did not finish within ${deadline_seconds} s" ;;
  137) reason="it was still running ${deadline_seconds} s after being told to stop" ;;
  *) reason="a command exited with status ${status}" ;;
  esac
  if ((attempt < attempts)); then
    echo "::warning title=eager checkout::attempt ${attempt} of ${attempts} to fetch ${ref} from ${repository} failed (${reason}); trying again"
    sleep "${backoff_seconds[attempt - 1]}"
  fi
done
if [ "${succeeded}" != true ]; then
  fail_checkout "could not fetch ${ref} from ${repository} in ${attempts} attempts; the last failed because ${reason}. Nothing is checked out at ${path}, so no action from this commit can run."
fi

# The same sparse layout actions/checkout's non-cone mode leaves: only these
# paths land on disk, while every object stays in the pack.
if [ -n "${sparse}" ]; then
  {
    git -C "${dir}" config core.sparseCheckout true &&
      mkdir -p -- "${dir}/.git/info" &&
      sed '/^$/d' >"${dir}/.git/info/sparse-checkout" <<<"${sparse}"
  } || fail_checkout "the sparse-checkout patterns could not be written at ${path}."
fi

# Four checks, each a way the job could otherwise run from the wrong thing, or wait on
# the network.

# A partial clone fetches a missing object when something reads it, and that is the
# wait this action exists to remove. The fetch above brings no filter, so this holds it
# to that, before the checkout, which is the first command that would wait. Without the
# setting a missing object is a git error instead.
partial="$(git -C "${dir}" config --local --name-only \
  --get-regexp '^(extensions\.partialclone|remote\..*\.(promisor|partialclonefilter))$' || true)"
[ -z "${partial}" ] ||
  fail_checkout "the fetch of ${ref} from ${repository} made a partial clone (${partial//$'\n'/ }): its checkout, or a later command, could wait on the network for an object."

git -C "${dir}" -c advice.detachedHead=false checkout -q --force --detach "${ref}" ||
  fail_checkout "git could not check out ${ref} at ${path}."

head="$(git -C "${dir}" rev-parse HEAD)" || fail_checkout "git could not read HEAD at ${path}."
[ "${head}" = "${ref}" ] ||
  fail_checkout "${path} is at ${head}, not the requested ${ref} of ${repository}."

# `--missing=print` lists a missing object and never fetches it, so this walks
# every tree and blob of the commit, the ones left off disk included.
objects="$(git -C "${dir}" rev-list --objects --no-object-names --missing=print HEAD)" ||
  fail_checkout "git could not walk the objects of ${ref} at ${path}."
missing="$(printf '%s\n' "${objects}" | grep -c '^[?]' || true)"
[ "${missing}" = 0 ] ||
  fail_checkout "${missing} object(s) of ${ref} from ${repository} are missing, so the checkout at ${path} was removed."

# A `uses:` names no expression, and this action has to exist before the checkout
# that would bring it, so the workflows pin an earlier commit of it. The copy that
# is running and the commit's own are held equal, file for file: otherwise the job
# runs two commits' actions at once, and a change to the action reaches main without
# ever having run in a job. Both lists are "<blob> <path>", read from the commit and
# from the running copy, so neither the sparse patterns nor file modes come into it.
running="$(
  cd "${action_path}" || exit 1
  while IFS= read -r file; do
    printf '%s %s\n' "$(git hash-object --no-filters "${file}")" "${file}"
  done < <(find . -type f | sed 's|^\./||' | LC_ALL=C sort) | LC_ALL=C sort
)"
tree="$(git -C "${dir}" ls-tree -r HEAD -- "${in_repository}")" ||
  fail_checkout "git could not list ${in_repository} in ${ref} at ${path}."
shipped="$(
  paste -d' ' \
    <(cut -f1 <<<"${tree}" | cut -d' ' -f3) \
    <(cut -f2 <<<"${tree}" | sed "s|^${in_repository}/||") | LC_ALL=C sort
)"
[ -n "${running}" ] && [ "${running}" = "${shipped}" ] ||
  fail_checkout "the workflows pin a commit of this action whose files are not the ones in ${ref} of ${repository} at ${in_repository}. The checkout at ${path} was removed: commit the action's change first, then pin that commit in the workflows."

echo "checked out ${ref} of ${repository} at ${path} (attempt ${attempt} of ${attempts})"
