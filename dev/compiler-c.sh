#!/bin/sh
# The self-hosted compiler (selfhost/limen.lmn) as one C file, and that file
# built with nothing but a C compiler.
#   sh dev/compiler-c.sh c OUT.c          write the C (needs dune: the OCaml
#                                         compiler emits it)
#   sh dev/compiler-c.sh bin C_FILE EXE   build EXE from C_FILE (.c or .c.gz)
#                                         with $CC (cc by default) and libm
#   sh dev/compiler-c.sh check EXE C_FILE check EXE: it emits C_FILE again
#                                         from selfhost/ (the fixed point),
#                                         and builds and runs a program
# The C is the same on every platform: the release writes it once
# (limen-VERSION.c.gz) and builds each platform's limen-compiler from it.
# `bin` and `check` need no OCaml, so a machine with only a C compiler can
# build and check it. The flags are Native.command's (src/native.ml), so
# the binary is the one `limen build selfhost/limen.lmn` gives.
set -e
cd "$(dirname "$0")/.."

usage() {
  echo "usage: sh dev/compiler-c.sh c OUT.c | bin C_FILE EXE | check EXE C_FILE" >&2
  exit 2
}

# run EXE ARGS...: the compiler, granted what it reads and writes (this
# repository and the scratch directory) and the programs a build runs. It is
# code we ship, so the operating-system sandbox is off: on Linux a sandbox
# with a writable directory over /usr leaves the C compiler unable to start.
run() {
  exe=$1
  shift
  PWD=$(pwd) "$exe" --no-sandbox --grant "fs=$(pwd)" \
    --grant env=PWD --grant env=CC --grant env=PATH --grant env=HOME \
    --grant env=LIMEN_CACHE --grant env=XDG_CACHE_HOME --grant env=DEVELOPER_DIR --grant env=LIMEN_OPENSSL \
    --grant env=LIBRARY_PATH --grant env=CPATH --grant env=C_INCLUDE_PATH --grant env=SDKROOT --grant env=MACOSX_DEPLOYMENT_TARGET \
    --grant "exec=${CC:-cc}" --grant exec=readlink --grant exec=pkg-config \
    -- "$@"
}

case "$1" in
  c)
    [ $# -eq 2 ] || usage
    out=${2%.c}
    dune build ./bin/main.exe
    mkdir -p "$(dirname "$out")"
    _build/default/bin/main.exe build --emit-c selfhost/limen.lmn -o "$out"
    ls -la "$out.c"
    ;;
  bin)
    [ $# -eq 3 ] || usage
    src=$2
    case "$src" in
      *.gz)
        tmp=$(mktemp -d)
        trap 'rm -rf "$tmp"' EXIT
        gzip -dc "$src" > "$tmp/limen-compiler.c"
        src=$tmp/limen-compiler.c
        ;;
    esac
    [ -s "$src" ] || { echo "compiler-c.sh: no C at $2" >&2; exit 1; }
    ${CC:-cc} -O3 -fwrapv -ffp-contract=off -fstack-clash-protection -fexceptions -w -o "$3" "$src" -lm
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
