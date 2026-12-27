#!/bin/sh
# Build the macOS release (Apple silicon) into dist-release/.
#   dev/release/macos.sh 0.3.1
# bin/limen, the compiler written in Limen, is built from
# dist-release/limen-VERSION.c.gz (written by release.sh) with only cc, as
# _build/limen, which the wasm and the book are then built with
# (bootstrap/build.sh finds it up to date) and which is used as it is when it
# was built from that same C already; it
# links no OpenSSL (native programs that use TLS need it installed).
# bin/limen-lsp, for one release, is a script that runs `limen lsp`.
set -e
cd "$(dirname "$0")/../.."
v="${1:?version}"
c="dist-release/limen-$v.c.gz"
[ -s "$c" ] || { echo "macos.sh: no $c; write it first: sh dev/compiler-c.sh c dist-release/limen-$v.c && gzip -9 -n dist-release/limen-$v.c" >&2; exit 1; }
d=$(mktemp -d)
mkdir -p "$d/limen-$v/bin" dist-release
if ! [ -x _build/limen ] || ! [ -f _build/limen.c ] || ! gzip -dc "$c" | cmp -s - _build/limen.c; then
  mkdir -p _build
  rm -f _build/limen _build/limen.c
  sh dev/compiler-c.sh bin "$c" _build/limen
  gzip -dc "$c" > _build/limen.c
fi
cp _build/limen "$d/limen-$v/bin/limen"
strip "$d/limen-$v/bin/limen"
# without it, programs that use TLS need clang
grep -q -a 'LIMEN-PREBUILT-TLS-1 [0-9a-z]* [0-9]' "$d/limen-$v/bin/limen" \
  || { echo "macos.sh: limen lacks the compiled runtime of TLS programs (is Homebrew's openssl@3 installed?)" >&2; exit 1; }
if otool -L "$d/limen-$v/bin/limen" | grep -q -i ssl; then
  echo "macos.sh: limen links OpenSSL" >&2; exit 1
fi
install -m 0755 dev/release/limen-lsp "$d/limen-$v/bin/limen-lsp"
cp LICENSE-MIT LICENSE-APACHE "$d/limen-$v/"
tar -C "$d" -czf "dist-release/limen-$v-macos-arm64.tar.gz" "limen-$v"
rm -rf "$d"
ls -la "dist-release/limen-$v-macos-arm64.tar.gz"
