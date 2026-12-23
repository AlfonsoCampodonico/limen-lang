#!/bin/sh
# Screen readers, on Linux: the to-do example, built as anyone would and
# inside the sandbox, is read and worked over the accessibility bus by a
# small screen reader (ui_reader.c), and the helper that stands between the
# two lets a program do no more than that. test/ui.sh runs it, where there
# is a Wayland session, on a D-Bus of its own:
#   dbus-run-session -- sh test/ui_reader.sh LIMEN
set -e
limen=$1
root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
app=
trap 'kill $app 2>/dev/null || true; rm -rf "$tmp"' EXIT
fail() { echo "ui: $*"; exit 1; }
${CC:-cc} -w -o "$tmp/reader" "$root/test/ui_reader.c" $(pkg-config --cflags --libs gio-2.0)
"$limen" build --dev "$root/examples/todo_app.lmn" -o "$tmp/todo"
mkdir "$tmp/work"
cd "$tmp/work"
echo '[{"text":"two","done":false},{"text":"three","done":true}]' > todo.json
"$tmp/todo" --grant ui=window --grant ui=files --grant fs=. 2> "$tmp/err" &
app=$!
# the window may still be filling
i=0
until timeout 30 "$tmp/reader" tree > "$tmp/tree" && grep -q "label: 1 to do" "$tmp/tree"; do
  i=$((i + 1))
  [ $i -lt 50 ] || { cat "$tmp/tree" "$tmp/err"; fail "the window is not read"; }
  sleep 0.2
done
# what GTK calls a window's role: an application's, or in newer ones a window's
for want in "^application: todo" "(application|window): To do" "menu item: File" "check *box: three" "button: Clear done"; do
  grep -qE "$want" "$tmp/tree" || { cat "$tmp/tree"; fail "no $want"; }
done
[ "$(timeout 30 "$tmp/reader" press "Clear done")" = told ] || fail "a press by the reader changed nothing"
i=0
until [ "$(cat todo.json)" = '[{"text":"two","done":false}]' ]; do
  i=$((i + 1))
  [ $i -lt 50 ] || fail "after the reader's press: $(cat todo.json)"
  sleep 0.1
done
# GTK says so when it does not reach the reader; fontconfig's word on its
# cache, which the sandbox does not let it write, is no matter
if grep -i "accessib\|a11y\|at-spi\|dbus" "$tmp/err"; then fail "it complained"; fi
timeout 60 "$tmp/reader" refused "$tmp/todo" > "$tmp/got"
cat > "$tmp/want" <<'END'
the registry's events: let through
its own window: let through
another's window: refused
who is there: refused
the windows there are: refused
another program: refused
a key press: refused
the keys pressed: refused
others' events: refused
others' messages: refused
all messages: refused
a name: refused
END
diff "$tmp/want" "$tmp/got" || fail "what the helper lets through"
