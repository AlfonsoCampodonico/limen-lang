#!/bin/sh
# The std `ui` module in a real window: the to-do example, built with the
# platform's toolkit and worked by a script (dev/ui/drive.sh) inside the
# sandbox, must leave the list it was given. The examples' own tests too.
#   sh test/ui.sh LIMEN
# On Linux it needs GTK 4's development files and weston, whose headless
# backend is the Wayland session.
set -e
limen=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'kill $weston 2>/dev/null || true; rm -rf "$tmp"' EXIT
weston=
if [ "$(uname -s)" = Linux ]; then
  mkdir -m 700 "$tmp/run"
  export XDG_RUNTIME_DIR="$tmp/run" WAYLAND_DISPLAY=limen-ui GSK_RENDERER=cairo
  weston --backend=headless-backend.so --socket=limen-ui --idle-time=0 > "$tmp/weston.log" 2>&1 &
  weston=$!
  i=0
  until [ -S "$XDG_RUNTIME_DIR/limen-ui" ]; do
    i=$((i + 1))
    [ $i -lt 100 ] || { echo "ui: weston did not start"; cat "$tmp/weston.log"; exit 1; }
    sleep 0.1
  done
fi
cd "$tmp"
( sleep 60; kill $$ 2>/dev/null ) &
clock=$!
sh "$root/dev/ui/drive.sh" "$limen" "$root/examples/todo_app.lmn" \
  "3000 tf0 one;3500 e;4000 tf0 two;4500 e;5000 tf0 three;5500 e;6000 kk0;6500 cb1;7500 q" --grant fs=. || { echo "ui: the program failed"; exit 1; }
kill $clock 2>/dev/null || true
got=$(cat todo.json)
want='[{"text":"two","done":false},{"text":"three","done":false}]'
[ "$got" = "$want" ] || { echo "ui: got $got"; echo "ui: want $want"; exit 1; }
# the examples' own tests, which open no window
for p in todo_app pods; do
  "$limen" test "$root/examples/$p.lmn" || exit 1
done
echo "ui: ok"
