#!/bin/sh
# Cut a release from the checked-out tag:
#   dev/release/release.sh 0.9.0            build, check, publish
#   dev/release/release.sh --dry-run 0.9.0  build and check only
#
# Needs the tag v0.9.0 checked out with a clean tree, and the release notes
# in dist-release/notes-0.9.0.md. It writes the self-hosted compiler as one
# C file (dev/compiler-c.sh, limen-0.9.0.c.gz), builds Linux (linux.sh,
# Docker), macOS (macos.sh), each with limen built from that C (and, for
# one release, limen-lsp beside it, a script that runs `limen lsp`), and
# the playground's wasm (wasm.sh) into dist-release/, writes one
# dist-release/SHA256SUMS over the eight built files, signed as
# SHA256SUMS.asc, runs the macOS binaries, then creates the GitHub release
# on the Homebrew tap, bumps the tap's formula, adds the .debs to the signed
# apt repository (apt.sh), and brings the book up to the release
# (book.sh: the notes in its releases page, the home page's version, the
# book rebuilt). With --dry-run it uploads and pushes nothing: it shows the
# formula and book changes it would push.
#
# Needs docker (running), a C compiler, the wasm toolchain
# (dev/wasm/build.sh), python3, gh signed in, git push access to the tap,
# the apt repository and the book, and LIMEN_APT_KEY: the fingerprint of the
# signing key, in this machine's GnuPG keyring (dev/release/apt-key.sh).
set -e
cd "$(dirname "$0")/../.."

dry=
case "$1" in --dry-run|-n) dry=1; shift ;; esac
v="${1:?usage: dev/release/release.sh [--dry-run] VERSION}"
case "$v" in v*) echo "release.sh: give the version without the v ($v)" >&2; exit 2 ;; esac
tag="v$v"
tap=AlfonsoCampodonico/homebrew-limen
out=dist-release
notes="$out/notes-$v.md"
assets="limen-$v-linux-amd64.tar.gz limen-$v-linux-arm64.tar.gz limen-$v-macos-arm64.tar.gz
limen_${v}_amd64.deb limen_${v}_arm64.deb limen-$v.wasm.gz wasi-$v.mjs limen-$v.c.gz"

die() { echo "release.sh: $*" >&2; exit 1; }
step() { printf '\n== %s\n' "$*"; }

step "checks"
git rev-parse -q --verify "refs/tags/$tag" >/dev/null || die "no tag $tag; tag the release commit first"
[ "$(git rev-parse HEAD)" = "$(git rev-parse "$tag^{commit}")" ] \
  || die "HEAD is not $tag; run: git checkout $tag"
git diff --quiet HEAD -- || die "the tree has uncommitted changes to tracked files"
# `limen --version` and limen.toml's `limen = "1.2"` go by this
own=$(sed -n 's/^    "\([0-9][0-9.a-z-]*\)"$/\1/p' selfhost/release.lmn | head -n 1)
[ "$own" = "$v" ] || die "selfhost/release.lmn says $own; set version() to \"$v\" in the release commit"
[ -s "$notes" ] || die "no release notes at $notes"
for t in docker cc curl shasum gh git tar python3 make gpg gpgv; do
  command -v "$t" >/dev/null || die "$t is not installed"
done
docker info >/dev/null 2>&1 || die "docker is not running"
sh dev/wasm/build.sh --probe >/dev/null || die "the wasm toolchain is missing (see dev/wasm/build.sh)"
gh auth status >/dev/null 2>&1 || die "gh is not signed in"
[ -n "${LIMEN_APT_KEY:-}" ] || die "set LIMEN_APT_KEY to the signing key's fingerprint (dev/release/apt-key.sh)"
sh dev/release/apt-key.sh --check "$LIMEN_APT_KEY" || die "LIMEN_APT_KEY cannot sign this release"
if gh release view "$tag" --repo "$tap" >/dev/null 2>&1; then
  if [ -n "$dry" ]; then echo "note: $tap already has a release $tag"
  else die "$tap already has a release $tag"; fi
fi
echo "ok: $tag at $(git rev-parse --short HEAD), notes in $notes"

# Start from nothing, so a failed build can't leave last time's file to upload.
mkdir -p "$out"
for f in $assets SHA256SUMS SHA256SUMS.asc; do rm -f "$out/$f"; done

step "the compiler as C"
sh dev/compiler-c.sh c "$out/limen-$v.c"
gzip -9 -n -f "$out/limen-$v.c"
step "linux (amd64, arm64)"
sh dev/release/linux.sh "$v"
step "macos (arm64)"
sh dev/release/macos.sh "$v"
step "wasm"
sh dev/release/wasm.sh "$v"

step "SHA256SUMS"
for f in $assets; do [ -s "$out/$f" ] || die "missing $out/$f"; done
# shellcheck disable=SC2086
(cd "$out" && shasum -a 256 $assets > SHA256SUMS.new && mv SHA256SUMS.new SHA256SUMS)
cat "$out/SHA256SUMS"
[ "$(wc -l < "$out/SHA256SUMS")" -eq 8 ] || die "SHA256SUMS should have 8 lines"
# Signed with the apt repository's key, so the checksums can be checked
# against the key users already trust: gpg --verify SHA256SUMS.asc SHA256SUMS
gpg --batch --yes --local-user "$LIMEN_APT_KEY" --armor --detach-sign \
  --output "$out/SHA256SUMS.asc" "$out/SHA256SUMS"
k=$(mktemp "${TMPDIR:-/tmp}/limen-key.XXXXXX")
gpg --batch --yes --export "$LIMEN_APT_KEY" > "$k"
gpgv --quiet --keyring "$k" "$out/SHA256SUMS.asc" "$out/SHA256SUMS" 2>/dev/null \
  || { rm -f "$k"; die "SHA256SUMS.asc does not verify"; }
rm -f "$k"
echo "ok: SHA256SUMS.asc"

step "macos binary"
# The same checks as the formula's test: run a program, build one natively.
d=$(mktemp -d)
trap 'rm -rf "$d"' EXIT
tar -C "$d" -xzf "$out/limen-$v-macos-arm64.tar.gz"
bin="$d/limen-$v/bin/limen"
[ -x "$bin" ] || die "the macOS tarball has no limen-$v/bin/limen"
cat > "$d/hello.lmn" <<'LMN'
fn main(root: Root) {
    root.stdout.print("hello, limen")
}
LMN
got=$(cd "$d" && "$bin" run --no-sandbox hello.lmn) || die "limen run failed"
[ "$got" = "hello, limen" ] || die "limen run printed: $got"
(cd "$d" && "$bin" build hello.lmn -o hello >/dev/null) || die "limen build failed"
got=$(cd "$d" && ./hello --no-sandbox) || die "the built program failed"
[ "$got" = "hello, limen" ] || die "the built program printed: $got"
echo "ok: run and build work"
[ -x "$d/limen-$v/bin/limen-lsp" ] || die "the macOS tarball has no limen-$v/bin/limen-lsp"
# limen, built from limen-$v.c.gz: it emits that C again, and checks,
# builds and runs a program
sh dev/compiler-c.sh check "$bin" "$out/limen-$v.c.gz" \
  || die "limen failed its check"

step "formula"
sha=$(cd "$out" && shasum -a 256 "limen-$v-macos-arm64.tar.gz" | cut -d' ' -f1)
url="https://github.com/$tap/releases/download/$tag/limen-$v-macos-arm64.tar.gz"
gh repo clone "$tap" "$d/tap" -- --quiet
f="$d/tap/Formula/limen.rb"
sed -e "s|^  url \".*\"|  url \"$url\"|" \
    -e "s|^  version \".*\"|  version \"$v\"|" \
    -e "s|^  sha256 \".*\"|  sha256 \"$sha\"|" "$f" > "$f.new"
mv "$f.new" "$f"
grep -q "^  url \"$url\"$" "$f" && grep -q "^  version \"$v\"$" "$f" && grep -q "^  sha256 \"$sha\"$" "$f" \
  || die "could not update url, version and sha256 in Formula/limen.rb"
if git -C "$d/tap" diff --quiet; then
  echo "the formula is already at $v"
  bump=
else
  git -C "$d/tap" --no-pager diff
  bump=1
fi

# The book is rebuilt now, before anything is published, so an example
# whose output this release changed stops the release here; it is pushed
# after the GitHub release.
step "book, checked"
sh dev/release/book.sh --dry-run "$v"

# The apt repository too: clone, index and sign it now, so a key or remote
# problem stops the release before anything is published.
step "apt repository, checked"
sh dev/release/apt.sh --dry-run "$v"

if [ -n "$dry" ]; then
  step "dry run: nothing uploaded or pushed"
  echo "would create $tap release $tag \"Limen $v\" with the 8 files, SHA256SUMS and SHA256SUMS.asc"
  echo "would push the apt repository with limen $v"
  if [ -n "$bump" ]; then echo "would push the formula change above"; fi
  exit 0
fi

step "github release"
# shellcheck disable=SC2086
(cd "$out" && gh release create "$tag" --repo "$tap" --title "Limen $v" \
  --notes-file "notes-$v.md" $assets SHA256SUMS SHA256SUMS.asc)
n=$(gh release view "$tag" --repo "$tap" --json assets --jq '.assets | length')
[ "$n" -eq 10 ] || die "the release has $n assets, expected 10"

if [ -n "$bump" ]; then
  step "push formula"
  git -C "$d/tap" commit -q -am "limen $v"
  git -C "$d/tap" push -q origin HEAD
fi

step "apt repository"
sh dev/release/apt.sh "$v"

step "book"
sh dev/release/book.sh "$v"

step "done: $tag released"
