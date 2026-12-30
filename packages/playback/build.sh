#!/bin/sh
# Builds the C or Objective-C half into build/, where LIBRARY_PATH has to point.
# On macOS it takes the Command Line Tools. On Linux nothing plays yet.
set -e
cd "$(dirname "$0")"
mkdir -p build
case "$(uname)" in
Darwin)
  clang -O2 -Wall -Wextra -Wno-deprecated-declarations -fobjc-arc -dynamiclib -install_name "$PWD/build/libplayback.dylib" -o build/libplayback.dylib lib/playback_mac.m \
    -framework AppKit -framework AVFoundation -framework CoreMedia -framework QuartzCore -framework CoreGraphics
  ;;
*)
  cc -O2 -Wall -Wextra -fPIC -shared -Wl,-soname,"$PWD/build/libplayback.so" -o build/libplayback.so lib/playback_none.c
  ;;
esac
