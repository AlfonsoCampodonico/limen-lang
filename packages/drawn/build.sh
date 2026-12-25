#!/bin/sh
# Builds the Objective-C half into build/, where LIBRARY_PATH has to point:
#   LIBRARY_PATH=build limen build demo.lmn -o build/demo
set -e
cd "$(dirname "$0")"
[ "$(uname)" = Darwin ] || { echo "drawn: macOS only" >&2; exit 1; }
mkdir -p build
# the shader compiled ahead when Xcode's Metal compiler is here: the window
# opens sooner. Without it, the program compiles it each time it starts.
compiled=0
cp lib/drawn.metal build/shader
if xcrun metal -O2 -o build/shader.metallib lib/drawn.metal 2> /dev/null; then
  compiled=1
  cp build/shader.metallib build/shader
fi
{
  echo "#define SHADER_COMPILED $compiled"
  (cd build && xxd -i shader) | sed 's/unsigned char shader/static const unsigned char shader_data/; s/unsigned int shader_len/static const unsigned int shader_data_len/'
} > build/shader.h
clang -O2 -Wall -Wextra -fobjc-arc -dynamiclib -Ibuild -install_name "$PWD/build/libdrawn.dylib" -o build/libdrawn.dylib lib/drawn_mac.m \
  -framework AppKit -framework Carbon -framework Metal -framework QuartzCore -framework CoreText -framework ImageIO -framework CoreGraphics
