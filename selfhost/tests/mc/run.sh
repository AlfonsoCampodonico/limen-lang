#!/bin/sh
# Build a program with the debug backend (selfhost/mcbuild.lmn), then run it
# and compare with the C dev build's run: same output, same exit status.
#   sh selfhost/tests/mc/run.sh LIMEN FILE [ARGS...]
set -e
here=$(cd "$(dirname "$0")" && pwd)
top=$(cd "$here/../../.." && pwd)
limen=$1
f=$(cd "$(dirname "$2")" && pwd)/$(basename "$2")
shift 2
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
rel() { echo "$1" | cut -c2-; }
"$limen" run "$top/selfhost/mcbuild.lmn" --grant fs=/ -- "$(rel "$(dirname "$f")")" "$(basename "$f")" "$(rel "$dir")" > "$dir/build.txt" || { cat "$dir/build.txt"; exit 1; }
cc -c -O0 -g -w -fwrapv -ffp-contract=off -fexceptions -o "$dir/side.o" "$dir/side.c"
cc -o "$dir/prog" "$dir/native.o" "$dir/side.o" -lm -lpthread
set +e
"$dir/prog" "$@" > "$dir/native.txt" 2>&1
echo "exit $?" >> "$dir/native.txt"
"$limen" build --dev "$f" -o "$dir/c" > /dev/null 2>&1
"$dir/c" "$@" > "$dir/c.txt" 2>&1
echo "exit $?" >> "$dir/c.txt"
# panics name the file as the build was given it
sed "s|$(dirname "$f")/||g" "$dir/c.txt" > "$dir/c2.txt" && mv "$dir/c2.txt" "$dir/c.txt"
set -e
if cmp -s "$dir/native.txt" "$dir/c.txt"; then
  echo "mc: $(basename "$f"): same ($(cat "$dir/build.txt"))"
else
  echo "mc: $(basename "$f"): DIFFERENT ($(cat "$dir/build.txt"))"
  diff "$dir/c.txt" "$dir/native.txt" | head -20
  exit 1
fi
