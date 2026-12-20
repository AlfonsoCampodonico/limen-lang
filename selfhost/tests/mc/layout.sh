#!/bin/sh
# The debug backend's type layouts (selfhost/layout.lmn) against the C
# compiler's: selfhost/mclayout.lmn prints static assertions for every
# composite type a program uses, which must hold in the program's C.
#   sh selfhost/tests/mc/layout.sh [LIMEN] [FILE...]
set -e
here=$(cd "$(dirname "$0")" && pwd)
top=$(cd "$here/../../.." && pwd)
limen=${1:-limen}
[ $# -gt 0 ] && shift
[ $# -gt 0 ] || set -- "$here/layout.lmn"
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
for f in "$@"; do
  f=$(cd "$(dirname "$f")" && pwd)/$(basename "$f")
  "$limen" build --emit-c "$f" -o "$dir/p" > /dev/null
  "$limen" run "$top/selfhost/mclayout.lmn" --grant fs=/:ro -- "$(dirname "$f" | cut -c2-)" "$(basename "$f")" >> "$dir/p.c"
  cc -fsyntax-only -w "$dir/p.c"
  echo "layout: $(basename "$f"): $(grep -c _Static_assert "$dir/p.c") checks hold"
done
