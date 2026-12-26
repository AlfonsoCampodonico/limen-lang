#!/bin/sh
# The std `ui` module on UIKit, on a Mac: what test/ui.sh does with the to-do
# and the chart examples, through dev/ui/ios.sh. A program that fails must
# say so and have the status for it, though UIKit's loop never returns.
#   sh test/ui_ios.sh LIMEN
set -e
limen=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/work" "$tmp/else"
printf 'four\n- [x] five\n' > "$tmp/else/more.txt"
export UI_PICK="$tmp/else/more.txt;$tmp/else/copy.md;"
export UI_SHOT="$tmp/shot"
cd "$tmp/work"
# kills what does not end by itself
drive() { perl -e 'alarm 90; exec @ARGV' sh "$root/dev/ui/ios.sh" "$limen" "$@"; }
drive "$root/examples/todo_app.lmn" \
  "3000 tf0 one;3500 e;4000 tf0 two;4500 e;5000 xf0 three;6000 kk0;6300 s2;6400 s0;6500 b3;7000 m1;7500 m2;8000 m1;8500 m12;9000 m13;9500 q" --grant fs=. || { echo "ui_ios: the program failed"; exit 1; }
got=$(cat todo.json)
want='[{"text":"two","done":false},{"text":"three","done":false},{"text":"four","done":false},{"text":"five","done":true},{"text":"two","done":false},{"text":"three","done":false},{"text":"four","done":false},{"text":"five","done":true}]'
[ "$got" = "$want" ] || { echo "ui_ios: got $got"; echo "ui_ios: want $want"; exit 1; }
want=$(printf -- '- [ ] two\n- [ ] three\n- [ ] four\n- [x] five')
[ "$(cat ../else/copy.md)" = "$want" ] || { echo "ui_ios: the copy is"; cat ../else/copy.md; exit 1; }
picked=$(drive "$root/examples/chart_app.lmn" "1000 cd0 174 330;1500 q") || { echo "ui_ios: the chart failed"; exit 1; }
[ "$picked" = "Apr 281.10" ] || { echo "ui_ios: the click picked $picked"; exit 1; }
# sheets: two over the first, the lower one is let go, then the program ends
said=$(drive "$root/test/cli/ui-window-tests/two.lmn" "1000 cb0;2000 m1;3000 tf2 yo;4000 q1;5500 q") || { echo "ui_ios: the sheets failed"; exit 1; }
case $said in *yo*"open: [2]"*) ;; *) echo "ui_ios: the sheets left $said"; exit 1 ;; esac
# an editor, as in test/ui.sh
said=$(drive "$root/test/cli/ui-window-tests/write.lmn" "1000 te0 é one;1500 cb0;2000 te0 two;2500 ze0;3000 cb1;3500 ze0;4000 te0 new;4500 cb1;5000 q") || { echo "ui_ios: the editor failed"; exit 1; }
want=$(printf 'a.md 7 [é one**]\nb.md 3 [newB]')
[ "$said" = "$want" ] || { echo "ui_ios: the editor left $said"; exit 1; }
# a canvas, as in test/ui.sh: what a finger, the menu, both keyboards and the
# buttons over the phone's do
cells=$(drive "$root/examples/grid_app.lmn" "1500 cv0 60 30;2000 nv0 é;2600 tv0 yz;3000 ev0;3400 dv0 150 30;4200 jv0 .;4600 jv0 Tab;5000 uv0 0 100;5400 uv0 0 -100;5800 rv0 150 52;6400 iv0 0;7000 cv0 60 74;7400 gv0 60 74 150 74;7800 nv0 Backspace;8200 nv0 7;8800 nv0 Enter;9500 q") || { echo "ui_ios: the grid failed"; exit 1; }
want=$(printf 'A1 éyz\nA2 Food\nA3 7\nB1 1200.')
[ "$cells" = "$want" ] || { echo "ui_ios: the grid left $cells"; exit 1; }
# the field in the toolbar, the menu of a line and of a widget, and the buttons
# beside a line
said=$(drive "$root/test/cli/ui-window-tests/aside.lmn" "1000 F p;1600 rw0 1;2000 i Open pear;2500 Sw0 1 0-;2900 Sw0 0 0;3400 rl0;3800 i About this;4300 q") || { echo "ui_ios: the menus failed"; exit 1; }
[ "$said" = '["open pear", "keep pear", "drop apple", "about"] p' ] || { echo "ui_ios: the menus left $said"; exit 1; }
# a folder the user picks
mkdir -p "$tmp/pick/one"
echo no > "$tmp/pick/secret.txt"
ln -s ../secret.txt "$tmp/pick/one/out"
said=$(UI_PICK="$tmp/pick/one;" drive "$root/test/cli/ui-window-tests/folder_work.lmn" "1000 cb0;4000 q") || { echo "ui_ios: the folder failed"; exit 1; }
case $said in *"list a.txt,out,sub
out denied denied denied
read only denied
beside denied
at once 40 true") ;; *) echo "ui_ios: the folder said $said"; exit 1 ;; esac
# screens over each other: one that the program keeps comes back when the user
# leaves it; and the program is put aside
said=$(drive "$root/test/cli/ui-window-tests/stack.lmn" "1000 ww0 1;2000 b0;3000 y;4500 tf1 x;5000 y;6000 n1;6500 n0;7000 q") || { echo "ui_ios: the screens failed"; exit 1; }
[ "$said" = '["two"] [("two+", "x")] 1' ] || { echo "ui_ios: the screens left $said"; exit 1; }
cat > fails.lmn <<'P'
use ui

fn main(root: Root) -> Result[(), Str] {
    let n = ui.run(root.ui, "Fails", 0, channel(0), |n: Int| ui.Button("{n}", 1), |mut n: Int, m: Int| { n = n + m }).map_err(|e| "{e}")?
    Err("failed at {n}")
}
P
said=$(drive fails.lmn "1000 cb0;1500 q" 2>&1) && { echo "ui_ios: a program that fails has the status 0"; exit 1; }
case $said in *"failed at 1"*) ;; *) echo "ui_ios: a program that fails says $said"; exit 1 ;; esac
echo "ui_ios: ok"
