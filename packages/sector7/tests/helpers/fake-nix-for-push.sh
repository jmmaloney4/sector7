# Stub `nix` for nix-image-push.test.ts. Sourced as the body of an executable
# `nix` on PATH (the test prepends the shebang). Everything it observes goes to
# $STUB_LOG, one line per event.
log() { printf '%s\n' "$*" >>"$STUB_LOG"; }
case "$1" in
build)
  installable="$2"
  link=""
  prev=""
  for a in "$@"; do
    if [ "$prev" = "--out-link" ]; then link="$a"; fi
    prev="$a"
  done
  log "BUILD installable=$installable out-link=$link args=$*"
  if [ "${STUB_BUILD_FAIL:-}" = 1 ]; then
    echo "error: build failed" >&2
    exit 1
  fi
  built="${STUB_BUILT_PATH:-$STORE_PATH}"
  mkdir -p "$(dirname "$built")"
  printf '{}' >"$built"
  [ -n "$link" ] && ln -sfn "$built" "$link"
  ;;
run)
  # nix run <flake>#skopeo-nix2container -- --insecure-policy <verb> ...
  verb=""
  src=""
  dest=""
  digestfile=""
  shift 3
  while [ $# -gt 0 ]; do
    case "$1" in
    --insecure-policy) ;;
    --digestfile)
      digestfile="$2"
      shift
      ;;
    --authfile) shift ;;
    copy | inspect) verb="$1" ;;
    nix:*) src="${1#nix:}" ;;
    docker://*) dest="$1" ;;
    esac
    shift
  done
  if [ "$verb" = inspect ]; then
    log "INSPECT $dest"
    printf 'sha256:%064d' 0
    exit 0
  fi
  log "COPY src=$src"
  # Which roots stand on this path right now? Scan the dirs the test names.
  for d in $STUB_ROOT_DIRS; do
    for l in "$d"/* "$d"/*/*; do
      [ -L "$l" ] && [ "$(readlink "$l")" = "$src" ] && log "ROOTED-AT-COPY $l"
    done
  done
  if [ ! -e "$src" ]; then
    echo "FATA[0000] Invalid source name nix:$src: open $src: no such file or directory" >&2
    exit 1
  fi
  printf 'sha256:%064d' 1 >"$digestfile"
  ;;
*)
  log "UNEXPECTED nix $*"
  exit 99
  ;;
esac
