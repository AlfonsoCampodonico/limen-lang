#!/bin/sh
# Screen readers and the `drawn` package, on Linux: its sign-in example,
# inside the sandbox, is read and worked over the accessibility bus by a small
# screen reader (ui_reader.c).
#   dbus-run-session -- xvfb-run sh test/drawn_reader.sh LIMEN
# It needs what packages/drawn/build.sh does, GLib's development files,
# at-spi2-core, xvfb and a font.
set -e
limen=$1
root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
app=
trap 'kill $app 2>/dev/null || true; rm -rf "$tmp"' EXIT
fail() { echo "drawn: $*"; exit 1; }
${CC:-cc} -w -o "$tmp/reader" "$root/test/ui_reader.c" $(pkg-config --cflags --libs gio-2.0)
sh "$root/packages/drawn/build.sh"
LIBRARY_PATH="$root/packages/drawn/build" "$limen" build --dev "$root/packages/drawn/signin.lmn" -o "$tmp/signin"
"$tmp/signin" --grant ui=window --grant foreign=drawn 2> "$tmp/err" &
app=$!
# reads until the window shows a line
shows() {
  i=0
  until timeout 30 "$tmp/reader" tree > "$tmp/tree" && grep -qx " *$1" "$tmp/tree"; do
    i=$((i + 1))
    [ $i -lt 50 ] || { cat "$tmp/tree" "$tmp/err"; fail "no $1"; }
    sleep 0.2
  done
}
for want in "application: signin" "frame: Sign in" "entry: Name" "password text: Password" "push button: Sign in"; do shows "$want"; done
[ "$(timeout 30 "$tmp/reader" press "Sign in")" = told ] || fail "a press by the reader changed nothing"
shows "label: Who is it?"
kill $app
echo "drawn: a screen reader reads it and presses a button"
