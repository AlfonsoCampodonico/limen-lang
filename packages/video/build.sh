#!/bin/sh
# Builds the C half into build/, where LIBRARY_PATH has to point. On Linux it
# takes a C compiler, pkg-config, and these, as Debian names them:
#   libavformat-dev libavcodec-dev libavutil-dev libswscale-dev
set -e
cd "$(dirname "$0")"
mkdir -p build
case "$(uname)" in
Linux)
  cc -O2 -Wall -Wextra -fPIC -shared -Wl,-soname,"$PWD/build/libvideo.so" -o build/libvideo.so lib/video_ffmpeg.c \
    $(pkg-config --cflags --libs libavformat libavcodec libavutil libswscale) -lm -lpthread
  ;;
*)
  echo "video: Linux only so far" >&2
  exit 1
  ;;
esac
