#!/bin/sh
# The std `ui` module in a real window: the to-do example, built with the
# platform's toolkit and worked by a script (dev/ui/drive.sh) inside the
# sandbox, must leave the list it was given. Two items of it come from a file
# outside the folder the program was granted, picked in the platform's dialog,
# and a copy goes to another; the last dialog is cancelled. Then the list is copied
# and pasted, which leaves it twice. The examples' own tests too.
#   sh test/ui.sh LIMEN
# On Linux it needs GTK 4's development files, weston, whose headless
# backend is the Wayland session, and dbus and at-spi2-core for the screen
# reader's part (test/ui_reader.sh) and the style's (test/ui_style.sh).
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
mkdir "$tmp/work" "$tmp/else"
printf 'four\n- [x] five\n' > "$tmp/else/more.txt"
export UI_PICK="$tmp/else/more.txt;$tmp/else/copy.md;"
cd "$tmp/work"
( sleep 60; kill $$ ) > /dev/null 2>&1 &
clock=$!
sh "$root/dev/ui/drive.sh" "$limen" "$root/examples/todo_app.lmn" \
  "3000 tf0 one;3500 e;4000 tf0 two;4500 e;5000 xf0 three;6000 kk0;6300 s2;6400 s0;6500 b3;7000 m1;7500 m2;8000 m1;8500 m12;9000 m13;9500 q" --grant fs=. || { echo "ui: the program failed"; exit 1; }
kill $clock 2>/dev/null || true
got=$(cat todo.json)
want='[{"text":"two","done":false},{"text":"three","done":false},{"text":"four","done":false},{"text":"five","done":true},{"text":"two","done":false},{"text":"three","done":false},{"text":"four","done":false},{"text":"five","done":true}]'
[ "$got" = "$want" ] || { echo "ui: got $got"; echo "ui: want $want"; exit 1; }
want=$(printf -- '- [ ] two\n- [ ] three\n- [ ] four\n- [x] five')
[ "$(cat ../else/copy.md)" = "$want" ] || { echo "ui: the copy is"; cat ../else/copy.md; exit 1; }
# a click in a drawing, which stands in the middle of its place
picked=$(sh "$root/dev/ui/drive.sh" "$limen" "$root/examples/chart_app.lmn" "1000 cd0 340 200;1500 q") || { echo "ui: the chart failed"; exit 1; }
[ "$picked" = "Apr 281.10" ] || { echo "ui: the click picked $picked"; exit 1; }
# a grid: type in a cell, in its field, drag, scroll, and use its own menu,
# which is shown for the cell the other button went down in
cells=$(sh "$root/dev/ui/drive.sh" "$limen" "$root/examples/grid_app.lmn" "1000 cv0 60 30;1200 nv0 é;1400 tv0 yz;1600 nv0 Enter;1800 nv0 S-Down;2000 nv0 Backspace;2200 uv0 0 100;2400 uv0 0 -100;2600 rv0 150 30;3000 iv0 0;3400 gv0 60 30 60 60;3600 nv0 Tab;3800 nv0 7;4000 nv0 Enter;4500 q") || { echo "ui: the grid failed"; exit 1; }
want=$(printf 'A1 éyz\nB1 7\nB2 431.50\nB3 18')
[ "$cells" = "$want" ] || { echo "ui: the cells are $cells"; exit 1; }
# what a screen reader finds on a canvas, presses and goes to; where another
# program has asked for it before, the first look finds all of it too
if [ "$(uname -s)" = Darwin ]; then
  said=$(sh "$root/dev/ui/drive.sh" "$limen" "$root/test/cli/ui-window-tests/spoken.lmn" "1000 pv0;1500 pv0;2000 pv0 1;2200 pv0 2;2400 pv0 3 at;3000 q") || { echo "ui: the reader failed"; exit 1; }
  said=$(printf '%s\n' "$said" | awk '!had[$0]++')
  want=$(printf 'AXHeading A title= 10 10 80 20\nAXLink a link= 10 40 80 20\nAXCheckBox a box=0 10 70 80 20\nAXStaticText =some text 10 400 80 20\nlistened reached 2 reached 3 sought 4 true')
  [ "$said" = "$want" ] || { echo "ui: the reader found $said"; exit 1; }
fi
# the pointer with no button down, once the board asks for it: over the drawing,
# on a button of the board's, over it again and outside
said=$(sh "$root/dev/ui/drive.sh" "$limen" "$root/test/cli/ui-window-tests/hover.lmn" "1000 hv0 5 5;1200 cv0 10 10;1400 hv0 20 30;1600 hv0 130 10;1800 hv0 40 41;2000 hv0;2200 hv0;2500 q") || { echo "ui: the pointer failed"; exit 1; }
[ "$said" = "20,30 gone 40,41 gone" ] || { echo "ui: the pointer said $said"; exit 1; }
# an editor: what is typed, what the program changes in it, undone, and another
# text, which has nothing to undo; and the bar beside what is selected
said=$(sh "$root/dev/ui/drive.sh" "$limen" "$root/test/cli/ui-window-tests/write.lmn" "1000 te0 é one;1500 cb0;2000 te0 two;2500 ze0;3000 cb1;3500 ze0;4000 te0 new;4500 cb1;5000 he0 0 3;5500 j0;6000 q") || { echo "ui: the editor failed"; exit 1; }
want=$(printf 'a.md 5 [*é o*ne**]\nb.md 3 [newB]')
[ "$said" = "$want" ] || { echo "ui: the editor left $said"; exit 1; }
# keys with Control for a field that takes them, as the characters terminals
# make of them: Control-A, Control-C and Control-[, not one it does not take
if [ "$(uname -s)" = Linux ]; then
  said=$(sh "$root/dev/ui/drive.sh" "$limen" "$root/test/cli/ui-window-tests/control.lmn" "1000 nv0 C-a;1300 nv0 C-c;1600 nv0 C-v;1900 nv0 C-bracketleft;2200 nv0 C-Up;2500 nv0 c;3000 q" 2> /dev/null) || { echo "ui: the keys with Control failed"; exit 1; }
  [ "$said" = "1 3 27 85!" ] || { echo "ui: the keys with Control are $said"; exit 1; }
fi
# a page, which has signs that are not seen and pictures among what is typed
said=$(sh "$root/dev/ui/drive.sh" "$limen" "$root/test/cli/ui-window-tests/page.lmn" "1000 he0 8 8;1500 te0 é;2000 he0 24 24;2500 te0 x;3000 ze0;3500 he0 14 15;4000 q") || { echo "ui: the page failed"; exit 1; }
want=$(printf '16 17 [] [# é one\né\n- two\nsome *bold* words]')
[ "$said" = "$want" ] || { echo "ui: the page left $said"; exit 1; }
# what is offered at the caret, chosen with the keys, and given up
said=$(sh "$root/dev/ui/drive.sh" "$limen" "$root/test/cli/ui-window-tests/offers.lmn" "1000 te0 /;1500 a Down;2000 a Enter;2500 te0 one;3000 q") || { echo "ui: the offers failed"; exit 1; }
[ "$said" = "5 false [- one]" ] || { echo "ui: the offers left $said"; exit 1; }
said=$(sh "$root/dev/ui/drive.sh" "$limen" "$root/test/cli/ui-window-tests/offers.lmn" "1000 te0 /;1500 a Escape;2000 q") || { echo "ui: the offers failed"; exit 1; }
[ "$said" = "1 true [/]" ] || { echo "ui: the offers given up left $said"; exit 1; }
# a picture that is pasted, then the same as a file outside the sandbox, which
# another program has put on the driver's clipboard, dropped before it
if [ "$(uname -s)" = Darwin ]; then
  printf 'iVBORw0KGgoAAAANSUhEUgAAAAIAAAABCAYAAAD0In+KAAAADklEQVR4nGP4z8AAQv8BD/kD/YURmXYAAAAASUVORK5CYII=' | base64 -D > "$tmp/else/dot.png"
  given() { osascript -l JavaScript -e "ObjC.import('AppKit'); const b = \$.NSPasteboard.pasteboardWithName('limen-ui-drive'); b.clearContents; b.writeObjects(\$([\$.NSURL.fileURLWithPath('$1')]))" > /dev/null; }
  said=$(sh "$root/dev/ui/drive.sh" "$limen" "$root/test/cli/ui-window-tests/given.lmn" "1000 te0 ab;1500 he0 1 1;2000 ve0 picture;3500 q") || { echo "ui: the pasted picture failed"; exit 1; }
  [ "$said" = "2 [a#b] picture.png 40x30 " ] || { echo "ui: the pasted picture left $said"; exit 1; }
  # macOS lets the program into what some programs put there, osascript as the
  # Finder, and then nobody is asked; from others the user says yes, then no
  cat > "$tmp/put.m" <<'M'
#import <AppKit/AppKit.h>
int main(int n, char **a) {
  NSPasteboard *b = [NSPasteboard pasteboardWithName:@"limen-ui-drive"];
  [b clearContents];
  return n == 2 && [b writeObjects:@[[NSURL fileURLWithPath:@(a[1])]]] ? 0 : 1;
}
M
  ${CC:-clang} -fobjc-arc "$tmp/put.m" -framework AppKit -o "$tmp/put"
  for way in "given yes|1 [#ab] dot.png 2x1 " "$tmp/put yes|1 [#ab] dot.png 2x1 " "$tmp/put |0 [ab] "; do
    how=${way%%|*}
    ${how% *} "$tmp/else/dot.png"
    said=$(UI_PICK="${how##* }" sh "$root/dev/ui/drive.sh" "$limen" "$root/test/cli/ui-window-tests/given.lmn" "1000 te0 ab;2000 de0;4500 q") || { echo "ui: the dropped file failed"; exit 1; }
    [ "$said" = "${way#*|}" ] || { echo "ui: the dropped file left $said"; exit 1; }
  done
  # the last part of a text put after its first, by its grip
  said=$(sh "$root/dev/ui/drive.sh" "$limen" "$root/test/cli/ui-window-tests/parts.lmn" "1000 ge0 20;1500 ge0 75 25;3000 q") || { echo "ui: the parts failed"; exit 1; }
  [ "$said" = '["+one\nfour\ntwo\nthree"] false' ] || { echo "ui: the parts are $said"; exit 1; }
else
  # on Linux the user is asked for each file: yes, then no
  printf 'iVBORw0KGgoAAAANSUhEUgAAAAIAAAABCAYAAAD0In+KAAAADklEQVR4nGP4z8AAQv8BD/kD/YURmXYAAAAASUVORK5CYII=' | base64 -d > "$tmp/else/dot.png"
  for way in "|1000 te0 ab;1500 he0 1 1;2000 ve0 picture;3000 q|2 [a#b] picture.png 40x30 " \
    "yes|1000 te0 ab;2000 de0 $tmp/else/dot.png;3500 q|1 [#ab] dot.png 2x1 " "|1000 te0 ab;2000 ve0 $tmp/else/dot.png;3500 q|2 [ab] "; do
    steps=${way#*|}
    said=$(UI_PICK="${way%%|*}" sh "$root/dev/ui/drive.sh" "$limen" "$root/test/cli/ui-window-tests/given.lmn" "${steps%|*}") || { echo "ui: the given files failed"; exit 1; }
    [ "$said" = "${steps##*|}" ] || { echo "ui: the given files left $said"; exit 1; }
  done
  # the parts of a text by hand: the first folded and the last put after it
  said=$(sh "$root/dev/ui/drive.sh" "$limen" "$root/test/cli/ui-window-tests/parts.lmn" "1000 ge0 20 f;1500 ge0 75 25;3000 q") || { echo "ui: the parts failed"; exit 1; }
  [ "$said" = '["+one\nfour\ntwo\nthree"] true' ] || { echo "ui: the parts are $said"; exit 1; }
  # a font of the program's own, under a name that no installed one has
  mkdir "$tmp/font"
  fc-match -f '%{file}' 'DejaVu Sans Mono:fontformat=TrueType' > "$tmp/font/at"
  name=$(fc-match -f '%{family[0]}' 'DejaVu Sans Mono:fontformat=TrueType')
  perl -0777 -pe 'BEGIN { $n = shift; $m = $n; $m =~ s/^../Zq/; $w = join "", map "\0$_", split //, $n; $v = join "", map "\0$_", split //, $m } s/\Q$w\E/$v/g; s/\Q$n\E/$m/g' "$name" "$(cat "$tmp/font/at")" > "$tmp/font/own.ttf"
  said=$(sh "$root/dev/ui/drive.sh" "$limen" "$root/test/cli/ui-window-tests/font.lmn" "1000 L;1500 q" --grant "fs=$tmp/font" -- own.ttf) || { echo "ui: the font failed"; exit 1; }
  case $said in
    *"not a font"*"Zq${name#??} "*) ;;
    *) echo "ui: the font is $said"; exit 1 ;;
  esac
fi
# a film and its sound, by the system's decoders, which Linux has none of here
said=$(sh "$root/dev/ui/drive.sh" "$limen" "$root/test/cli/ui-window-tests/film.lmn" "4000 q") || { echo "ui: the film failed"; exit 1; }
if [ "$(uname -s)" = Darwin ]; then want="true true false 10 pictures, 10 tenths of a second at 44100"
else want="ui: this system has no decoder for a film in avc1.64000a"; fi
[ "$said" = "$want" ] || { echo "ui: the film left $said"; exit 1; }
# screens over each other, of which the last is in the window, and a button to
# go back: the program keeps the one that has no note yet
said=$(sh "$root/dev/ui/drive.sh" "$limen" "$root/test/cli/ui-window-tests/stack.lmn" "1000 ww0 1;1500 b2;2000 b0;2500 tf0 x;3000 b0;3500 q") || { echo "ui: the screens failed"; exit 1; }
[ "$said" = '["two"] [("two+", "x")] 0' ] || { echo "ui: the screens left $said"; exit 1; }
# the field over the sidebar: the second of what it finds, and the first
for way in "f Down;1900 f Down;2300 f Enter|peach" "f Enter|pear"; do
  said=$(sh "$root/dev/ui/drive.sh" "$limen" "$root/test/cli/ui-window-tests/seek.lmn" "1000 m1;1300 f pea;1600 ${way%|*};2700 te0 x;3200 q") || { echo "ui: the search failed"; exit 1; }
  [ "$said" = "${way#*|} 1 [] [x]" ] || { echo "ui: the search left $said"; exit 1; }
done
# names written in the sidebar: a new place's, one that is refused and asked for
# again, and one given up; and the ways to see the window
said=$(sh "$root/dev/ui/drive.sh" "$limen" "$root/test/cli/ui-window-tests/name.lmn" "1000 b0;1500 y pears;2000 b0;2500 y pears;3000 y figs;3500 b0;4000 y;4500 b3;5000 b4;5500 q") || { echo "ui: the names failed"; exit 1; }
want=$(printf 'way 1\nfruit\npears\nfigs\nnew')
[ "$said" = "$want" ] || { echo "ui: the names are $said"; exit 1; }
# a section pressed to put its places away and back, and the menus of a place
# and of the section
# (which only the script for macOS brings up)
if [ "$(uname -s)" = Darwin ]; then steps="2000 s2;2500 l2;3000 li0;3500 l1;4000 li3;4500 l0;5000 li0;5200 bFavorite" want='true 2 ["June", "June too", "new"] true'
else steps="2000 s2;2500 s0" want='false 2 ["May", "June"] false'; fi
said=$(sh "$root/dev/ui/drive.sh" "$limen" "$root/test/cli/ui-window-tests/places.lmn" "1000 s0;1500 s0;$steps;5500 q") || { echo "ui: the places failed"; exit 1; }
[ "$said" = "$want" ] || { echo "ui: the places are $said"; exit 1; }
# buttons of the toolbar that have their words beside their pictures: the last
# is off, and what is in a menu is chosen on macOS
if [ "$(uname -s)" = Darwin ]; then steps="1000 bFind Anything;1300 bFavorite;1600 bwork;2000 bFind Anything;2300 bFavorite;2600 bFavorite;2800 bmoon" want="moon true 2"
else steps="1000 b0;1300 b1;1600 b0;1900 b1;2200 b1" want="home true 2"; fi
said=$(sh "$root/dev/ui/drive.sh" "$limen" "$root/test/cli/ui-window-tests/worded.lmn" "$steps;3000 q") || { echo "ui: the worded buttons failed"; exit 1; }
[ "$said" = "$want" ] || { echo "ui: the worded buttons left $said"; exit 1; }
# the field in the toolbar, a line's menu, one around a widget, and the buttons
# beside a line, which on Linux are in its menu
if [ "$(uname -s)" = Darwin ]; then steps="2500 Sw0 1 0-;2900 Sw0 0 0" want='["open pear", "keep pear", "drop apple", "about"] p'
else steps="2500 rw0 1;2700 i 3;2900 rw0 0;3100 i 1" want='["open pear", "keep pear", "drop apple", "about"] p'; fi
said=$(sh "$root/dev/ui/drive.sh" "$limen" "$root/test/cli/ui-window-tests/aside.lmn" "1000 F p;1600 rw0 1;2000 i 0;$steps;3400 rl0;3800 i 0;4300 q") || { echo "ui: the menus failed"; exit 1; }
[ "$said" = "$want" ] || { echo "ui: the menus left $said"; exit 1; }
# a line's menu and a widget's, whose lines move while they are open: what was
# chosen is found by its words, unless two lines say them by then
said=$(sh "$root/dev/ui/drive.sh" "$limen" "$root/test/cli/ui-window-tests/moved.lmn" "1000 rw0 0;1500 cb0;2000 i 1;2500 rl0;3000 cb0;3500 i 1;4000 rw0 0;4500 cb1;5000 i 2;5500 q") || { echo "ui: the moved menus failed"; exit 1; }
[ "$said" = '["two", "one"] of 9' ] || { echo "ui: the moved menus left $said"; exit 1; }
# folders the user picks while the sandbox is on: one, one by a note in it, and
# none. Linux's dialog for notes takes no folder
mkdir -p "$tmp/pick/one" "$tmp/pick/two"
touch "$tmp/pick/beside.md" "$tmp/pick/two/a.md"
one="$tmp/pick/one;"
[ "$(uname -s)" = Darwin ] || one=
said=$(UI_PICK="$one$tmp/pick/two/a.md;;" sh "$root/dev/ui/drive.sh" "$limen" "$root/test/cli/ui-window-tests/folder.lmn" "1000 cb0;2500 cb0;4000 cb0;5000 q") || { echo "ui: the folders failed"; exit 1; }
if [ -n "$one" ]; then want=$(printf -- '- true written false\na.md true written false\nnothing')
else want=$(printf 'a.md true written false\nnothing\nnothing'); fi
[ "$said" = "$want" ] || { echo "ui: the folders said $said"; exit 1; }
[ "$(cat "$tmp/pick/two/new.md")" = written ] || { echo "ui: nothing in the picked folder"; exit 1; }
# and in a later run, for a program that may: the last one first, none that is
# gone, and nothing for another program or without the grant
kept() { HOME="$tmp/home" XDG_STATE_HOME="$tmp/home/state" UI_PICK="$1" sh "$root/dev/ui/drive.sh" "$limen" "$root/test/cli/ui-window-tests/recent.lmn" "$2" --grant ui=recent; }
mkdir -p "$tmp/home" "$tmp/pick/gone"
echo a > "$tmp/pick/one/a.md"
said=$(kept "$tmp/pick/one;$tmp/pick/gone;" "1000 cb0;2500 cb0;4000 q") || { echo "ui: the folders to keep failed"; exit 1; }
[ "$said" = "$(printf '[]\nfalse\npicked one\npicked gone')" ] || { echo "ui: the folders to keep said $said"; exit 1; }
rmdir "$tmp/pick/gone"
said=$(kept "" "1000 cb2;2000 cb1;3000 q") || { echo "ui: the kept folders failed"; exit 1; }
[ "$said" = "$(printf '["gone", "one"]\nfalse\none a\n\nno gone')" ] || { echo "ui: the kept folders said $said"; exit 1; }
said=$(kept "" "1000 cb2;2000 q") || { echo "ui: the folders still kept failed"; exit 1; }
[ "$said" = "$(printf '["one"]\nfalse\ntrue []')" ] || { echo "ui: the folders still kept said $said"; exit 1; }
# all that can be done in one, which on Linux the helper does
mkdir "$tmp/pick/three"
echo no > "$tmp/pick/secret.txt"
ln -s ../secret.txt "$tmp/pick/three/out"
said=$(UI_PICK="$tmp/pick/three;" sh "$root/dev/ui/drive.sh" "$limen" "$root/test/cli/ui-window-tests/folder_work.lmn" "1000 cb0;4000 q") || { echo "ui: the work in a folder failed"; exit 1; }
want='write ok
append ok
read one two
again ok three
make_dir ok failed
copy ok three
rename ok
under ok c.txt,d.txt
executable ok
remove ok failed
list a.txt,out,sub
out denied denied denied
read only denied
beside denied
at once 40 true'
[ "$said" = "$want" ] || { echo "ui: the work in a folder said $said"; exit 1; }
# printed, given up, and something that is no PDF: macOS prints to a file here,
# and Linux has no printer, so there it is given up too
said=$(UI_PICK="$tmp/else/printed.pdf;" sh "$root/dev/ui/drive.sh" "$limen" "$root/test/cli/ui-window-tests/print.lmn" "1000 cb0;3000 cb0;5000 cb1;6500 q") || { echo "ui: the printing failed"; exit 1; }
if [ "$(uname -s)" = Darwin ]; then
  [ "$said" = "$(printf 'true\nfalse\nfailed')" ] || { echo "ui: the printing said $said"; exit 1; }
  [ "$(head -c 5 "$tmp/else/printed.pdf")" = "%PDF-" ] || { echo "ui: nothing was printed"; exit 1; }
else
  [ "$(printf '%s\n' "$said" | head -n 2)" = "$(printf 'false\nfalse')" ] || { echo "ui: the printing said $said"; exit 1; }
fi
# views made at random, one after another
[ -z "$weston" ] || sh "$root/test/ui_random.sh" "$limen"
# screen readers and the desktop's style, each over a D-Bus session of its own
if [ -n "$weston" ]; then
  dbus-run-session -- sh "$root/test/ui_reader.sh" "$limen" 2> "$tmp/bus.log" || { cat "$tmp/bus.log"; exit 1; }
  dbus-run-session -- sh "$root/test/ui_style.sh" "$limen" 2> "$tmp/bus.log" || { cat "$tmp/bus.log"; exit 1; }
fi
# the examples' own tests, which open no window
for p in todo_app chart_app grid_app pods; do
  "$limen" test "$root/examples/$p.lmn" || exit 1
done
echo "ui: ok"
