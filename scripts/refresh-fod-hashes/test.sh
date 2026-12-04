#!/usr/bin/env bash
# Tests for refresh-fod-hashes.sh against a stub `nix`. Needs only bash and
# coreutils/sed/grep/awk. The stub emulates what Nix reports for a fixed-output
# derivation: success when the hash in the file is the real one, otherwise the
# `specified:` / `got:` mismatch (or another failure, per the scenario).
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="$here/refresh-fod-hashes.sh"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

fake='sha256-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA='
[ "${#fake}" = 51 ] || fail "test fake hash is not 51 characters"
real_a='sha256-O1D3KX9kxgfmxGfCHwwXircuL2uQdqQyXO5kQdQsGyI='
real_b='sha256-wvUHoINHcUCx1lTlI75u/eCL5U2BjqLt3YxTotewBNQ='
stale='sha256-BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB='
other='sha256-CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC='

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin"

# The stub nix. Scenario files live in $STUB/<flake output name>: one line,
#   fod <file> <attr> <real hash>   mismatch unless <attr> in <file> is the real hash
#   other                           a different FOD mismatches (not the placeholder)
#   plain                           fails with no hash mismatch
#   ok                              always builds
#   two                             two different `got:` for the placeholder
#   fod-broken <file> <attr> <real> mismatch as `fod`, but the real hash does not build
cat >"$work/bin/nix" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
[ "$1" = build ] || { echo "stub nix: unexpected $*" >&2; exit 2; }
name="${2#.#}"
echo "$name" >>"$STUB/calls"
read -r mode file attr real <"$STUB/$name"
fake='sha256-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA='
mismatch() {
  printf "error: hash mismatch in fixed-output derivation '/nix/store/x-%s.drv':\n" "$name"
  printf '         specified: %s\n' "$1"
  printf '            got:    %s\n' "$2"
}
case $mode in
  fod | fod-broken)
    have=$(sed -n "s|^[[:space:]]*$attr = \"\([^\"]*\)\";.*|\1|p" "$file")
    if [ "$have" = "$real" ]; then
      [ "$mode" = fod ] && exit 0
      echo "error: builder for '/nix/store/x-$name.drv' failed with exit code 1" >&2
      exit 1
    fi
    mismatch "$have" "$real" >&2
    exit 1 ;;
  other)
    mismatch 'sha256-DDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDD=' 'sha256-EEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEE=' >&2
    exit 1 ;;
  plain)
    echo "error: builder for '/nix/store/x-$name.drv' failed with exit code 1" >&2
    exit 1 ;;
  ok) exit 0 ;;
  two)
    mismatch "$fake" 'sha256-FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF=' >&2
    mismatch "$fake" 'sha256-GGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGG=' >&2
    exit 1 ;;
esac
STUB
chmod +x "$work/bin/nix"

# A fresh repository for each case: a flake.nix shaped like the real one, a
# second .nix file, and a manifest. Sets r. (Not echoed: a $(...) subshell would
# lose the counter and hand every case the same directory.)
n=0
repo() {
  n=$((n + 1))
  r="$work/repo$n"
  mkdir -p "$r/.renovate" "$r/nix" "$r/stub"
  cat >"$r/flake.nix" <<EOF
{
  outputs = {self}: {
    jackpkgs.nodejs = {
      enable = true;
      pnpmDepsHash = "$stale";
    };
    packages.provider = buildGoModule {
      modRoot = "provider";
      vendorHash = "$stale"; # keep this comment
    };
    checks.go-test = buildGoModule {
      inherit (provider) vendorHash;
    };
  };
}
EOF
  printf '{\n  cargoHash = "%s";\n}\n' "$stale" >"$r/nix/pkg.nix"
  printf 'flake.nix pnpmDepsHash .#pnpm-deps\nflake.nix vendorHash .#provider\n' >"$r/.renovate/nix-hashes"
  printf 'fod flake.nix pnpmDepsHash %s\n' "$real_a" >"$r/stub/pnpm-deps"
  printf 'fod flake.nix vendorHash %s\n' "$real_b" >"$r/stub/provider"
}

# run <repo>: the refresher in that repo with the stub nix; sets out, rc.
run() {
  rc=0
  out="$(cd "$1" && STUB="$1/stub" PATH="$work/bin:$PATH" bash "$script" 2>&1)" || rc=$?
}
val() { sed -n "s|^[[:space:]]*$2 = \"\([^\"]*\)\";.*|\1|p" "$1"; }
calls() { wc -l <"$1/stub/calls" | tr -d ' '; }

# 1. Stale hashes are rewritten, and only the quoted values change.
repo
cp "$r/flake.nix" "$work/before"
run "$r"
[ "$rc" = 0 ] || fail "stale run exited $rc: $out"
[ "$(val "$r/flake.nix" pnpmDepsHash)" = "$real_a" ] || fail "pnpmDepsHash not rewritten"
[ "$(val "$r/flake.nix" vendorHash)" = "$real_b" ] || fail "vendorHash not rewritten"
diff <(sed "s|$stale|X|; s|$real_a|X|; s|$real_b|X|" "$r/flake.nix") \
  <(sed "s|$stale|X|g" "$work/before") >/dev/null || fail "something besides the hashes changed"
grep -q 'vendorHash = ".*"; # keep this comment' "$r/flake.nix" || fail "trailing comment lost"
grep -q 'inherit (provider) vendorHash;' "$r/flake.nix" || fail "inherit line touched"
case $out in *"pnpmDepsHash $stale -> $real_a"*) ;; *) fail "no update line: $out" ;; esac

# 2. A second run is a no-op: byte-identical file, exit 0, "current".
cp "$r/flake.nix" "$work/after-first"
rm "$r/stub/calls"
run "$r"
[ "$rc" = 0 ] || fail "no-op run exited $rc: $out"
cmp "$r/flake.nix" "$work/after-first" || fail "no-op run changed flake.nix"
case $out in *"pnpmDepsHash current"*"vendorHash current"*) ;; *) fail "no-op not reported: $out" ;; esac
case $out in *"->"*) fail "no-op reported an update: $out" ;; esac
# No verification build when nothing changed: one build per entry.
[ "$(calls "$r")" = 2 ] || fail "no-op ran $(calls "$r") builds, want 2"

# 3. A changed hash is confirmed by a second build: two builds for it.
repo
printf 'fod flake.nix pnpmDepsHash %s\n' "$real_a" >"$r/stub/pnpm-deps"
run "$r"
[ "$(calls "$r")" = 4 ] || fail "stale run ran $(calls "$r") builds, want 4 (blank + verify each)"

# 4. Only one entry stale: the current one is untouched, the stale one fixed.
repo
sed "s|pnpmDepsHash = \"$stale\"|pnpmDepsHash = \"$real_a\"|" "$r/flake.nix" >"$work/t" && cat "$work/t" >"$r/flake.nix"
run "$r"
[ "$rc" = 0 ] || fail "mixed run exited $rc: $out"
case $out in *"pnpmDepsHash current"*"vendorHash $stale -> $real_b"*) ;; *) fail "mixed output: $out" ;; esac

# 5. A failure that is not a hash mismatch is loud and restores every file.
repo
echo plain >"$r/stub/provider"
cp "$r/flake.nix" "$work/before"
run "$r"
[ "$rc" != 0 ] || fail "plain build failure exited 0"
case $out in *"not a stale hash"*) ;; *) fail "failure not explained: $out" ;; esac
cmp "$r/flake.nix" "$work/before" || fail "plain failure left flake.nix modified (first entry was already rewritten)"

# 6. A mismatch of some other FOD is not ours: refuse, restore.
repo
echo other >"$r/stub/pnpm-deps"
cp "$r/flake.nix" "$work/before"
run "$r"
[ "$rc" != 0 ] || fail "another FOD's mismatch exited 0"
cmp "$r/flake.nix" "$work/before" || fail "other-FOD failure left flake.nix modified"

# 7. A build that succeeds with the placeholder gates nothing: refuse.
repo
echo ok >"$r/stub/pnpm-deps"
run "$r"
[ "$rc" != 0 ] || fail "a build that ignores the hash exited 0"
case $out in *"does not gate"*) ;; *) fail "ungated attr not explained: $out" ;; esac

# 8. Two different hashes for the placeholder are ambiguous: refuse.
repo
echo two >"$r/stub/pnpm-deps"
run "$r"
[ "$rc" != 0 ] || fail "ambiguous hashes exited 0"
case $out in *"several hashes"*) ;; *) fail "ambiguity not explained: $out" ;; esac

# 9. A new hash that does not build is loud and restores.
repo
printf 'fod-broken flake.nix vendorHash %s\n' "$real_b" >"$r/stub/provider"
cp "$r/flake.nix" "$work/before"
run "$r"
[ "$rc" != 0 ] || fail "unverifiable hash exited 0"
case $out in *"does not build with the new"*) ;; *) fail "verify failure not explained: $out" ;; esac
cmp "$r/flake.nix" "$work/before" || fail "verify failure left flake.nix modified"

# 10. Two entries in two files, each restored on a late failure.
repo
printf 'nix/pkg.nix cargoHash .#cargo\n' >>"$r/.renovate/nix-hashes"
printf 'plain\n' >"$r/stub/cargo"
cp "$r/nix/pkg.nix" "$work/pkg-before"
cp "$r/flake.nix" "$work/before"
run "$r"
[ "$rc" != 0 ] || fail "late failure exited 0"
cmp "$r/flake.nix" "$work/before" || fail "late failure left flake.nix modified"
cmp "$r/nix/pkg.nix" "$work/pkg-before" || fail "late failure left pkg.nix modified"
printf 'fod nix/pkg.nix cargoHash %s\n' "$real_a" >"$r/stub/cargo"
run "$r"
[ "$rc" = 0 ] || fail "three-entry run exited $rc: $out"
[ "$(val "$r/nix/pkg.nix" cargoHash)" = "$real_a" ] || fail "cargoHash not rewritten"

# 11. Manifest parsing: comments, blank lines, a last line without a newline,
# and `.#` in a target not read as a comment.
repo
printf '# header\n\nflake.nix pnpmDepsHash .#pnpm-deps   # why\n  \nflake.nix vendorHash .#provider' >"$r/.renovate/nix-hashes"
run "$r"
[ "$rc" = 0 ] || fail "comment manifest exited $rc: $out"
[ "$(val "$r/flake.nix" vendorHash)" = "$real_b" ] || fail "unterminated last line was skipped"

# 12. Illegal manifests are refused before any build or write.
refused() { # <label> <manifest content> [expected message fragment]
  local r
  repo
  printf '%b' "$2" >"$r/.renovate/nix-hashes"
  cp "$r/flake.nix" "$work/before"
  run "$r"
  [ "$rc" != 0 ] || fail "$1: exited 0"
  [ ! -e "$r/stub/calls" ] || fail "$1: ran a build before refusing"
  cmp "$r/flake.nix" "$work/before" || fail "$1: modified flake.nix"
  case $out in *"${3:-refresh-fod-hashes:}"*) ;; *) fail "$1: message was: $out" ;; esac
}
refused "absolute file" '/etc/passwd.nix vendorHash .#provider\n'
refused "parent dir" '../flake.nix vendorHash .#provider\n'
refused "not .nix" 'flake.lock vendorHash .#provider\n'
refused "attr injection" 'flake.nix vendorHash;rm .#provider\n'
refused "target not a flake output" 'flake.nix vendorHash nixpkgs#hello\n'
refused "target with a command" 'flake.nix vendorHash .#a;b\n'
refused "extra field" 'flake.nix vendorHash .#provider extra\n'
refused "two fields" 'flake.nix vendorHash\n'
refused "missing file" 'nope.nix vendorHash .#provider\n' "does not exist"
refused "missing attribute" 'flake.nix cargoHash .#provider\n' "has 0"
refused "inherit is not an assignment" 'flake.nix inheritHash .#provider\n' "has 0"
refused "no entries" '# nothing\n' "declares no entries"
refused "duplicate entry" 'flake.nix vendorHash .#provider\nflake.nix vendorHash .#other\n' "declared twice"

# 13. An attribute that appears twice in a file is refused, never guessed.
repo
printf '  vendorHash = "%s";\n' "$stale" >>"$r/flake.nix"
run "$r"
[ "$rc" != 0 ] || fail "repeated attribute exited 0"
case $out in *"has 2"*) ;; *) fail "repeated attribute not explained: $out" ;; esac
[ ! -e "$r/stub/calls" ] || fail "repeated attribute ran a build"

# 14. A current value that is not an SRI hash is refused (and an empty one is fine).
repo
sed "s|vendorHash = \"$stale\"|vendorHash = \"not-a-hash\"|" "$r/flake.nix" >"$work/t" && cat "$work/t" >"$r/flake.nix"
run "$r"
[ "$rc" != 0 ] || fail "a non-SRI value exited 0"
repo
sed "s|vendorHash = \"$stale\"|vendorHash = \"\"|" "$r/flake.nix" >"$work/t" && cat "$work/t" >"$r/flake.nix"
run "$r"
[ "$rc" = 0 ] || fail "an empty value was refused: $out"
[ "$(val "$r/flake.nix" vendorHash)" = "$real_b" ] || fail "empty value not filled"

# 15. A missing manifest, and a symlinked one or one pointing outside, are refused.
repo
rm "$r/.renovate/nix-hashes"
run "$r"
[ "$rc" != 0 ] || fail "missing manifest exited 0"
case $out in *"not found"*) ;; *) fail "missing manifest not explained: $out" ;; esac
repo
mkdir "$work/outside"
printf '  vendorHash = "%s";\n' "$stale" >"$work/outside/x.nix"
ln -s "$work/outside/x.nix" "$r/linked.nix"
printf 'linked.nix vendorHash .#provider\n' >"$r/.renovate/nix-hashes"
run "$r"
[ "$rc" != 0 ] || fail "a symlinked file exited 0"
[ "$(val "$work/outside/x.nix" vendorHash)" = "$stale" ] || fail "wrote through a symlink"

echo "ok"
