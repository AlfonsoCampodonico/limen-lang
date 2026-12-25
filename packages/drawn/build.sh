#!/bin/sh
# Builds the Objective-C half into build/, where LIBRARY_PATH has to point:
#   LIBRARY_PATH=build limen build demo.lmn -o build/demo
set -e
cd "$(dirname "$0")"
[ "$(uname)" = Darwin ] || { echo "drawn: macOS only" >&2; exit 1; }
mkdir -p build
clang -O2 -Wall -Wextra -fobjc-arc -dynamiclib -install_name "$PWD/build/libdrawn.dylib" -o build/libdrawn.dylib lib/drawn_mac.m \
  -framework AppKit -framework Carbon -framework Metal -framework QuartzCore -framework CoreText -framework ImageIO -framework CoreGraphics
