#!/bin/sh
# Build `limen` from the C seed: a C compiler is all it takes.
#   sh bootstrap/build.sh [OUT]     OUT is _build/limen unless given
#   sh bootstrap/build.sh --c OUT.c only the C, at the fixed point: what a
#                                   release builds every platform from, at once
#
# The seed (bootstrap/seed.txt) is the self-hosted compiler
# (selfhost/limen.lmn) as one C file, from an earlier commit. It is
# downloaded once, checked against its sha256 (the C's) and kept in _build/seed/, with
# the seed built from it (quickly, -O0: it only runs a few times). Then:
#   the newest compiler emits selfhost/limen.lmn as C; when that is the C it
#   was built from, the compiler reproduces itself (the fixed point), and
#   OUT is built from that C with dev/compiler-c.sh bin (-O3, -DLIMEN_TOOL);
#   otherwise that C is built (-O0) and becomes the newest compiler.
# A seed older than the code generator takes two rounds; three without a
# fixed point is an error. OUT.c is the C OUT was built from, and OUT must
# emit it again.
#
# When OUT already emits OUT.c from selfhost/ as it is, OUT is up to date
# and nothing is built.
#
#   LIMEN_SEED=FILE   use this copy of the seed (.c.gz) instead of
#                     downloading it; its C's sha256 is checked all the same
#   CC                the C compiler (cc)
set -e
cd "$(dirname "$0")/.."
only=
if [ "$1" = --c ]; then
  only=${2:?usage: bootstrap/build.sh --c OUT.c}
  shift 2
  mkdir -p "$(dirname "$only")"
fi
out=${1:-_build/limen}
case "$out" in /*) ;; *) out=$PWD/$out ;; esac
mkdir -p "$(dirname "$out")" _build/seed

# the compiler runs in full every time, and leaves no cache behind
LIMEN_STAMP=off
LIMEN_CACHE=off
export LIMEN_STAMP LIMEN_CACHE
# the -O0 compilers of the rounds use far more stack than the one that is kept
LIMEN_STACK_KB=${LIMEN_STACK_KB:-65536}
export LIMEN_STACK_KB

field() { sed -n "s/^$1=//p" bootstrap/seed.txt; }
seed=$(field seed)
url=$(field url)
sum=$(field sha256)
[ -n "$seed" ] && [ -n "$url" ] && [ -n "$sum" ] || { echo "bootstrap: bootstrap/seed.txt needs seed=, url= and sha256=" >&2; exit 1; }

sha256() {
  if command -v sha256sum > /dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1
  else shasum -a 256 "$1" | cut -d' ' -f1; fi
}
step() { printf '%-52s' "$1"; start=$(date +%s); }
done_() { echo "$(( $(date +%s) - start )) s"; }
# emit BIN C: BIN writes selfhost/limen.lmn as C to C (C ends in .c)
emit() { "$1" build --emit-c selfhost/limen.lmn -o "${2%.c}" > /dev/null; }

if [ -x "$out" ] && [ -f "$out.c" ]; then
  tmp=$(mktemp -d "$PWD/_build/bootstrap.XXXXXX")
  trap 'rm -rf "$tmp"' EXIT
  if emit "$out" "$tmp/now.c" 2> /dev/null && cmp -s "$tmp/now.c" "$out.c"; then
    if [ -n "$only" ]; then cp "$tmp/now.c" "$only"; fi
    echo "bootstrap: $out is up to date"
    exit 0
  fi
  rm -rf "$tmp"
  trap - EXIT
fi

gz=_build/seed/limen-seed-$seed.c.gz
bin=_build/seed/seed-$seed
if [ ! -x "$bin" ]; then
  if [ -n "$LIMEN_SEED" ]; then
    cp "$LIMEN_SEED" "$gz.part"
  else
    step "seed $seed: download"
    curl -fsSL --retry 3 -o "$gz.part" "$url"
    done_
  fi
  # the sha256 is the C's, so the seed is the same whatever gzip packed it
  gzip -dc "$gz.part" > "$bin.c.part"
  got=$(sha256 "$bin.c.part")
  if [ "$got" != "$sum" ]; then
    rm -f "$gz.part" "$bin.c.part"
    echo "bootstrap: the seed's C has sha256 $got, not $sum (bootstrap/seed.txt)" >&2
    exit 1
  fi
  mv "$gz.part" "$gz"
  mv "$bin.c.part" "$bin.c"
  step "seed $seed: cc -O0"
  PREBUILT=no OPT=-O0 sh dev/compiler-c.sh bin "$bin.c" "$bin.part" > /dev/null
  mv "$bin.part" "$bin"
  done_
fi

tmp=$(mktemp -d "$PWD/_build/bootstrap.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
# cur: the newest compiler; from: the C it was built from
cur=$bin
from=$bin.c
round=1
while :; do
  step "round $round: emit selfhost/limen.lmn as C"
  emit "$cur" "$tmp/c$round.c"
  done_
  if cmp -s "$tmp/c$round.c" "$from"; then
    break
  fi
  if [ "$round" -ge 3 ]; then
    echo "bootstrap: no fixed point after $round rounds" >&2
    exit 1
  fi
  step "round $round: cc -O0"
  # a seed from before names had two `_` may call a variable `ts_32`, which is
  # a macro in Apple's headers
  awk '{ print } /^#include <mach\/mach.h>$/ { print "#undef ts_32\n#undef ts_64" }' \
    "$tmp/c$round.c" > "$tmp/r$round.c"
  PREBUILT=no OPT=-O0 sh dev/compiler-c.sh bin "$tmp/r$round.c" "$tmp/stage$round" > /dev/null
  done_
  cur=$tmp/stage$round
  from=$tmp/c$round.c
  round=$((round + 1))
done
echo "fixed point: the compiler emits the C it was built from ($(wc -l < "$from" | tr -d ' ') lines)"
if [ -n "$only" ]; then
  cp "$from" "$only"
  exit 0
fi

step "limen: cc -O3"
cp "$from" "$tmp/limen.c"
sh dev/compiler-c.sh bin "$tmp/limen.c" "$tmp/limen" > /dev/null
done_
step "limen: emits that C again"
emit "$tmp/limen" "$tmp/again.c"
cmp -s "$tmp/again.c" "$tmp/limen.c" || { echo; echo "bootstrap: $out does not emit the C it was built from" >&2; exit 1; }
done_
mv "$tmp/limen.c" "$out.c"
mv "$tmp/limen" "$out"
echo "bootstrap: $out"
