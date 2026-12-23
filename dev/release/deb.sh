#!/bin/sh
# Inside the release container: package limen as a .deb (and a tarball)
# for this architecture into /out: limen built from /out/limen-VERSION.c.gz
# (the compiler written in Limen, as C) with only cc, and, for one release,
# limen-lsp: a script that runs `limen lsp`, for editors set up with it.
# VERSION comes from the env.
set -e
arch=$(dpkg --print-architecture)
v="${VERSION:?set VERSION}"
root=/tmp/pkg
rm -rf "$root" && mkdir -p "$root/DEBIAN" "$root/usr/bin" "$root/usr/share/doc/limen"
install -m 0755 /src/dev/release/limen-lsp "$root/usr/bin/limen-lsp"
sh /src/dev/compiler-c.sh bin "/out/limen-$v.c.gz" "$root/usr/bin/limen"
strip "$root/usr/bin/limen" || true
# without it, programs that use TLS need a C compiler and OpenSSL's headers
grep -q -a 'LIMEN-PREBUILT-TLS-1 [0-9a-z]* [0-9]' "$root/usr/bin/limen" \
  || { echo "deb.sh: limen lacks the compiled runtime of TLS programs" >&2; exit 1; }
cat > "$root/usr/share/doc/limen/copyright" <<COPY
Format: https://www.debian.org/doc/packaging-manuals/copyright-format/1.0/
Upstream-Name: limen
Source: https://limen-lang.org

Files: *
Copyright: 2026 Alfonso Campodonico
License: MIT or Apache-2.0
 Either license, at your option. The full texts are in
 /usr/share/doc/limen/LICENSE-MIT and /usr/share/doc/limen/LICENSE-APACHE.
COPY
cp /src/LICENSE-MIT /src/LICENSE-APACHE "$root/usr/share/doc/limen/"
cat > "$root/usr/share/doc/limen/README" <<DOC
Limen $v: a small compiled language where code can only do what it was
handed. The book: https://book.limen-lang.org
DOC
size=$(du -sk "$root/usr" | cut -f1)
cat > "$root/DEBIAN/control" <<CTL
Package: limen
Version: $v
Architecture: $arch
Maintainer: Limen <hello@limen-lang.org>
Installed-Size: $size
Depends: libc6 (>= 2.35), libssl3, gcc | clang, libc6-dev
Recommends: libsqlite3-dev, libssl-dev
Section: devel
Priority: optional
Homepage: https://limen-lang.org
Description: small compiled language where I/O needs a capability
 Limen code can only reach files, the network, the clock and other
 programs through capabilities it was handed. Release builds go through a C
 compiler.
CTL
# xz, not Ubuntu's zstd: apt_index.py reads it with any Python 3
dpkg-deb -Zxz --build --root-owner-group "$root" "/out/limen_${v}_${arch}.deb"
mkdir -p "/tmp/limen-$v/bin" && cp "$root/usr/bin/limen" "$root/usr/bin/limen-lsp" "/tmp/limen-$v/bin/" && cp /src/LICENSE-MIT /src/LICENSE-APACHE "/tmp/limen-$v/"
tar -C /tmp -czf "/out/limen-$v-linux-$arch.tar.gz" "limen-$v"
ls -la /out
