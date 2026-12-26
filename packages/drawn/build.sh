#!/bin/sh
# Builds the C or Objective-C half into build/, where LIBRARY_PATH has to point:
#   LIBRARY_PATH=build limen build demo.lmn -o build/demo
#
# On Linux it takes a C compiler, pkg-config, and these, as Debian names them:
#   libx11-dev libxrandr-dev libgl-dev libfontconfig-dev libfreetype-dev
#   libharfbuzz-dev libjpeg-dev libpng-dev libdbus-1-dev
set -e
cd "$(dirname "$0")"
mkdir -p build
case "$(uname)" in
Darwin)
  # the shader compiled ahead when Xcode's Metal compiler is here: the window
  # opens sooner. Without it, the program compiles it each time it starts.
  compiled=0
  cp lib/drawn.metal build/shader
  # (xcrun looks only in the tools xcode-select chose, often the Command Line
  # Tools, which have no Metal compiler)
  metal() { xcrun metal -O2 -o build/shader.metallib lib/drawn.metal 2> /dev/null; }
  if metal || DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer metal; then
    compiled=1
    cp build/shader.metallib build/shader
  fi
  {
    echo "#define SHADER_COMPILED $compiled"
    (cd build && xxd -i shader) | sed 's/unsigned char shader/static const unsigned char shader_data/; s/unsigned int shader_len/static const unsigned int shader_data_len/'
  } > build/shader.h
  clang -O2 -Wall -Wextra -fobjc-arc -dynamiclib -Ibuild -install_name "$PWD/build/libdrawn.dylib" -o build/libdrawn.dylib lib/drawn_mac.m \
    -framework AppKit -framework Carbon -framework Metal -framework QuartzCore -framework CoreText -framework ImageIO -framework CoreGraphics
  ;;
Linux)
  libs="x11 xrandr gl fontconfig freetype2 harfbuzz libjpeg libpng dbus-1"
  cc -O2 -Wall -Wextra -fPIC -shared -Wl,-soname,"$PWD/build/libdrawn.so" -o build/libdrawn.so lib/drawn_linux.c lib/drawn_reader.c \
    $(pkg-config --cflags --libs $libs) -lm -lpthread
  ;;
*)
  echo "drawn: macOS and Linux only" >&2
  exit 1
  ;;
esac
