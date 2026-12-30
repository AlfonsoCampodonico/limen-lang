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
# (limen-VERSION.c.gz) and builds each platform's limen from it.
# A machine with only a C compiler can write, build and check it. The
# flags are those selfhost/native.lmn builds with, so but for -DLIMEN_TOOL the binary is the one `limen build selfhost/limen.lmn`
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
        tmp=$(mktemp -d "${TMPDIR:-/tmp}/limen-cc.XXXXXX")
        trap 'rm -rf "$tmp"' EXIT
        gzip -dc "$src" > "$tmp/limen.c"
        src=$tmp/limen.c
        ;;
    esac
    [ -s "$src" ] || { echo "compiler-c.sh: no C at $2" >&2; exit 1; }
    # limen holds its own runtime already compiled (selfhost/native.lmn,
    # `prebuilt`), so that a build does not have to: the limen just built
    # writes that C, and is linked again with the object in it. PREBUILT=no
    # leaves it out, as an older limen's C does: that limen compiles it.
    work=$(mktemp -d "${TMPDIR:-/tmp}/limen-cc.XXXXXX")
    trap 'rm -rf "$work" ${tmp:+"$tmp"}' EXIT
    # put what the object $1 uses of gcc's own libraries in it, on Linux,
    # where they are installed
    whole() {
      [ "$(uname -s)" = Linux ] || return 0
      for own in "-lgcc_eh -lgcc" -lgcc; do
        if ${CC:-cc} -r -nostdlib -o "$work/whole.o" "$1" $own 2> /dev/null; then
          mv "$work/whole.o" "$1"
          return 0
        fi
      done
    }
    flags="-fwrapv -ffp-contract=off -fno-math-errno -fstack-clash-protection -fexceptions -w"
    ${CC:-cc} ${OPT:--O3} $flags -DLIMEN_TOOL -c -o "$work/limen.o" "$src"
    ${CC:-cc} -o "$3" "$work/limen.o" -lm
    exe=$(cd "$(dirname "$3")" && pwd)/$(basename "$3")
    if [ "${PREBUILT:-yes}" != no ] && key=$(cd "$work" && "$exe" runtime-source runtime.c 2> /dev/null); then
      ${CC:-cc} -O3 $flags -c -o "$work/runtime.o" "$work/runtime.c"
      # What unwinds the stack goes in the object, so that a program does not
      # load libgcc_s for it each time it starts (0.1 ms). A panic never
      # unwinds past a program's own frames into those of a C++ library,
      # which may use another copy. And on arm64 gcc's atomics are functions
      # of libgcc.a, which a program limen links itself does not have.
      whole "$work/runtime.o"
      {
        printf 'LIMEN-PREBUILT-RUNTIME-1 %s %s\n' "$key" "$(wc -c < "$work/runtime.o" | tr -d ' ')"
        cat "$work/runtime.o"
      } > "$work/prebuilt"
      # and the helpers its own backend leaves to C (selfhost/helpers.lmn),
      # after their names
      if (cd "$work" && "$exe" helpers-source helpers.c); then
        ${CC:-cc} -O2 $flags -c -o "$work/helpers.o" "$work/helpers.c"
        { cat "$work/helpers.c.names"; echo; cat "$work/helpers.o"; } > "$work/helpers"
        {
          printf 'LIMEN-PREBUILT-HELPERS-1 %s %s\n' "$key" "$(wc -c < "$work/helpers" | tr -d ' ')"
          cat "$work/helpers"
        } >> "$work/prebuilt"
        # and those of the std sql module, which need SQLite
        ${CC:-cc} -O2 $flags -c -o "$work/sql.o" "$work/helpers.c.sql.c"
        {
          printf 'LIMEN-PREBUILT-SQL-1 %s %s\n' "$key" "$(wc -c < "$work/sql.o" | tr -d ' ')"
          cat "$work/sql.o"
        } >> "$work/prebuilt"
        # the runtime of programs that may use TLS, and their helpers, as one
        # object, where the machine has OpenSSL 3 to compile it with (on macOS
        # Homebrew's); without it limen compiles that runtime when a program
        # needs it
        ssl=
        if [ "$(uname -s)" = Darwin ]; then
          for d in /opt/homebrew/opt/openssl@3 /opt/homebrew/opt/openssl; do
            if [ -z "$ssl" ] && [ -f "$d/include/openssl/ssl.h" ]; then ssl="-I$d/include"; fi
          done
        fi
        if echo '#include <openssl/ssl.h>
#if OPENSSL_VERSION_MAJOR != 3
#error
#endif' | ${CC:-cc} $ssl -E - > /dev/null 2>&1; then
          ${CC:-cc} -O3 $flags $ssl -c -o "$work/tls-runtime.o" "$work/runtime.c.tls.c"
          ${CC:-cc} -O2 $flags $ssl -c -o "$work/tls-helpers.o" "$work/helpers.c.tls.c"
          ${CC:-cc} -r -nostdlib -o "$work/tls.o" "$work/tls-runtime.o" "$work/tls-helpers.o"
          whole "$work/tls.o"
          {
            printf 'LIMEN-PREBUILT-TLS-1 %s %s\n' "$key" "$(wc -c < "$work/tls.o" | tr -d ' ')"
            cat "$work/tls.o"
          } >> "$work/prebuilt"
        fi
      fi
      case "$(uname -s)" in
        Darwin) section='__DATA,__limen_rt' ;;
        *) section='.limen_rt,"a"' ;;
      esac
      # (a symbol of its own keeps the macOS linker from dropping it)
      cat > "$work/prebuilt.s" <<ASM
        .section $section
        .globl _limen_prebuilt
_limen_prebuilt:
        .incbin "$work/prebuilt"
ASM
      [ "$(uname -s)" = Darwin ] || echo '        .section .note.GNU-stack,"",%progbits' >> "$work/prebuilt.s"
      ${CC:-cc} -c -o "$work/prebuilt.o" "$work/prebuilt.s"
      ${CC:-cc} -o "$3" "$work/limen.o" "$work/prebuilt.o" -lm
    fi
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
