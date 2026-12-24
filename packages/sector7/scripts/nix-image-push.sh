#!/usr/bin/env bash
# Push a nix2container image from a store path to a container registry.
#
# Modes (controlled by SCRIPT_MODE env var):
#   "push"    - push the image and output the digest (default)
#   "resolve" - skip push, just resolve the digest of the already-pushed tag
#
# Env vars:
#   IMAGE_NAME            - image name in registry (e.g. "lens-api")
#   IMAGE_TAG             - tag (e.g. "dev", "v1.2.3")
#   ARTIFACT_REGISTRY_URL - registry URL (e.g. "us-east1-docker.pkg.dev/proj/repo")
#   STORE_PATH            - nix store path of the image (required for push mode)
#   NIX_ATTR              - flake attribute that produces STORE_PATH (required for push
#                           mode); the push rebuilds the image from it if STORE_PATH is gone
#   REPO_ROOT             - checkout holding the flake, when ${COMMAND_LOG_STEM}/repo-root
#                           (written by NixImage) is absent; FLAKE_ROOT is the fallback
#   NIX_REMOTE            - "daemon": the store is a host daemon's, whose GC does not see a
#                           root under this process's tmp (zeus#6712)
#   CI_GCROOTS_BASE       - host-visible root directory (default /nix/var/ci-gcroots)
#   CI_GCROOTS_JOB_DIR    - this job's root directory, preferred when it exists
#   COMMAND_LOG_STEM      - log directory path (default: .pulumi/command-logs)
#   AUTH_MODE             - "gcloud" (default) or "ghcr"
#   SCRIPT_MODE           - "push" (default) or "resolve"
#
# For AUTH_MODE=ghcr, also set GITHUB_USER and GITHUB_TOKEN.
#
# Push mode never trusts that STORE_PATH is still there (sector7#572). The build step
# (`nix-output-resolve.sh`) builds with `--no-link`, so nothing roots its output, and a GC
# between that step and this one deletes the image: a push then fails with "Invalid source
# name nix:...: no such file or directory", and a re-run does not help because the build
# step's triggers are unchanged and it does not run again. So this script realises the image
# itself, from NIX_ATTR, under a GC root it holds until it exits, and pushes that. When the
# path is still there the build is an evaluation and a validity check; when it is not, it
# is a rebuild. Either way the path pushed is one this script rooted a moment earlier, and a
# rebuild that does not yield STORE_PATH is refused rather than pushed.

set -euo pipefail

SCRIPT_MODE="${SCRIPT_MODE:-push}"

# Validate common required env vars
for var in IMAGE_NAME IMAGE_TAG ARTIFACT_REGISTRY_URL; do
  if [ -z "${!var:-}" ]; then
    echo "ERROR: Required env var $var is not set" >&2
    exit 1
  fi
done

# Push mode requires STORE_PATH, and NIX_ATTR to rebuild it from
if [ "${SCRIPT_MODE}" = "push" ]; then
  for var in STORE_PATH NIX_ATTR; do
    if [ -z "${!var:-}" ]; then
      echo "ERROR: Required env var $var is not set for push mode" >&2
      exit 1
    fi
  done
fi

COMMAND_LOG_STEM="${COMMAND_LOG_STEM:-.pulumi/command-logs}"
AUTH_MODE="${AUTH_MODE:-gcloud}"

# Set up logging
LOG_DIR="${COMMAND_LOG_STEM}"
mkdir -p "${LOG_DIR}"
LOG_FILE="${LOG_DIR}/$(date +%Y%m%d-%H%M%S)-${IMAGE_NAME//\//_}-${SCRIPT_MODE}.log"
exec > >(tee -a "${LOG_FILE}") 2>&1

ARTIFACT_REGISTRY_URL="${ARTIFACT_REGISTRY_URL#*://}"
FULL_TAG="${ARTIFACT_REGISTRY_URL}/${IMAGE_NAME}:${IMAGE_TAG}"

echo "=== ${SCRIPT_MODE} ${IMAGE_NAME}:${IMAGE_TAG} ==="
echo "AUTH_MODE: ${AUTH_MODE}"

# Temp files for auth and digest, and the GC root directory (push mode)
DIGEST_FILE=$(mktemp)
AUTH_FILE=$(mktemp)
ROOT_DIR=""
trap 'rm -f "${AUTH_FILE}" "${DIGEST_FILE}"; if [ -n "${ROOT_DIR}" ]; then rm -rf -- "${ROOT_DIR}"; fi' EXIT

if [ "${SCRIPT_MODE}" = "push" ]; then
  # Same convention as push-nix-image (sector7#577). On a host daemon's store (NIX_REMOTE=daemon,
  # a warm-store runner) the daemon does the GC, and a root under this pod's tmp is a symlink
  # the host cannot see (zeus#6712): the root goes in the host-visible directory, and with none
  # the push is refused, because pushing unrooted is the defect. Otherwise (an own store, or a
  # daemon reached without NIX_REMOTE, as from an operator's shell: this process shares the
  # host's filesystem) `nix build --out-link` registers the link as an indirect root in
  # /nix/var/nix/gcroots/auto, which the GC follows, so a private temp directory is a real
  # root for as long as it exists. (Checked on itachi: that directory holds indirect roots
  # to paths under /tmp and under worktrees' .direnv.)
  gcroots_base="${CI_GCROOTS_BASE:-/nix/var/ci-gcroots}"
  if [ -n "${CI_GCROOTS_JOB_DIR:-}" ] && [ -d "${CI_GCROOTS_JOB_DIR}" ]; then
    ROOT_DIR=$(mktemp -d "${CI_GCROOTS_JOB_DIR}/push-image-XXXXXX")
  elif [ "${NIX_REMOTE:-}" = "daemon" ]; then
    if [ -d "${gcroots_base}" ] && [ -w "${gcroots_base}" ]; then
      ROOT_DIR=$(mktemp -d "${gcroots_base}/${GITHUB_RUN_ID:-0}-push-image-XXXXXX")
    else
      echo "ERROR: NIX_REMOTE=daemon but ${gcroots_base} is not a writable host-visible directory: the host GC could delete the image before it is pushed (sector7#572)." >&2
      exit 1
    fi
  else
    ROOT_DIR=$(mktemp -d)
  fi

  # The build tree, chosen as nix-output-resolve.sh chooses it: the sidecar NixImage writes,
  # else the ambient REPO_ROOT/FLAKE_ROOT.
  if [ -s "${COMMAND_LOG_STEM}/repo-root" ]; then
    IFS= read -r REPO_ROOT <"${COMMAND_LOG_STEM}/repo-root"
  else
    REPO_ROOT="${REPO_ROOT:-${FLAKE_ROOT:-}}"
  fi
  if [ -z "${REPO_ROOT}" ]; then
    echo "ERROR: no build tree: ${COMMAND_LOG_STEM}/repo-root is absent and REPO_ROOT/FLAKE_ROOT are unset" >&2
    exit 1
  fi

  echo "--- realising ${NIX_ATTR} under a GC root ---"
  # always-allow-substitutes=false for the reason given in nix-output-resolve.sh. The build
  # log goes to the log file only: it can carry bytes that are not UTF-8, which Pulumi cannot
  # marshal from a Command's captured output (sector7#318).
  if ! nix build "${REPO_ROOT}#${NIX_ATTR}" --out-link "${ROOT_DIR}/image" -L \
    --option always-allow-substitutes false >>"${LOG_FILE}" 2>&1; then
    echo "ERROR: could not realise ${NIX_ATTR} from ${REPO_ROOT}; last lines of ${LOG_FILE}:" >&2
    tail -n 20 "${LOG_FILE}" | LC_ALL=C tr -c '\11\12\40-\176' '?' >&2
    exit 1
  fi
  BUILT_PATH=$(readlink "${ROOT_DIR}/image")
  if [ "${BUILT_PATH}" != "${STORE_PATH}" ]; then
    echo "ERROR: ${NIX_ATTR} now builds ${BUILT_PATH}, not ${STORE_PATH} (what the build step recorded); refusing to push an image Pulumi state does not describe." >&2
    exit 1
  fi
fi

# Authenticate by writing authfile directly.
echo "--- authenticating (${AUTH_MODE}) ---"
case "${AUTH_MODE}" in
gcloud)
  PASSWORD=$(gcloud auth print-access-token)
  USERNAME="oauth2accesstoken"
  ;;
ghcr)
  if [ -z "${GITHUB_TOKEN:-}" ] || [ -z "${GITHUB_USER:-}" ]; then
    echo "ERROR: GITHUB_TOKEN and GITHUB_USER env vars required for ghcr auth mode" >&2
    exit 1
  fi
  PASSWORD="${GITHUB_TOKEN}"
  USERNAME="${GITHUB_USER}"
  ;;
*)
  echo "ERROR: Unknown AUTH_MODE '${AUTH_MODE}' (expected 'gcloud' or 'ghcr')" >&2
  exit 1
  ;;
esac

REGISTRY_HOST="${ARTIFACT_REGISTRY_URL%%/*}"
AUTH_B64=$(printf '%s:%s' "${USERNAME}" "${PASSWORD}" | base64 | tr -d '\n')
printf '{"auths":{"%s":{"auth":"%s"}}}' \
  "${REGISTRY_HOST}" "${AUTH_B64}" >"${AUTH_FILE}"
chmod 600 "${AUTH_FILE}"

if [ "${SCRIPT_MODE}" = "resolve" ]; then
  echo "--- resolving digest ---"
  nix run github:jmmaloney4/jackpkgs/791f4529199a9c13a8a66f5ddd2eb642198447c5#skopeo-nix2container -- \
    --insecure-policy inspect --format '{{.Digest}}' \
    --authfile "${AUTH_FILE}" \
    docker://"${FULL_TAG}" |
    tr -d '\n' \
      >"${DIGEST_FILE}"
else
  IMAGE_PATH="nix:${STORE_PATH}"

  echo "--- skopeo copy ---"
  nix run github:jmmaloney4/jackpkgs/791f4529199a9c13a8a66f5ddd2eb642198447c5#skopeo-nix2container -- \
    --insecure-policy copy --digestfile "${DIGEST_FILE}" \
    --authfile "${AUTH_FILE}" \
    "${IMAGE_PATH}" \
    "docker://${FULL_TAG}"
fi

DIGEST=$(cat "${DIGEST_FILE}")

echo "=== ${SCRIPT_MODE} complete: ${FULL_TAG} ==="
echo "=== Digest: ${DIGEST} ==="
echo "DIGEST_OUTPUT:${DIGEST}"
