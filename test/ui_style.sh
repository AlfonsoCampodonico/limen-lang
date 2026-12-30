#!/bin/sh
# The desktop's style, on Linux: a window inside the sandbox has the light or
# dark style and the font of the desktop, and changes with them. test/ui.sh
# runs it, where there is a Wayland session, on a D-Bus of its own:
#   dbus-run-session -- sh test/ui_style.sh LIMEN
set -e
limen=$1
root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
desk=
trap 'kill $desk 2>/dev/null || true; rm -rf "$tmp"' EXIT
${CC:-cc} -w -o "$tmp/desk" "$root/test/ui_style.c" $(pkg-config --cflags --libs gio-2.0)
"$tmp/desk" > "$tmp/said" &
desk=$!
i=0
until [ -s "$tmp/said" ]; do
  i=$((i + 1))
  [ $i -lt 100 ] || { echo "ui: no bus for the style"; exit 1; }
  sleep 0.1
done
sh "$root/dev/ui/drive.sh" "$limen" "$root/examples/chart_app.lmn" "10 l;20 p;2000 l;2200 p;2300 q" > "$tmp/got"
printf 'light, Sans 14\ndark, Sans 14\n' > "$tmp/want"
diff "$tmp/want" "$tmp/got" || { echo "ui: the window's style is not the desktop's"; exit 1; }
# and a canvas is told
said=$(sh "$root/dev/ui/drive.sh" "$limen" "$root/test/cli/ui-window-tests/style.lmn" "2300 q")
[ "$said" = "sized dark" ] || { echo "ui: a canvas heard of the style: $said"; exit 1; }
