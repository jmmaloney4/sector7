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

# The fetch moves about 1 MB and takes seconds. A stalled TLS handshake is what the
# deadline cuts (libcurl otherwise waits 300 s). Three tries, then the job stops.
attempts=3
deadline_seconds=120
backoff_seconds=(5 15)

fail() {
  echo "::error title=eager checkout::$*" >&2
  exit 1
}

fail_checkout() {
  rm -rf -- "${dir}"
  fail "$*"
}

[[ "${repository}" =~ ^[[:alnum:]_.-]+/[[:alnum:]_.-]+$ ]] ||
  fail "repository must be owner/repo, not '${repository}'."
# A branch or tag moves under a job that runs for hours, and the checks below
# compare HEAD with it, so only a commit will do.
[[ "${ref}" =~ ^[0-9a-f]{40}$ ]] ||
  fail "ref must be a full commit SHA (40 hex characters), not '${ref}'."
# The directory is removed and made again below, so it is a plain path under the
# workspace: the workspace itself, its parent and anything outside it are refused.
[[ "${path}" =~ ^[[:alnum:]_.-]+(/[[:alnum:]_.-]+)*/?$ && "${path}" != *..* && "${path}" != "." ]] ||
  fail "path must be a relative directory path under the workspace, not '${path}'."

server="${GITHUB_SERVER_URL:-https://github.com}"
url="${server}/${repository}"
dir="${GITHUB_WORKSPACE:?}/${path}"

# The token reaches the one fetch process and nothing else: it is an environment
# variable of that process, and is written nowhere under .git.
auth=()
if [ -n "${token}" ]; then
  basic="$(printf 'x-access-token:%s' "${token}" | base64 | tr -d '\n')"
  auth=(
    "GIT_CONFIG_COUNT=1"
    "GIT_CONFIG_KEY_0=http.${server}/.extraheader"
    "GIT_CONFIG_VALUE_0=AUTHORIZATION: basic ${basic}"
  )
fi

# Only a directory this action created is replaced: one that is empty or holds a
# git checkout. Anything else at `path` is left alone and named.
if [ -e "${dir}" ]; then
  { [ -d "${dir}/.git" ] || [ -z "$(ls -A "${dir}")" ]; } ||
    fail "${path} exists and is not a git checkout; this action replaces only a checkout, so nothing was touched."
  rm -rf -- "${dir}"
fi

fetch_pin() {
  rm -rf -- "${dir}"
  mkdir -p -- "${dir}"
  git -c init.defaultBranch=main init -q "${dir}"
  git -C "${dir}" remote add origin "${url}"
  # No `--filter`: the pack that comes back is everything the commit names.
  env "${auth[@]}" timeout --kill-after=10s "${deadline_seconds}s" \
    git -C "${dir}" fetch --no-tags --no-recurse-submodules --depth=1 origin "${ref}"
}

succeeded=false
for ((attempt = 1; attempt <= attempts; attempt++)); do
  errors="$(mktemp)"
  if fetch_pin 2>"${errors}"; then
    rm -f -- "${errors}"
    succeeded=true
    break
  else
    status=$?
  fi
  cat "${errors}" >&2
  rm -f -- "${errors}"
  case "${status}" in
    124) reason="it did not finish within ${deadline_seconds} s" ;;
    137) reason="it was still running ${deadline_seconds} s after being told to stop" ;;
    *) reason="git exited with status ${status}" ;;
  esac
  if (( attempt < attempts )); then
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
  git -C "${dir}" config core.sparseCheckout true
  mkdir -p -- "${dir}/.git/info"
  sed '/^$/d' >"${dir}/.git/info/sparse-checkout" <<<"${sparse}"
fi
git -C "${dir}" -c advice.detachedHead=false checkout -q --force --detach "${ref}" ||
  fail_checkout "git could not check out ${ref} at ${path}."

# Three checks, each a way the next step could otherwise run from the wrong thing.
head="$(git -C "${dir}" rev-parse HEAD)"
[ "${head}" = "${ref}" ] ||
  fail_checkout "${path} is at ${head}, not the requested ${ref} of ${repository}."

# A partial clone fetches a missing object when something reads it, and that is the
# wait this action exists to remove. Without this setting a missing object is a
# git error instead.
partial="$(git -C "${dir}" config --local --name-only \
  --get-regexp '^(extensions\.partialclone|remote\..*\.(promisor|partialclonefilter))$' || true)"
[ -z "${partial}" ] ||
  fail_checkout "the checkout of ${ref} from ${repository} is a partial clone (${partial//$'\n'/ }): a later command could wait on the network for an object."

# `--missing=print` lists a missing object and never fetches it, so this walks
# every tree and blob of the commit, the ones left off disk included.
objects="$(git -C "${dir}" rev-list --objects --no-object-names --missing=print HEAD)" ||
  fail_checkout "git could not walk the objects of ${ref} at ${path}."
missing="$(printf '%s\n' "${objects}" | grep -c '^?' || true)"
[ "${missing}" = 0 ] ||
  fail_checkout "${missing} object(s) of ${ref} from ${repository} are missing, so the checkout at ${path} was removed."

echo "checked out ${ref} of ${repository} at ${path} (attempt ${attempt} of ${attempts})"
