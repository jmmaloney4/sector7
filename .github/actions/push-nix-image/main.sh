#!/usr/bin/env bash
set -euo pipefail

# Required env vars:
# INPUT_PACKAGE_NAME
# INPUT_REGISTRY
# INPUT_NAMESPACE
# INPUT_SYSTEM
# INPUT_REGISTRY_PASSWORD
# INPUT_TAGS (may be empty only when INPUT_CONTENT_TAG is true)

# Optional env vars:
# INPUT_IMAGE_NAME
# INPUT_REGISTRY_USERNAME (default: github.actor)
# INPUT_FLAKE_ATTR   the image's flake attribute (default: .#packages.<system>.<package>)
# INPUT_CONTENT_TAG  true: also tag `nix-<store hash of the image's out path>`, and when
#                    that tag is already in the registry build and push nothing
#                    (default: false, which is the behavior from before the input)
#
# Writes `pushed=true|false` to $GITHUB_OUTPUT, and one summary row per image.

REGISTRY="${INPUT_REGISTRY:-ghcr.io}"
NAMESPACE="${INPUT_NAMESPACE}"
PACKAGE="${INPUT_PACKAGE_NAME}"
SYSTEM="${INPUT_SYSTEM:-x86_64-linux}"
TAGS="${INPUT_TAGS:-}"
ATTR="${INPUT_FLAKE_ATTR:-.#packages.${SYSTEM}.${PACKAGE}}"
CONTENT_TAG="${INPUT_CONTENT_TAG:-false}"
# Use GITHUB_ACTOR if username not provided
USERNAME="${INPUT_REGISTRY_USERNAME:-${GITHUB_ACTOR:-}}"
PASSWORD="${INPUT_REGISTRY_PASSWORD}"

case "$CONTENT_TAG" in
true | false) ;;
*)
  echo "❌ content-tag must be true or false, got '${CONTENT_TAG}'." >&2
  exit 1
  ;;
esac

# Determine image name
if [ -n "${INPUT_IMAGE_NAME:-}" ]; then
  IMAGE_NAME="${INPUT_IMAGE_NAME}"
else
  # Strip -image suffix if present
  IMAGE_NAME="${PACKAGE%-image}"
fi
REPO="${REGISTRY}/${NAMESPACE}/${IMAGE_NAME}"

if [ -z "$TAGS" ] && [ "$CONTENT_TAG" != true ]; then
  echo "❌ No tags provided. Aborting." >&2
  exit 1
fi

output() { if [ -n "${GITHUB_OUTPUT:-}" ]; then echo "$1" >>"$GITHUB_OUTPUT"; fi; }
summary() { if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then echo "$1" >>"$GITHUB_STEP_SUMMARY"; fi; }

# The credential goes into a mode-600 authfile, never onto a command line.
authdir="$(mktemp -d)"
rootdir=""
trap 'rm -rf "$authdir"; if [ -n "$rootdir" ]; then rm -rf -- "$rootdir"; fi' EXIT
authfile="${authdir}/auth.json"
(
  umask 077
  printf '{"auths":{"%s":{"auth":"%s"}}}\n' "$REGISTRY" \
    "$(printf '%s:%s' "$USERNAME" "$PASSWORD" | base64 | tr -d '\n')" >"$authfile"
)

nix_opts=()
eval_s=0
if [ "$CONTENT_TAG" = true ]; then
  # A content tag is only true if the image's layer JSONs were built here: they carry
  # digests, and a substituted one from a non-bit-reproducible layer fails the push
  # with "Digest did not match" (zeus scripts/ci_images.py, zeus#6682).
  nix_opts=(--option always-allow-substitutes false)
  phase_start=$SECONDS
  echo "Evaluating ${ATTR}"
  out_path="$(nix eval --raw "${ATTR}.outPath")"
  base="${out_path##*/}"
  digest="${base%%-*}"
  if [[ $out_path != /nix/store/* ]] || [ "$digest" = "$base" ] || ! [[ $digest =~ ^[0-9a-z]{32}$ ]]; then
    echo "❌ ${ATTR} evaluated to '${out_path}', not a store path." >&2
    exit 1
  fi
  content="nix-${digest}"
  eval_s=$((SECONDS - phase_start))
  # Only a manifest skopeo can read counts as present. Any failure (GHCR answers
  # `denied` for a package that does not exist yet) reads as absent and the push
  # decides: a wrong "present" would skip a missing image, a wrong "absent" costs a push.
  if nix run nixpkgs#skopeo -- inspect --raw --authfile "$authfile" "docker://${REPO}:${content}" >/dev/null 2>"${authdir}/inspect.err"; then
    echo "✅ ${REPO}:${content} is already in the registry: nothing to build or push (eval ${eval_s}s)."
    summary "| ${IMAGE_NAME} | \`${content}\` | present | ${eval_s}s | - | - |"
    output "pushed=false"
    exit 0
  fi
  echo "absent: ${REPO}:${content} ($(tail -n 1 "${authdir}/inspect.err"))"
  TAGS="${content}${TAGS:+,${TAGS}}"
fi

# sector7#576: hold a GC root on the image and on its copyTo script, with their closures
# (the layer JSONs), from the build to the end of the last push. On a warm-store runner
# (NIX_REMOTE=daemon) the host daemon GCs, and an unrooted path vanishes between realise
# and upload ("readlink /nix/store/...", zeus R24). A root under the pod's tmp is a dangling
# symlink to the HOST daemon (zeus#6712), so the root goes in seven's host-visible
# ci-gcroots directory; with an own store a local directory is a real root.
#
# A store this process does not own is any NIX_REMOTE other than empty or `local`: `daemon`
# is what nix-setup sets, but `unix://...` and `ssh-ng://...` put the collector just as far
# away, and reading them as an own store would root silently under the pod's /tmp.
#
# The root directory is removed on every exit (the trap above), so a failed push drops it
# too. A job that is killed never reaches the trap, so the shared base is swept of such
# directories before a new one is made: only ours (`*-push-image-*`, the name #583's NixImage
# push also uses), and only those older than ${STALE_ROOT_MIN} minutes. That is a day, far
# above the longest job (GitHub's cap is 6 h), so a running job's root is never selected; the
# host's own tmpfiles age is the backstop for anything this misses.
gcroots_base="${CI_GCROOTS_BASE:-/nix/var/ci-gcroots}"
STALE_ROOT_MIN="${STALE_ROOT_MIN:-1440}"
if [ -n "${CI_GCROOTS_JOB_DIR:-}" ] && [ -d "$CI_GCROOTS_JOB_DIR" ] && [ -w "$CI_GCROOTS_JOB_DIR" ]; then
  rootdir="$(mktemp -d "${CI_GCROOTS_JOB_DIR}/push-image-XXXXXX")"
elif [ -n "${NIX_REMOTE:-}" ] && [ "${NIX_REMOTE}" != local ]; then
  if [ -d "$gcroots_base" ] && [ -w "$gcroots_base" ]; then
    find "$gcroots_base" -mindepth 1 -maxdepth 1 -type d -name '*-push-image-*' -mmin "+${STALE_ROOT_MIN}" \
      -exec rm -rf -- {} + 2>/dev/null || true
    rootdir="$(mktemp -d "${gcroots_base}/${GITHUB_RUN_ID:-0}-push-image-XXXXXX")"
  else
    # Refuse rather than push on an unrooted path: that is the failure being fixed.
    echo "❌ NIX_REMOTE=${NIX_REMOTE} but ${gcroots_base} is missing or not writable: the host GC can delete the image mid-push (sector7#576)." >&2
    exit 1
  fi
else
  rootdir="$(mktemp -d "${authdir}/roots-XXXXXX")"
fi

echo "Building Nix image: ${ATTR}"
phase_start=$SECONDS
# Build the image once, rooted
nix build "${ATTR}" -L --out-link "${rootdir}/image" ${nix_opts[@]+"${nix_opts[@]}"}
# The push script and the layers it reads, rooted before anything runs them
nix build "${ATTR}.passthru.copyTo" -L --out-link "${rootdir}/copyTo" ${nix_opts[@]+"${nix_opts[@]}"}
build_s=$((SECONDS - phase_start))

IFS=',' read -ra TAG_ARRAY <<<"$TAGS"
PUSHED_COUNT=0
phase_start=$SECONDS

for tag in "${TAG_ARRAY[@]}"; do
  # Trim whitespace
  tag="$(echo "$tag" | xargs)"
  if [ -z "$tag" ]; then
    continue
  fi

  dest="docker://${REPO}:${tag}"
  echo "Pushing to: ${dest}"

  nix run "${ATTR}.passthru.copyTo" ${nix_opts[@]+"${nix_opts[@]}"} -- \
    "${dest}" \
    --dest-authfile "${authfile}"

  PUSHED_COUNT=$((PUSHED_COUNT + 1))
done
push_s=$((SECONDS - phase_start))

if [ "$PUSHED_COUNT" -eq 0 ]; then
  echo "❌ No valid tags found. No images were pushed." >&2
  exit 1
fi

echo "✅ Successfully pushed image '${IMAGE_NAME}' with ${PUSHED_COUNT} tags (eval ${eval_s}s, build ${build_s}s, push ${push_s}s)."
summary "| ${IMAGE_NAME} | \`${TAGS}\` | pushed | ${eval_s}s | ${build_s}s | ${push_s}s |"
output "pushed=true"
