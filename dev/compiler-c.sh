#!/bin/sh
# The self-hosted compiler (selfhost/limen.lmn) as one C file, and that file
# built with nothing but a C compiler into `limen`, the command Limen ships.
#   sh dev/compiler-c.sh c OUT.c          write the C (limen emits it, built
#                                         from the C seed: bootstrap/build.sh)
#   sh dev/compiler-c.sh bin C_FILE EXE   build EXE from C_FILE (.c or .c.gz)
#                                         with $CC (cc by default), $OPT
#                                         (-O3 by default) and libm,
#                                         as `limen` (-DLIMEN_TOOL: every
#                                         argument is its own, and it holds
#                                         every file, variable and program)
#   sh dev/compiler-c.sh check EXE C_FILE check EXE: it emits C_FILE again
#                                         from selfhost/ (the fixed point),
#                                         and builds and runs a program
# The C is the same on every platform: the release writes it once
# (limen-VERSION.c.gz) and builds each platform's limen from it, which
# hands `lsp` to the OCaml compiler installed beside it as limen-lsp only
# with LIMEN_LSP=ocaml (for one release).
# None of it needs OCaml: a machine with only a C compiler can write, build
# and check it. The flags are Native.command's (src/native.ml), so
# but for -DLIMEN_TOOL the binary is the one `limen build selfhost/limen.lmn`
# gives.
set -e
cd "$(dirname "$0")/.."

usage() {
  echo "usage: sh dev/compiler-c.sh c OUT.c | bin C_FILE EXE | check EXE C_FILE" >&2
  exit 2
}

# run EXE ARGS...: limen, in this directory
run() {
  exe=$1
  shift
  "$exe" "$@"
}

case "$1" in
  c)
    [ $# -eq 2 ] || usage
    out=${2%.c}
    sh bootstrap/build.sh
    mkdir -p "$(dirname "$out")"
    LIMEN_STAMP=off LIMEN_CACHE=off _build/limen build --emit-c selfhost/limen.lmn -o "$out" > /dev/null
    ls -la "$out.c"
    ;;
  bin)
    [ $# -eq 3 ] || usage
    src=$2
    case "$src" in
      *.gz)
        tmp=$(mktemp -d)
        trap 'rm -rf "$tmp"' EXIT
        gzip -dc "$src" > "$tmp/limen.c"
        src=$tmp/limen.c
        ;;
    esac
    [ -s "$src" ] || { echo "compiler-c.sh: no C at $2" >&2; exit 1; }
    ${CC:-cc} ${OPT:--O3} -fwrapv -ffp-contract=off -fstack-clash-protection -fexceptions -w -DLIMEN_TOOL -o "$3" "$src" -lm
    ls -la "$3"
    ;;
  check)
    [ $# -eq 3 ] || usage
    exe=$(cd "$(dirname "$2")" && pwd)/$(basename "$2")
    mkdir -p _build
    tmp=$(mktemp -d "$PWD/_build/compiler-c.XXXXXX")
    trap 'rm -rf "$tmp"' EXIT
    case "$3" in
      *.gz) gzip -dc "$3" > "$tmp/want.c" ;;
      *) cp "$3" "$tmp/want.c" ;;
    esac
    run "$exe" build --emit-c selfhost/limen.lmn -o "$tmp/got" > /dev/null
    if ! cmp -s "$tmp/want.c" "$tmp/got.c"; then
      echo "compiler-c.sh: $2 does not emit the C it was built from" >&2
      cmp "$tmp/want.c" "$tmp/got.c" >&2 || true
      exit 1
    fi
    echo "fixed point: $2 emits the C it was built from ($(wc -l < "$tmp/got.c" | tr -d ' ') lines)"
    got=$(run "$exe" check examples/hello.lmn)
    [ "$got" = ok ] || { echo "compiler-c.sh: check examples/hello.lmn printed: $got" >&2; exit 1; }
    LIMEN_CACHE=off run "$exe" build examples/hello.lmn -o "$tmp/hello" > /dev/null
    "$tmp/hello"
    echo "ok: check, build and run"
    ;;
  *) usage ;;
esac
