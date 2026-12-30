#!/bin/sh
# Run a program that uses the std `ui` module with its window worked by a
# script, and take pictures of it.
#   sh dev/ui/drive.sh LIMEN PROGRAM.lmn "STEPS" [ARGS...]
# The steps are drive_gtk.c's; pictures go to $UI_SHOT-0.png and on
# (_build/ui/shot-0.png). On Linux it needs a Wayland session; without one,
#   weston --backend=headless-backend.so --socket=wayland-9 &
#   WAYLAND_DISPLAY=wayland-9 sh dev/ui/drive.sh ...
# On macOS UI_BEHIND=1 keeps the window behind the others, without the keys,
# and UI_LOOK=dark or light is what it is in.
set -e
here=$(cd "$(dirname "$0")" && pwd)
[ $# -ge 3 ] || { sed -n 2,11p "$0" >&2; exit 2; }
limen=$1 program=$2 UI_SCRIPT=$3
shift 3
out=$here/../../_build/ui
mkdir -p "$out"
: "${UI_SHOT:=$out/shot}"
export UI_SCRIPT UI_SHOT
"$limen" build --emit-c "$program" -o "$out/program" > /dev/null
case "$(uname -s)" in
  Darwin)
    ${CC:-clang} -g -w -fobjc-arc -c "$here/drive_mac.m" -o "$out/drive.o"
    libs="-framework AppKit -framework QuartzCore -framework ImageIO -framework UniformTypeIdentifiers -framework AudioToolbox -framework CoreMedia -framework CoreVideo -framework VideoToolbox" ;;
  *)
    ${CC:-cc} -g -w $(pkg-config --cflags gtk4) -c "$here/drive_gtk.c" -o "$out/drive.o"
    libs=$(pkg-config --libs gtk4) ;;
esac
${CC:-cc} -O1 -fwrapv -fexceptions -w -o "$out/program" "$out/program.c" "$out/drive.o" $libs -lm
exec "$out/program" --grant ui=window --grant ui=files --grant ui=clipboard "$@"
