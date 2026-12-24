#!/bin/sh
# Builds the C or Objective-C half into build/, where LIBRARY_PATH has to
# point: `LIBRARY_PATH=build limen run hello.lmn ...`
set -e
cd "$(dirname "$0")"
mkdir -p build
if [ "$(uname)" = Darwin ]; then
  clang -O2 -Wall -Wextra -fobjc-arc -dynamiclib -install_name "$PWD/build/libdrawn.dylib" -o build/libdrawn.dylib lib/drawn_mac.m \
    -framework AppKit -framework Metal -framework QuartzCore -framework CoreText -framework CoreGraphics
else
  # shellcheck disable=SC2046
  ${CC:-cc} -O2 -Wall -Wextra -fPIC -shared -Wl,-soname,"$PWD/build/libdrawn.so" -o build/libdrawn.so lib/drawn_linux.c $(pkg-config --cflags --libs freetype2) -lm
fi
