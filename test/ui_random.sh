#!/bin/sh
# Views of the std `ui` module made at random (dev/ui/random.lmn), one after
# another in a real window while things are done in it at random: the last one
# must look as it does in a window that shows no other, and GTK must have
# nothing to say.
#   sh test/ui_random.sh LIMEN [FIRST LAST]    the seeds, 1 to 16
# It needs a Wayland session; test/ui.sh, which runs it, starts one.
set -e
root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export UI_SHOT="$tmp/shot"
sh "$root/dev/ui/drive.sh" "$1" "$root/dev/ui/random.lmn" "500 q" -- 1 1 > /dev/null
one() {
  UI_SCRIPT="500 Z 150 $1;2000 D;2100 q" "$root/_build/ui/program" --grant ui=window --grant ui=files --grant ui=clipboard -- 30 "$1" 2>&1 | sort > "$tmp/$1.many"
  UI_SCRIPT="1000 D;1100 q" "$root/_build/ui/program" --grant ui=window --grant ui=files --grant ui=clipboard -- 30 "$1" last 2>&1 | sort > "$tmp/$1.last"
}
first=${2:-1} last=${3:-16}
i=$first
while [ "$i" -le "$last" ]; do
  for k in 0 1 2 3; do [ $((i + k)) -gt "$last" ] || one $((i + k)) & done
  wait
  i=$((i + 4))
done
i=$first
while [ "$i" -le "$last" ]; do
  if [ ! -s "$tmp/$i.last" ] || ! diff "$tmp/$i.many" "$tmp/$i.last" || grep -E 'CRITICAL|WARNING' "$tmp/$i.last"; then
    echo "ui: the view that seed $i ends with is not what it is alone"
    exit 1
  fi
  i=$((i + 1))
done
