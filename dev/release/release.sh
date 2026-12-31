#!/bin/sh
# Cut a release from the checked-out commit:
#   dev/release/release.sh --prepare 0.9.0  build and check everything
#   dev/release/release.sh --prepare 0.9.0 --run 123456
#                                           the same, with the files that run
#                                           of packages.yml built
#   dev/release/release.sh 0.9.0            publish it
#
# --run takes the built files from GitHub: the run has to be of this commit
# and to have passed, tests of the packages included. Then Docker and the
# wasm toolchain are not needed, and limen is not compiled here: its macOS
# package has to emit the run's C from this checkout, and builds the book.
#
# --prepare uploads and pushes nothing (--dry-run is its old name), so it can
# run before anyone has decided to release. It leaves the files in
# dist-release/, the book's commit in dist-release/book, and
# dist-release/ready-0.9.0, which says what commit they are of. Publishing
# then takes those files as they are, checked against their signed sums, so
# what goes out is what was built and tested (dev/release/test.sh). Without
# them, or with those of another commit, it prepares first.
#
# Publishing needs the tag v0.9.0 checked out with a clean tree; preparing
# needs only the clean tree. Both need the release notes in
# dist-release/notes-0.9.0.md, which may still change in between (the book,
# which holds them, is then built again).
#
# Preparing writes the self-hosted compiler as one C file
# (bootstrap/build.sh --c, limen-0.9.0.c.gz). From it, at the same time, it
# builds limen for Linux (linux.sh, Docker) and for macOS (macos.sh; and, for
# one release, limen-lsp beside it, a script that runs `limen lsp`), and then
# the playground's wasm (wasm.sh) and the book (book.sh). It writes one
# SHA256SUMS over the eight built files, signed as SHA256SUMS.asc, and runs
# the macOS binaries. Publishing creates the GitHub release on the Homebrew
# tap, bumps the tap's formula, adds the .debs to the signed apt repository
# (apt.sh), and pushes the book.
#
# Needs a C compiler and, to build the files here, docker (running) and the
# wasm toolchain (dev/wasm/build.sh); python3, gh signed in, git push access to the tap,
# the apt repository and the book, and LIMEN_APT_KEY: the fingerprint of the
# signing key, in this machine's GnuPG keyring (dev/release/apt-key.sh).
set -e
cd "$(dirname "$0")/../.."

dry=
case "$1" in --prepare|--dry-run|-n) dry=1; shift ;; esac
v="${1:?usage: dev/release/release.sh [--prepare] VERSION [--run RUN]}"
run=
case "${2:-}" in
  "") ;;
  --run) run="${3:?--run takes the number of a run of packages.yml}" ;;
  *) echo "release.sh: no option $2" >&2; exit 2 ;;
esac
case "$run" in *[!0-9]*) echo "release.sh: $run is not a run's number" >&2; exit 2 ;; esac
case "$v" in v*) echo "release.sh: give the version without the v ($v)" >&2; exit 2 ;; esac
tag="v$v"
tap=AlfonsoCampodonico/homebrew-limen
lang=AlfonsoCampodonico/limen-lang
out=dist-release
notes="$out/notes-$v.md"
assets="limen-$v-linux-amd64.tar.gz limen-$v-linux-arm64.tar.gz limen-$v-macos-arm64.tar.gz
limen_${v}_amd64.deb limen_${v}_arm64.deb limen-$v.wasm.gz wasi-$v.mjs limen-$v.c.gz"

die() { echo "release.sh: $*" >&2; exit 1; }
began=$(date +%s)
step() { printf '\n== %s (%s s)\n' "$*" "$(( $(date +%s) - began ))"; }
ready="$out/ready-$v"
head=$(git rev-parse HEAD)

d=$(mktemp -d)
jobs=
stop() {
  for p in $jobs; do
    pkill -TERM -P "$p" 2>/dev/null || true
    kill "$p" 2>/dev/null || true
  done
}
trap 'stop; rm -rf "${d:?}"' EXIT
trap 'exit 130' INT TERM

# start NAME CMD...: run CMD beside the others, its output in log-NAME
start() {
  name=$1
  shift
  rm -f "${d:?}/${name:?}.status"
  ( t=$(date +%s); r=0; "$@" > "$out/log-$name" 2>&1 < /dev/null || r=$?
    echo "$(( $(date +%s) - t ))" > "$d/$name.time"; echo "$r" > "$d/$name.status" ) &
  eval "pid_$name=$!"
  jobs="$jobs $!"
}
# finish NAME: wait for it, and stop the release if it failed
finish() {
  eval "p=\$pid_$1"
  # shellcheck disable=SC2154
  wait "$p" 2>/dev/null || true
  if [ "$(cat "$d/$1.status" 2>/dev/null)" = 0 ]; then echo "ok: $1, $(cat "$d/$1.time") s"
  else tail -n 40 "$out/log-$1" >&2; die "$1 failed; all it printed is in $out/log-$1"; fi
}

step "checks"
if [ -z "$dry" ] || git rev-parse -q --verify "refs/tags/$tag" >/dev/null; then
  git rev-parse -q --verify "refs/tags/$tag" >/dev/null || die "no tag $tag; tag the release commit first"
  [ "$head" = "$(git rev-parse "$tag^{commit}")" ] || die "HEAD is not $tag; run: git checkout $tag"
fi
git diff --quiet HEAD -- || die "the tree has uncommitted changes to tracked files"
# `limen --version` and limen.toml's `limen = "1.2"` go by this
own=$(sed -n 's/^    "\([0-9][0-9.a-z-]*\)"$/\1/p' selfhost/release.lmn | head -n 1)
[ "$own" = "$v" ] || die "selfhost/release.lmn says $own; set version() to \"$v\" in the release commit"
[ -s "$notes" ] || die "no release notes at $notes"
for t in cc curl shasum gh git tar python3 make gpg gpgv; do
  command -v "$t" >/dev/null || die "$t is not installed"
done
gh auth status >/dev/null 2>&1 || die "gh is not signed in"
[ -n "${LIMEN_APT_KEY:-}" ] || die "set LIMEN_APT_KEY to the signing key's fingerprint (dev/release/apt-key.sh)"
sh dev/release/apt-key.sh --check "$LIMEN_APT_KEY" || die "LIMEN_APT_KEY cannot sign this release"
if gh release view "$tag" --repo "$tap" >/dev/null 2>&1; then
  if [ -n "$dry" ]; then echo "note: $tap already has a release $tag"
  else die "$tap already has a release $tag"; fi
fi
echo "ok: $v at $(git rev-parse --short HEAD), notes in $notes"
sh dev/release/test.sh --passed

key=$d/key.gpg
gpg --batch --yes --export "$LIMEN_APT_KEY" > "$key"
signed() { gpgv --quiet --keyring "$key" "$out/SHA256SUMS.asc" "$out/SHA256SUMS" 2>/dev/null; }

# Whether dist-release/ holds this commit's files, as they were checked
prepared() {
  [ -s "$ready" ] && [ "$(cat "$ready")" = "$head" ] || return 1
  [ "$(wc -l < "$out/SHA256SUMS")" -eq 8 ] || return 1
  for f in $assets; do grep -q "  $f\$" "$out/SHA256SUMS" || return 1; done
  signed && (cd "$out" && shasum -a 256 -c SHA256SUMS > /dev/null 2>&1)
}

# What only a build on this machine needs, asked before anything is built.
can_build() {
  command -v docker >/dev/null || die "docker is not installed"
  docker info >/dev/null 2>&1 || die "docker is not running"
  sh dev/wasm/build.sh --probe >/dev/null || die "the wasm toolchain is missing (see dev/wasm/build.sh)"
}

# The files as run $run of packages.yml built them, and its limen as
# _build/limen, which the book is built with.
fetch() {
  step "the files of run $run"
  got=$(gh run view "$run" --repo "$lang" --json workflowName,headSha,status,conclusion \
    --jq '[.workflowName, .headSha, .status, .conclusion] | join(" ")') || die "no run $run"
  [ "$got" = "packages $head completed success" ] || die "run $run is \"$got\", not one of packages that passed at $head"
  gh run download "$run" --repo "$lang" --dir "$d/run" --pattern 'release-*'
  for f in $assets; do
    set -- "$d"/run/*/"$f"
    [ $# -eq 1 ] && [ -s "$1" ] || die "run $run has no $f"
    cp "$1" "$out/$f"
  done
  cat "$d"/run/release-tested-*/tested >> "$out/tested"
  cmp -s "$out/wasi-$v.mjs" dev/wasm/wasi.mjs || die "wasi-$v.mjs is not dev/wasm/wasi.mjs"
  mkdir -p _build/wasm
  tar -xzOf "$out/limen-$v-macos-arm64.tar.gz" "limen-$v/bin/limen" > _build/limen.new
  chmod +x _build/limen.new
  mv _build/limen.new _build/limen
  gzip -dc "$out/limen-$v.c.gz" > _build/limen.c
  gzip -dc "$out/limen-$v.wasm.gz" > _build/wasm/limen.wasm
  shasum -a 256 < _build/limen.c > _build/wasm/of
}

prepare() {

if [ -z "$run" ]; then can_build; fi

# Start from nothing, so a failed build can't leave last time's file to upload.
mkdir -p "$out"
rm -f "${ready:?}"
for f in $assets SHA256SUMS SHA256SUMS.asc; do rm -f "${out:?}/${f:?}"; done

linux=
if [ -n "$run" ]; then
fetch
else
step "the compiler as C"
sh bootstrap/build.sh --c "$out/limen-$v.c"
gzip -9 -n -f "$out/limen-$v.c"

# One compile of that C takes minutes on one core, so every platform's runs
# at once. The macOS one is also the limen that builds the wasm and the book.
step "linux (amd64, arm64) and macos (arm64)"
# Each takes over 4 GB: a Docker with less than two of them need (its own
# machine, on a Mac) builds one Linux after the other.
if [ "$(docker info --format '{{.MemTotal}}')" -ge 11000000000 ]; then
  start arm64 sh dev/release/linux.sh "$v" arm64
  start amd64 sh dev/release/linux.sh "$v" amd64
  linux="arm64 amd64"
else
  echo "note: Docker has under 11 GB of memory, so the two Linux builds take turns"
  start linux sh dev/release/linux.sh "$v"
  linux=linux
fi
start macos sh dev/release/macos.sh "$v"
finish macos
fi

step "macos binary"
# The same checks as the formula's test: run a program, build one natively.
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
# builds and runs a program.
step "wasm, book"
start fixedpoint sh dev/compiler-c.sh check "$bin" "$out/limen-$v.c.gz"
if [ -z "$run" ]; then start wasm sh dev/release/wasm.sh "$v"; fi
finish fixedpoint
if [ -z "$run" ]; then finish wasm; fi
# An example of the book whose output this release changed stops it here,
# before anything is published.
start book sh dev/release/book.sh --prepare "$v"
for j in $linux; do finish "$j"; done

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
signed || die "SHA256SUMS.asc does not verify"
echo "ok: SHA256SUMS.asc"

# The apt repository too: clone, index and sign it now, so a key or remote
# problem stops the release before anything is published.
step "apt repository, checked"
sh dev/release/apt.sh --dry-run "$v"
finish book
tail -n 40 "$out/log-book"
echo "$head" > "$ready"
}

if [ -z "$dry" ] && prepared; then
  echo "ok: the files of this commit are prepared, and match their signed sums"
else
  prepare
fi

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

if [ -n "$dry" ]; then
  step "prepared: nothing uploaded or pushed"
  echo "dev/release/release.sh $v will:"
  echo "  create $tap release $tag \"Limen $v\" with the 8 files, SHA256SUMS and SHA256SUMS.asc"
  if [ -n "$bump" ]; then echo "  push the formula change above"; fi
  echo "  push the apt repository with limen $v"
  echo "  push the book's commit in $out/book"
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

step "apt repository, book"
start apt sh dev/release/apt.sh "$v"
start book sh dev/release/book.sh "$v"
# both are waited for, so one that fails does not stop the other halfway
# shellcheck disable=SC2154
wait "$pid_apt" "$pid_book" || true
finish apt
finish book

step "done: $tag released"
