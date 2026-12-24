#!/bin/sh
# Build OpenSSL's static libraries for a target of `limen build --target`,
# with Zig's C compiler, as the archive the compiler downloads. It runs on
# Linux: it needs GNU tar, and on a Mac Zig does not take the iOS headers.
#   sh dev/openssl/build.sh TARGET [DIR]
# writes DIR/openssl-VERSION-BUILD-TARGET.tar.gz (DIR is _build/openssl unless given) and
# prints its sha256, the TARGET= line of
# dev/openssl/openssl.txt. The same source and Zig give the same bytes: no
# time, path or user name of this build gets into them.
#
# A new version: change version=, source= (from the .sha256 beside OpenSSL's
# release) and the targets' lines in openssl.txt, or raise build= when only
# how it is built changes. In a pull request .github/workflows/openssl.yml
# builds each target and checks its line; on main it publishes them.
set -e
cd "$(dirname "$0")/../.."
[ $# -ge 1 ] || { echo "usage: build.sh TARGET [DIR]" >&2; exit 2; }
target=$1
out=${2:-_build/openssl}
field() { sed -n "s/^$1=//p" dev/openssl/openssl.txt; }
sha256() {
  if command -v sha256sum > /dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1
  else shasum -a 256 "$1" | cut -d' ' -f1; fi
}
case $target in
  linux-arm64) triple=aarch64-linux-musl conf=linux-aarch64 ;;
  linux-x86_64) triple=x86_64-linux-musl conf=linux-x86_64 ;;
  linux-arm64-gnu) triple=aarch64-linux-gnu.2.28 conf=linux-aarch64 ;;
  linux-x86_64-gnu) triple=x86_64-linux-gnu.2.28 conf=linux-x86_64 ;;
  macos-arm64) triple=aarch64-macos conf=darwin64-arm64 ;;
  ios-simulator) triple=aarch64-ios.17.0-simulator conf=darwin64-arm64 ;;
  *) echo "build.sh: no OpenSSL for $target" >&2; exit 2 ;;
esac
version=$(field version)
[ "$(zig version)" = "$(field zig)" ] || { echo "build.sh: needs Zig $(field zig), not $(zig version)" >&2; exit 1; }
mkdir -p "$out"
out=$(cd "$out" && pwd)
src=$out/openssl-$version.tar.gz
if [ ! -f "$src" ]; then
  curl -fsSL --retry 3 -o "$src.$target" "https://github.com/openssl/openssl/releases/download/openssl-$version/openssl-$version.tar.gz"
  mv "$src.$target" "$src"
fi
[ "$(sha256 "$src")" = "$(field source)" ] || { echo "build.sh: $src is not the source openssl.txt names" >&2; exit 1; }
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
tar -xzf "$src" -C "$tmp"
# the build date OpenSSL reports, and every file's time
SOURCE_DATE_EPOCH=1700000000
LC_ALL=C
export SOURCE_DATE_EPOCH LC_ALL
cc="zig cc -target $triple"
if [ "$target" = ios-simulator ]; then
  # Zig has the C library's headers of macOS, which are iOS's too. They are
  # in a command of its own, since OpenSSL writes down how it was compiled,
  # and where Zig is differs from machine to machine.
  headers=$(zig env | sed -n 's/.*lib_dir *[=:] *"\(.*\)".*/\1/p')/libc/include/any-darwin-any
  [ -f "$headers/stdio.h" ] || { echo "build.sh: Zig has no headers at $headers" >&2; exit 1; }
  mkdir "$tmp/bin"
  printf '#!/bin/sh\nexec zig cc -target %s -isystem "%s" "$@"\n' "$triple" "$headers" > "$tmp/bin/ios-cc"
  chmod +x "$tmp/bin/ios-cc"
  PATH=$tmp/bin:$PATH
  export PATH
  cc=ios-cc
fi
(
  cd "$tmp/openssl-$version"
  # certificates are looked for in /etc/ssl (limen_tls.h knows the other
  # places); nothing else of OpenSSL's is read from the disk
  CC="$cc -g0 -fno-sanitize=undefined" AR="zig ar" RANLIB="zig ranlib" \
    perl ./Configure "$conf" no-shared no-tests no-apps no-docs no-legacy no-engine no-module \
    --prefix=/usr --openssldir=/etc/ssl --libdir=lib
  make -j"$(getconf _NPROCESSORS_ONLN)" build_libs
  make install_dev DESTDIR="$tmp/got"
) > "$out/$target.log" 2>&1 || { tail -30 "$out/$target.log" >&2; exit 1; }
d=$tmp/openssl
mkdir -p "$d/lib"
cp -R "$tmp/got/usr/include" "$d/include"
cp "$tmp/got/usr/lib/libssl.a" "$tmp/got/usr/lib/libcrypto.a" "$d/lib/"
cp "$tmp/openssl-$version/LICENSE.txt" "$d/"
find "$d" -type d -exec chmod 755 {} +
find "$d" -type f -exec chmod 644 {} +
tar=$out/openssl-$version-$(field build)-$target.tar
tar --sort=name --mtime=@$SOURCE_DATE_EPOCH --owner=0 --group=0 --numeric-owner --format=ustar \
  -cf "$tar" -C "$d" LICENSE.txt include lib
gzip -9 -n -f "$tar"
echo "$target=$(sha256 "$tar.gz")"
