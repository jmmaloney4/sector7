#!/usr/bin/env bash
# refresh-fod-hashes: recompute the fixed-output-derivation hashes this
# repository carries and rewrite them in place. Run it after a dependency bump
# (by hand, or from Renovate's postUpgradeTasks):
#
#     nix run .#refresh-fod-hashes
#
# Interface
#   cwd    the repository root. No arguments, no environment, no secrets.
#   reads  .renovate/nix-hashes, one entry per line:
#              <file.nix> <attribute> <.#flake-output-that-builds-it>
#              flake.nix  vendorHash  .#pulumi-resource-sector7
#          `#` at the start of a field begins a comment. The attribute is the
#          Nix name holding the hash; the flake output is anything whose build
#          fails with a hash mismatch when that hash is wrong. The same manifest
#          is read by the platform's own renovate-nix-refresh (seven ADR 031),
#          so a hash is declared once for both.
#   writes only the quoted value of each declared attribute, in its file.
#   exit 0 every declared hash is current (nothing changed) or was rewritten;
#          non-zero nothing is left half-done: every file is restored to the
#          bytes it had on entry, and the reason is on stderr.
#
# Mechanism: write the placeholder hash (lib.fakeHash) into the attribute, build
# the flake output, and take the `got:` hash of the mismatch Nix reports for
# that placeholder. A stale hash cannot be trusted to fail (a cached store path
# can satisfy it), so the placeholder is always written first, even when the
# hash may be current. The value written back equals the old one when it was
# current, which leaves the file byte-identical: that is the no-op.
#
# Cost: one build per entry, and it stops at the fixed-output derivation, so
# the compile of the package behind it never starts. There is deliberately no
# confirming build of the new hash: that would compile the whole output (the Go
# provider OOM-killed an 8 GiB build, measured on the Kueue lane), and whether
# the bumped tree still builds is the nix gate's job, not this command's.
# What is checked instead is that the new value landed in the file.
#
# Illegal states and the defense each lands in (refused up front means one
# chokepoint, before any build or write; loud means a non-zero exit with the
# build log; the manifest comes from the branch under update, so its fields are
# data, never a command):
#   - a field outside the shapes below, a duplicate entry ........ refused up front
#   - a declared file or attribute that is absent, an attribute
#     that appears more than once in its file ..................... refused up front
#     (a typo must not read as a green no-op, and a rewrite of a repeated name
#     would change hashes belonging to other derivations)
#   - a current value that is neither empty nor a sha256 SRI ...... refused up front
#   - a build that fails without a mismatch on the placeholder ..... loud
#     (any other failure is not a stale hash, and must not be papered over)
#   - a build that succeeds with the placeholder in place ......... loud (the
#     attribute does not gate anything the output builds)
#   - mismatches that disagree on the new hash ..................... loud (ambiguous)
#   - a rewrite that did not land in the file ..................... loud
set -euo pipefail

manifest=.renovate/nix-hashes
# lib.fakeHash: 43 'A' and the padding. Never the hash of anything real.
fake='sha256-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA='

tmp=$(mktemp -d)
log="$tmp/log"
snapshots=0
snapshotted=()
ok=0

# The restore is the EXIT trap, not something each failure path remembers to
# call: an interrupt, a sed that cannot write or any `set -e` exit leaves the
# files as found, so "non-zero exit means restored" holds by construction
# (SIGKILL is the one exit no script can answer).
finish() {
  if [ "$ok" != 1 ]; then
    local i=0
    while [ "$i" -lt "$snapshots" ]; do
      cat "$tmp/orig.$i" >"${snapshotted[$i]}"
      i=$((i + 1))
    done
  fi
  rm -rf "$tmp"
}
trap finish EXIT
trap 'exit 1' HUP INT TERM

fail() {
  echo "refresh-fod-hashes: $1" >&2
  exit 1
}

# The only shapes a manifest field may take; nothing outside them reaches sed or nix.
valid_file() { [[ $1 =~ ^[A-Za-z0-9._/-]+\.nix$ && $1 != /* && $1 != *..* ]]; }
valid_attr() { [[ $1 =~ ^[A-Za-z][A-Za-z0-9_]*$ ]]; }
valid_target() { [[ $1 =~ ^\.#[A-Za-z0-9._-]+$ ]]; }

root=$(pwd -P)
# cat and sed follow symlinks, so a declared path (or its directory) could point
# outside the clone: resolve the directory physically and require it under the root.
inside() {
  local dir
  [ ! -L "$1" ] || return 1
  dir=$(cd "$(dirname "$1")" 2>/dev/null && pwd -P) || return 1
  [[ $dir == "$root" || $dir == "$root"/* ]]
}

# Anchored to an attribute assignment: `inherit (x) vendorHash;` is not one.
pattern() { printf '^[[:space:]]*%s = "[^"]*";' "$1"; }

get_hash() { # <file> <attr>
  sed -n "s|^[[:space:]]*$2 = \"\([^\"]*\)\";.*|\1|p" "$1"
}

set_hash() { # <file> <attr> <value>: rewrites the quoted value and nothing else
  sed "s|^\([[:space:]]*\)$2 = \"[^\"]*\";|\1$2 = \"$3\";|" "$1" >"$tmp/new"
  cat "$tmp/new" >"$1"
}

snapshot() { # <file>: once per file, before the first write to it
  local f
  for f in ${snapshotted[@]+"${snapshotted[@]}"}; do
    [ "$f" != "$1" ] || return 0
  done
  cp "$1" "$tmp/orig.$snapshots"
  snapshotted+=("$1")
  snapshots=$((snapshots + 1))
}

nixbuild() { # <target>: stdin from /dev/null so nix never reads the manifest
  nix build "$1" --no-link --option accept-flake-config false \
    --extra-experimental-features 'nix-command flakes' </dev/null >"$log" 2>&1
}

# The `got:` hash of every mismatch reported for the placeholder, one per line.
# A mismatch for any other specified hash (a different FOD failing) is not ours.
placeholder_gots() {
  awk -v fake="$fake" '
    /^[[:space:]]*specified:[[:space:]]*sha256-/ { spec = $2; next }
    /^[[:space:]]*got:[[:space:]]*sha256-/ { if (spec == fake) print $2; spec = "" }
  ' "$log" | sort -u
}

[ -f "$manifest" ] || fail "$manifest not found; run from the repository root, with each hash declared there"
inside "$manifest" || fail "$manifest is a symlink or resolves outside the repository"

# Phase 1: parse and validate every entry. Nothing is written or built until all pass.
files=()
attrs=()
targets=()
# `|| [ -n "$line" ]`: a last line without a trailing newline is still an entry.
while IFS= read -r line || [ -n "$line" ]; do
  # `.#flake-output` contains a `#` that is not a comment: strip only `<space>#...`.
  line=${line%%[[:space:]]#*}
  read -r file attr target extra <<<"$line"
  case "${file:-}" in '' | '#'*) continue ;; esac
  [ -n "${attr:-}" ] && [ -n "${target:-}" ] && [ -z "${extra:-}" ] ||
    fail "bad manifest line (want '<file.nix> <attribute> <.#output>'): $line"
  valid_file "$file" || fail "refused file '$file' (want a relative path ending .nix)"
  valid_attr "$attr" || fail "refused attribute '$attr'"
  valid_target "$target" || fail "refused target '$target' (want .#<flake-output>)"
  [ -f "$file" ] || fail "$file does not exist"
  inside "$file" || fail "$file is a symlink or resolves outside the repository"
  # One spelling per file: `./flake.nix` and `flake.nix` (or a path through an
  # in-repo symlinked directory) would otherwise slip past the duplicate check
  # and be snapshotted twice, so a restore could leave an earlier rewrite behind.
  file=$(cd "$(dirname "$file")" && pwd -P)/$(basename "$file")
  file=${file#"$root"/}
  count=$(grep -c "$(pattern "$attr")" "$file" || true)
  [ "$count" = 1 ] || fail "$file has $count '$attr = \"...\";' lines; want exactly 1"
  old=$(get_hash "$file" "$attr")
  { [ -z "$old" ] || [[ $old =~ ^sha256-[A-Za-z0-9+/]{43}=$ ]]; } ||
    fail "$file $attr is '$old', neither empty nor a sha256 SRI hash"
  i=0
  while [ "$i" -lt "${#files[@]}" ]; do
    [ "${files[$i]}:${attrs[$i]}" != "$file:$attr" ] || fail "$file $attr is declared twice"
    i=$((i + 1))
  done
  files+=("$file")
  attrs+=("$attr")
  targets+=("$target")
done <"$manifest"
[ "${#files[@]}" -gt 0 ] || fail "$manifest declares no entries"

# Phase 2: refresh each entry.
i=0
while [ "$i" -lt "${#files[@]}" ]; do
  file=${files[$i]}
  attr=${attrs[$i]}
  target=${targets[$i]}
  i=$((i + 1))

  old=$(get_hash "$file" "$attr")
  snapshot "$file"
  set_hash "$file" "$attr" "$fake"

  if nixbuild "$target"; then
    fail "$target built with the placeholder $attr; it does not gate a fixed-output derivation"
  fi
  gots=$(placeholder_gots)
  if [ -z "$gots" ]; then
    cat "$log" >&2
    fail "$target failed, but not with a hash mismatch on the placeholder $attr; not a stale hash"
  fi
  if [ "$(wc -l <<<"$gots" | tr -d ' ')" != 1 ]; then
    cat "$log" >&2
    fail "$target reported several hashes for the placeholder $attr: $(tr '\n' ' ' <<<"$gots")"
  fi
  new=$gots
  [[ $new =~ ^sha256-[A-Za-z0-9+/]{43}=$ ]] || fail "unusable hash from the build: '$new'"

  # Written even when unchanged: it puts the old value back over the placeholder.
  set_hash "$file" "$attr" "$new"
  [ "$(get_hash "$file" "$attr")" = "$new" ] || fail "$file $attr did not take the value $new"
  if [ "$new" = "$old" ]; then
    echo "refresh-fod-hashes: $file $attr current"
  else
    echo "refresh-fod-hashes: $file $attr ${old:-<empty>} -> $new"
  fi
done
ok=1
