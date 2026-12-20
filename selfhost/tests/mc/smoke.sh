#!/bin/sh
# The debug backend's encoder and ELF writer, end to end: selfhost/mcsmoke.lmn
# writes an object by hand, cc links it with smoke.c, and the program's
# output must be expected.txt. Linux x86-64 only.
#   sh selfhost/tests/mc/smoke.sh [LIMEN]
set -e
here=$(cd "$(dirname "$0")" && pwd)
limen=${1:-limen}
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
(cd "$here/../.." && "$limen" run mcsmoke.lmn --grant fs="$dir" -- smoke.o)
cc -o "$dir/smoke" "$here/smoke.c" "$dir/smoke.o"
"$dir/smoke" > "$dir/out.txt"
diff "$here/expected.txt" "$dir/out.txt"
echo "mc smoke: ok"
