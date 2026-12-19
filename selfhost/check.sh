#!/bin/sh
# Compare the Limen lexer, parser, module loader, type checker and
# lowering (selfhost/*.lmn) with the OCaml ones (src/lexer.ml,
# src/parser.ml, src/modules.ml, src/check.ml with the capability checks
# of src/package.ml, and src/lower.ml with the IR passes Native.c_source
# runs, through selfhost/tokdump, selfhost/astdump, selfhost/loaddump,
# selfhost/checkdump and selfhost/irdump): same tokens, same trees, same
# loaded programs, same types and rewrites, same capabilities per
# function, same IR, same positions, same errors. Then the compilers
# themselves: selfhost/limen.lmn and bin/main.ml give the same C for
# `build --emit-c` (and for the test binary, against selfhost/cdump), with
# the same output, the same diagnostics on stderr and the same exit status
# when there is no C; and programs built
# by the Limen compiler run as those the OCaml compiler builds. `fmt`
# (selfhost/fmt.lmn against src/fmt.ml) prints, checks and writes the same,
# `doc` (selfhost/doc.lmn against src/doc.ml) writes the same Markdown
# and HTML, and the MCP servers (selfhost/mcp.lmn against src/mcp.ml)
# answer the same requests (selfhost/tests/mcp/requests.py makes them) the
# same.
#   sh selfhost/check.sh
# They are compared on every .lmn file in the repository, on the edge cases
# in selfhost/tests (the loader's in selfhost/tests/load, one directory
# each, the checker's in selfhost/tests/check, the lowering's in
# selfhost/tests/ir, C generation's in selfhost/tests/c, the formatter's
# in selfhost/tests/fmt, the MCP server's in selfhost/tests/mcp), and on the
# book's examples when the book is checked out next to this repository
# (or at $LIMEN_BOOK). With the book there, it also checks that the design
# copied from it into src/design (dev/design_sync.py) is still the same.
# Then git dependencies, fetched from a local repository by both compilers,
# and the package index commands (search, add, index entry) on a local index.
# Last, with a wasm32-wasip1 toolchain, the compiler built to WebAssembly
# (dev/wasm/build.sh) gives the JSON this one does (dev/wasm/check.sh).
set -e
cd "$(dirname "$0")/.."
# the OCaml compiler is the reference: `limen` never hands its commands to
# the compiler written in Limen here, unless `routed` says to
LIMEN_COMPILER=ocaml
export LIMEN_COMPILER
# and the compiler written in Limen runs every command in full: its
# front-end stamps (selfhost/stamp.lmn) are off, but where they are what is
# checked (`stamped`, below)
LIMEN_STAMP=off
export LIMEN_STAMP
dune build ./bin/main.exe ./selfhost/tokdump/tokdump.exe ./selfhost/astdump/astdump.exe ./selfhost/loaddump/loaddump.exe ./selfhost/checkdump/checkdump.exe ./selfhost/irdump/irdump.exe ./selfhost/cdump/cdump.exe
limen=_build/default/bin/main.exe
tokdump=$PWD/_build/default/selfhost/tokdump/tokdump.exe
astdump=$PWD/_build/default/selfhost/astdump/astdump.exe
loaddump=$PWD/_build/default/selfhost/loaddump/loaddump.exe
checkdump=$PWD/_build/default/selfhost/checkdump/checkdump.exe
irdump=$PWD/_build/default/selfhost/irdump/irdump.exe
cdump=$PWD/_build/default/selfhost/cdump/cdump.exe
limen_abs=$PWD/$limen
book=${LIMEN_BOOK:-../limen-book}/examples
if [ -d "${LIMEN_BOOK:-../limen-book}/tools" ]; then
  python3 dev/design_sync.py --check "${LIMEN_BOOK:-../limen-book}"
fi
# in the repository, so the Limen compiler's grant (see tsc) holds it
mkdir -p _build
out=$(mktemp -d "$PWD/_build/check.XXXXXX")
trap 'rm -rf "$out"' EXIT
"$limen" build selfhost/tokens.lmn -o "$out/tokens"
"$limen" build selfhost/parse.lmn -o "$out/parse"
"$limen" build selfhost/load.lmn -o "$out/load"
"$limen" build selfhost/check.lmn -o "$out/check"
"$limen" build selfhost/lowered.lmn -o "$out/lowered"
"$limen" build selfhost/limen.lmn -o "$out/tsc"

# The repository's files (the new ones in selfhost/ too, before they are
# committed), and the loader's edge cases among them: each file of
# selfhost/tests/load is loaded as a program.
files=$({ git ls-files '*.lmn' | grep -v '^test/run/'; ls selfhost/*.lmn; find selfhost/tests/load selfhost/tests/check selfhost/tests/ir selfhost/tests/c -name '*.lmn'; } | sort -u)
# The OCaml compiler is being retired: a new feature goes into the
# compiler written in Limen only. A file that uses one says so with a line
# `// limen-only` of its own, and is left out of every comparison with the
# OCaml compiler; the Limen compiler must check it without errors (below).
limen_only=$(grep -l '^// limen-only' $files 2> /dev/null || true)
files=$(echo "$files" | grep -vxF "$limen_only")
load_cases=$(echo "$files" | grep '^selfhost/tests/load/')
check_cases=$(echo "$files" | grep '^selfhost/tests/check/')
ir_cases=$(echo "$files" | grep '^selfhost/tests/ir/')
c_cases=$(echo "$files" | grep '^selfhost/tests/c/')
fmt_cases=$(find selfhost/tests/fmt -name '*.lmn' | sort)
programs=$(echo "$files" | grep -v '^selfhost/tests/load/' | grep -v '^selfhost/tests/check/' | grep -v '^selfhost/tests/ir/' | grep -v '^selfhost/tests/c/' | grep -v '^selfhost/tests/fmt/')
failed=0

# compare WANT_CMD GOT_PROGRAM DIR FILE: run both on DIR/FILE, the Limen
# one with read access to DIR only
compare() {
  (cd "$3" && "$1" "$4") > "$out/want"
  "$out/$2" --grant "fs=$(cd "$3" && pwd):ro" -- "$4" > "$out/got" || true
  same "$3/$4"
}

# The loaders read more than the file's directory: the package around it,
# its dependencies, the files it embeds. The Limen one is granted the
# directory that holds this repository and the book, and runs in DIR as the
# OCaml one does; both have the standard library built in.
grant=$(cd .. && pwd)
if [ -d "$book" ]; then
  bookdir=$(cd "$book" && pwd)
  while [ "$grant" != / ] && case "$bookdir/" in "$grant/"*) false ;; *) true ;; esac; do
    grant=$(dirname "$grant")
  done
fi
# inside DIR: a path in the granted directory
inside() {
  if [ "$grant" = / ]; then echo "${1#/}"; else echo "${1#"$grant"/}"; fi
}

# compare_load DIR FILE: load DIR/FILE with both loaders
compare_load() {
  (cd "$1" && "$loaddump" "$2") > "$out/want" 2>&1 || true
  "$out/load" --grant "fs=$grant:ro" -- "$(inside "$(cd "$1" && pwd)")" "$2" > "$out/got" 2>&1 || true
  same "$1/$2"
}

# compare_check DIR FILE: check DIR/FILE with both checkers, as
# compare_load loads it
compare_check() {
  (cd "$1" && "$checkdump" "$2") > "$out/want" 2>&1 || true
  "$out/check" --grant "fs=$grant:ro" -- "$(inside "$(cd "$1" && pwd)")" "$2" > "$out/got" 2>&1 || true
  same "$1/$2"
}

# compare_ir DIR FILE: lower DIR/FILE with both backends, as compare_load
# loads it
compare_ir() {
  (cd "$1" && "$irdump" "$2") > "$out/want" 2>&1 || true
  "$out/lowered" --grant "fs=$grant:ro" -- "$(inside "$(cd "$1" && pwd)")" "$2" > "$out/got" 2>&1 || true
  same "$1/$2"
}

# tsc ARGS...: the Limen compiler, in the current directory, granted
# what it reads and writes: this repository (where $out is), or with the
# book the directory that holds both. Never a system directory: on Linux a
# writable grant over /usr or /lib leaves the C compiler unable to start.
# Then the programs a build runs and the variables it reads.
tsc_grant=$PWD
if [ -d "$book" ]; then
  while [ "$tsc_grant" != / ] && case "$bookdir/" in "$tsc_grant/"*) false ;; *) true ;; esac; do
    tsc_grant=$(dirname "$tsc_grant")
  done
  if [ "$tsc_grant" = / ]; then
    echo "the book ($bookdir) and this repository share no directory but /: put them side by side, or set LIMEN_BOOK=none" >&2
    exit 1
  fi
fi
tsc() {
  "$out/tsc" --grant "fs=$tsc_grant" \
    --grant env=PWD --grant env=CC --grant env=PATH --grant env=HOME \
    --grant env=LIMEN_CACHE --grant env=LIMEN_STAMP --grant env=LIMEN_PHASES --grant env=XDG_CACHE_HOME --grant env=DEVELOPER_DIR --grant env=LIMEN_OPENSSL \
    --grant env=LIBRARY_PATH --grant env=CPATH --grant env=C_INCLUDE_PATH --grant env=SDKROOT --grant env=MACOSX_DEPLOYMENT_TARGET \
    --grant "exec=${CC:-cc}" --grant exec=readlink --grant exec=pkg-config \
    -- "$@"
}

# routed ARGS...: `limen` handing check, caps and build to the Limen
# compiler, as an installed limen does (bin/main.ml's hand_off)
routed() {
  LIMEN_COMPILER="$out/tsc" "$limen_abs" "$@"
}

printf '#!/bin/sh\nLIMEN_COMPILER="%s" exec "%s" "$@"\n' "$out/tsc" "$limen_abs" > "$out/limen-tsc"
chmod +x "$out/limen-tsc"

# compare_c DIR FILE: `build --emit-c` with both compilers (the Limen one
# through `limen`): the output, the
# diagnostics on stderr and the exit status, then the C
compare_c() {
  rm -f "$out/cw.c" "$out/cg.c"
  (cd "$1" && "$limen_abs" build "$2" --emit-c -o "$out/cw") > "$out/want" 2> "$out/want.err" && echo "exit 0" >> "$out/want" || echo "exit $?" >> "$out/want"
  (cd "$1" && routed build "$2" --emit-c -o "$out/cg") > "$out/got" 2> "$out/got.err" && echo "exit 0" >> "$out/got" || echo "exit $?" >> "$out/got"
  if [ -f "$out/cw.c" ]; then cat "$out/cw.c" >> "$out/want"; fi
  if [ -f "$out/cg.c" ]; then cat "$out/cg.c" >> "$out/got"; fi
  same "$1/$2"
}

# compare_json DIR FILE: `check --json` and `caps --json` with both
# compilers (the Limen one through `limen`), in both argument orders,
# `caps` as text, the program's own functions and with --all, and `derive`,
# what the file's `@derive`s write: stdout and
# exit status (the diagnostics a program prints without --json are on
# stderr, and are compared with the other commands')
compare_json() {
  ok=0
  for args in "check FILE --json" "check --json FILE" "caps FILE --json" "caps --json FILE" "caps FILE" "caps --all FILE" "derive FILE"; do
    (cd "$1" && "$limen_abs" $(echo "$args" | sed "s|FILE|$2|")) > "$out/want" 2> "$out/want.err" && echo "exit 0" >> "$out/want" || echo "exit $?" >> "$out/want"
    (cd "$1" && routed $(echo "$args" | sed "s|FILE|$2|")) > "$out/got" 2> "$out/got.err" && echo "exit 0" >> "$out/got" || echo "exit $?" >> "$out/got"
    same "$1/$2 ($args)" || ok=1
  done
  return $ok
}

# compare_fmt DIR FILE: `fmt` and `fmt --check` with both formatters (the
# Limen one through `limen`): stdout, stderr and exit status
compare_fmt() {
  ok=0
  for flag in "" --check; do
    (cd "$1" && "$limen_abs" fmt $flag "$2") > "$out/want" 2> "$out/want.err" && echo "exit 0" >> "$out/want" || echo "exit $?" >> "$out/want"
    (cd "$1" && routed fmt $flag "$2") > "$out/got" 2> "$out/got.err" && echo "exit 0" >> "$out/got" || echo "exit $?" >> "$out/got"
    same "$1/$2 (fmt $flag)" || ok=1
  done
  return $ok
}

# compare_fmt_write DIR FILE: `fmt --write` on a copy each: the output,
# then the file as written
compare_fmt_write() {
  for who in want got; do
    rm -rf "$out/fw-$who"
    mkdir -p "$out/fw-$who"
    cp "$1/$2" "$out/fw-$who/$2"
  done
  (cd "$out/fw-want" && "$limen_abs" fmt --write "$2") > "$out/want" 2> "$out/want.err" && echo "exit 0" >> "$out/want" || echo "exit $?" >> "$out/want"
  (cd "$out/fw-got" && routed fmt --write "$2") > "$out/got" 2> "$out/got.err" && echo "exit 0" >> "$out/got" || echo "exit $?" >> "$out/got"
  cat "$out/fw-want/$2" >> "$out/want"
  cat "$out/fw-got/$2" >> "$out/got"
  same "$1/$2 (fmt --write)"
}

# compare_doc DIR FILE: `doc`, `doc --all` and `doc --html` with both
# (the Limen one through `limen`): stdout, stderr and exit status
compare_doc() {
  ok=0
  for flag in "" --all --html; do
    (cd "$1" && "$limen_abs" doc $flag "$2") > "$out/want" 2> "$out/want.err" && echo "exit 0" >> "$out/want" || echo "exit $?" >> "$out/want"
    (cd "$1" && routed doc $flag "$2") > "$out/got" 2> "$out/got.err" && echo "exit 0" >> "$out/got" || echo "exit $?" >> "$out/got"
    same "$1/$2 (doc $flag)" || ok=1
  done
  return $ok
}

# compare_mcp DIR FILE: the requests requests.py makes of DIR/FILE (at
# $mcp_names of its names, every one with 0), sent to both MCP servers (the
# Limen one through `limen`) running in DIR: every answer, with the run
# times and temporary paths of `limen_run` and `limen_test` left out
mcp_requests=$PWD/selfhost/tests/mcp/requests.py
mcp_names=8
mcp_norm() {
  sed -E 's/limen-mcp-[0-9]+-[0-9]+/limen-mcp-N/g; s/seconds\\":[0-9.e+-]+/seconds\\":S/g; s/\(([0-9]+)ms\)/(Nms)/g'
}
compare_mcp() {
  python3 "$mcp_requests" "$mcp_names" "$1/$2" > "$out/mcp.jsonl"
  (cd "$1" && "$limen_abs" mcp < "$out/mcp.jsonl" 2> "$out/want.err") | mcp_norm > "$out/want"
  (cd "$1" && routed mcp < "$out/mcp.jsonl" 2> "$out/got.err") | mcp_norm > "$out/got"
  same "$1/$2 (mcp)"
}

# compare_dev_c DIR FILE: the C of a development build, with its `#line`
# directives
compare_dev_c() {
  rm -f "$out/cw.c" "$out/cg.c"
  (cd "$1" && "$limen_abs" build "$2" --emit-c --dev -o "$out/cw") > "$out/want" 2> "$out/want.err" && echo "exit 0" >> "$out/want" || echo "exit $?" >> "$out/want"
  (cd "$1" && tsc build "$2" --emit-c --dev -o "$out/cg") > "$out/got" 2> "$out/got.err" && echo "exit 0" >> "$out/got" || echo "exit $?" >> "$out/got"
  if [ -f "$out/cw.c" ]; then cat "$out/cw.c" >> "$out/want"; fi
  if [ -f "$out/cg.c" ]; then cat "$out/cg.c" >> "$out/got"; fi
  same "$1/$2"
}

# compare_profile_c DIR FILE: the C of a build with --profile
compare_profile_c() {
  rm -f "$out/cw.c" "$out/cg.c"
  (cd "$1" && "$limen_abs" build "$2" --emit-c --profile -o "$out/cw") > "$out/want" 2> "$out/want.err" && echo "exit 0" >> "$out/want" || echo "exit $?" >> "$out/want"
  (cd "$1" && tsc build "$2" --emit-c --profile -o "$out/cg") > "$out/got" 2> "$out/got.err" && echo "exit 0" >> "$out/got" || echo "exit $?" >> "$out/got"
  if [ -f "$out/cw.c" ]; then cat "$out/cw.c" >> "$out/want"; fi
  if [ -f "$out/cg.c" ]; then cat "$out/cg.c" >> "$out/got"; fi
  same "$1/$2"
}

# compare_test_c DIR FILE: the test binary's C, from selfhost/cdump and
# from `build --emit-c --tests`
compare_test_c() {
  rm -f "$out/cw.c" "$out/cg.c"
  (cd "$1" && "$cdump" "$2" "$out/cw") > "$out/want" 2> "$out/want.err" && echo "exit 0" >> "$out/want" || echo "exit $?" >> "$out/want"
  (cd "$1" && tsc build "$2" --emit-c --tests -o "$out/cg") > "$out/got" 2> "$out/got.err" && echo "exit 0" >> "$out/got" || echo "exit $?" >> "$out/got"
  if [ -f "$out/cw.c" ]; then cat "$out/cw.c" >> "$out/want"; fi
  if [ -f "$out/cg.c" ]; then cat "$out/cg.c" >> "$out/got"; fi
  same "$1/$2"
}

# compare_dev_test_c DIR FILE: the C of the test binary `limen test`
# builds, a development build
compare_dev_test_c() {
  rm -f "$out/cw.c" "$out/cg.c"
  (cd "$1" && "$cdump" "$2" "$out/cw" --dev) > "$out/want" 2> "$out/want.err" && echo "exit 0" >> "$out/want" || echo "exit $?" >> "$out/want"
  (cd "$1" && tsc build "$2" --emit-c --tests --dev -o "$out/cg") > "$out/got" 2> "$out/got.err" && echo "exit 0" >> "$out/got" || echo "exit $?" >> "$out/got"
  if [ -f "$out/cw.c" ]; then cat "$out/cw.c" >> "$out/want"; fi
  if [ -f "$out/cg.c" ]; then cat "$out/cg.c" >> "$out/got"; fi
  same "$1/$2"
}

# compare_dev_profile_c DIR FILE: the C `limen run --profile` builds
compare_dev_profile_c() {
  rm -f "$out/cw.c" "$out/cg.c"
  (cd "$1" && "$limen_abs" build "$2" --emit-c --dev --profile -o "$out/cw") > "$out/want" 2> "$out/want.err" && echo "exit 0" >> "$out/want" || echo "exit $?" >> "$out/want"
  (cd "$1" && tsc build "$2" --emit-c --dev --profile -o "$out/cg") > "$out/got" 2> "$out/got.err" && echo "exit 0" >> "$out/got" || echo "exit $?" >> "$out/got"
  if [ -f "$out/cw.c" ]; then cat "$out/cw.c" >> "$out/want"; fi
  if [ -f "$out/cg.c" ]; then cat "$out/cg.c" >> "$out/got"; fi
  same "$1/$2"
}

# compare_test_cmd DIR FILE: `limen test` with the test binary built by
# each compiler (the Limen one through `limen`, each with a cache of its
# own), plain, with --json, with --run, and with benchmarks run three
# times: stdout, stderr and exit status, the times left out
times_out() {
  sed -E -e 's/\([0-9.]+m?s\)/(T)/g' -e 's/"seconds":[0-9.e+-]+/"seconds":T/g' \
    -e 's/ +[0-9.]+ ns\/op/ N ns\/op/' -e 's/"ns_per_op":[0-9.e+-]+/"ns_per_op":N/g' "$1" > "$1.t" && mv "$1.t" "$1"
}
compare_test_cmd() {
  ok=0
  for flags in "" --json "--run e" "--run zzz" "--bench --bench-time 3x" "--bench --bench-time 3x --json" --coverage "--coverage --json"; do
    (cd "$1" && LIMEN_CACHE="$out/cache-w" "$limen_abs" test "$2" $flags) > "$out/want" 2> "$out/want.err" && echo "exit 0" >> "$out/want" || echo "exit $?" >> "$out/want"
    (cd "$1" && LIMEN_CACHE="$out/cache-g" routed test "$2" $flags) > "$out/got" 2> "$out/got.err" && echo "exit 0" >> "$out/got" || echo "exit $?" >> "$out/got"
    times_out "$out/want"
    times_out "$out/got"
    same "$1/$2 (test $flags)" || ok=1
  done
  return $ok
}

# compare_run_cmd DIR FILE: `limen run` with the program built by each
# compiler (the Limen one through `limen`, each with a cache of its own),
# twice, the second run from the cache: stdout, stderr and exit status
compare_run_cmd() {
  ok=0
  for time in first second; do
    (cd "$1" && LIMEN_CACHE="$out/cache-w" "$limen_abs" run "$2" --seed 1 -- a b) < /dev/null > "$out/want" 2> "$out/want.err" && echo "exit 0" >> "$out/want" || echo "exit $?" >> "$out/want"
    (cd "$1" && LIMEN_CACHE="$out/cache-g" routed run "$2" --seed 1 -- a b) < /dev/null > "$out/got" 2> "$out/got.err" && echo "exit 0" >> "$out/got" || echo "exit $?" >> "$out/got"
    # a program that does not link names the objects the C compiler made,
    # and on Linux the temporary files and the piece it failed in, whose
    # directory is each build's own, or a unit's object in each one's cache
    # (named by its key, which on macOS is not the same for both compilers)
    for f in want want.err got got.err; do
      sed -E -e 's|/cache-[wg]/|/cache/|g' -e 's/[0-9a-f]{32}\.o/unit.o/g' -e 's|[^ :]*/limen-units[0-9a-f]+/|units/|g' -e 's|[^ :]*\.units-[0-9A-Za-z-]+/|units/|g' -e 's/piece[0-9]+-[0-9a-f]+\.o/piece.o/g' -e 's|/tmp/cc[A-Za-z0-9]+\.o|/tmp/cc.o|g' -e 's|limen-build[0-9a-f]+|limen-build|g' -e 's|[^ :]*/(piece[0-9]+\.c)|\1|g' "$out/$f" > "$out/$f.t" && mv "$out/$f.t" "$out/$f"
    done
    same "$1/$2 (run, $time time)" || ok=1
  done
  return $ok
}

# compare_run DIR FILE [ARGS...]: build FILE with both compilers (the
# Limen one through a cache of its own, so it runs the C compiler) and
# run both binaries in DIR with ARGS; a fs=work grant gets a fresh
# directory each. Same output, same exit status.
compare_run() {
  dir=$1 file=$2
  shift 2
  rm -rf "$out/rw" "$out/rg" "$out/work"
  (cd "$dir" && "$limen_abs" build "$file" -o "$out/rw") > "$out/want" 2> "$out/want.err"
  (cd "$dir" && export LIMEN_CACHE="$out/cache" && tsc build "$file" -o "$out/rg") > "$out/got" 2> "$out/got.err"
  for bin in rw rg; do
    mkdir -p "$out/work"
    if [ "$bin" = rw ]; then into=want; else into=got; fi
    (cd "$dir" && "$out/$bin" $(echo "$*" | sed "s|fs=work|fs=$out/work|")) >> "$out/$into" 2>&1 && echo "exit 0" >> "$out/$into" || echo "exit $?" >> "$out/$into"
    (cd "$out/work" && find . -type f | sort) >> "$out/$into"
    rm -rf "$out/work"
  done
  same "$dir/$file"
}

# compare_cov_c DIR FILE: the test binary's C as `test --coverage` builds
# it, from `selfhost/cdump --coverage` and from `build --emit-c --coverage`
compare_cov_c() {
  rm -f "$out/cw.c" "$out/cg.c"
  (cd "$1" && "$cdump" "$2" "$out/cw" --coverage) > "$out/want" 2> "$out/want.err" && echo "exit 0" >> "$out/want" || echo "exit $?" >> "$out/want"
  (cd "$1" && tsc build "$2" --emit-c --coverage -o "$out/cg") > "$out/got" 2> "$out/got.err" && echo "exit 0" >> "$out/got" || echo "exit $?" >> "$out/got"
  if [ -f "$out/cw.c" ]; then cat "$out/cw.c" >> "$out/want"; fi
  if [ -f "$out/cg.c" ]; then cat "$out/cg.c" >> "$out/got"; fi
  same "$1/$2"
}

# compare_tests DIR FILE: the test binary from both compilers (the OCaml
# one's C compiled as Native.command does), each test run on its own:
# same output, same exit status
compare_tests() {
  rm -f "$out/tw" "$out/tg"
  (cd "$1" && "$cdump" "$2" "$out/tw" && ${CC:-cc} -O3 -fwrapv -ffp-contract=off -fstack-clash-protection -fexceptions -w -o "$out/tw" "$out/tw.c" -lm) > "$out/want" 2> "$out/want.err"
  (cd "$1" && export LIMEN_CACHE="$out/cache" && tsc build "$2" --tests -o "$out/tg") > "$out/got" 2> "$out/got.err"
  n=$(grep -c '^test ' "$1/$2")
  i=0
  while [ "$i" -lt "$n" ]; do
    (cd "$1" && "$out/tw" "$i") >> "$out/want" 2>&1 && echo "exit 0" >> "$out/want" || echo "exit $?" >> "$out/want"
    (cd "$1" && "$out/tg" "$i") >> "$out/got" 2>&1 && echo "exit 0" >> "$out/got" || echo "exit $?" >> "$out/got"
    i=$((i + 1))
  done
  same "$1/$2"
}

# compare_eval DIR FILE: the program run natively (built by the OCaml
# compiler) and by `eval`, both with --seed $eval_seed (1 unless set),
# FILE.in beside it (or $eval_input) on stdin and FILE.args (if any)
# after `--`: same stdout, same stderr, same exit status. With
# FILE.expected beside it, `eval`'s stderr and status are compared with
# that instead (a refusal, or the playground's own limit). `eval` is
# granted what the loaders are (the program's package may reach outside
# DIR) and works in DIR.
compare_eval() {
  base=${2%.lmn}
  input=${eval_input:-/dev/null}
  [ -f "$1/$base.in" ] && input="$1/$base.in"
  args=
  [ -f "$1/$base.args" ] && args=$(cat "$1/$base.args")
  (cd "$1" && PWD=$(pwd) "$out/tsc" --seed "${eval_seed:-1}" --grant "fs=$grant:ro" --grant env=PWD -- eval "$2" -- $args) < "$input" > "$out/got" 2> "$out/got.err" && echo "exit 0" >> "$out/got.err" || echo "exit $?" >> "$out/got.err"
  if [ -f "$1/$base.expected" ]; then
    cp "$1/$base.expected" "$out/want.err"
    : > "$out/want"
  else
    rm -f "$out/ew"
    (cd "$1" && "$limen_abs" build "$2" -o "$out/ew") > "$out/want" 2> "$out/want.err"
    (cd "$1" && "$out/ew" --seed "${eval_seed:-1}" -- $args) < "$input" > "$out/want" 2> "$out/want.err" && echo "exit 0" >> "$out/want.err" || echo "exit $?" >> "$out/want.err"
  fi
  same "$1/$2 (eval)"
}

# eval_corpus DIR FILE: a program of the corpus through compare_eval,
# unless `eval` refuses it (counted in $refused) or it does not build
# natively (not a program to run: an error case, a library)
eval_corpus() {
  (cd "$1" && PWD=$(pwd) "$out/tsc" --seed "${eval_seed:-1}" --grant "fs=$grant:ro" --grant env=PWD -- eval "$2") < "${eval_input:-/dev/null}" > /dev/null 2> "$out/refused" || true
  if head -1 "$out/refused" | grep -q '^limen eval: .*: not available in the playground: '; then
    refused=$((refused + 1))
    return 0
  fi
  if ! (cd "$1" && "$limen_abs" build "$2" -o "$out/ew") > /dev/null 2>&1; then
    return 0
  fi
  ran=$((ran + 1))
  compare_eval "$1" "$2"
}

# same FILE: the outputs compared, and the compilers' stderr where a
# comparison keeps it apart (both compilers write their diagnostics there);
# then it is cleared for the next comparison
same() {
  touch "$out/want.err" "$out/got.err"
  if cmp -s "$out/want" "$out/got" && cmp -s "$out/want.err" "$out/got.err"; then
    rm -f "$out/want.err" "$out/got.err"
    return 0
  fi
  echo "differs: $1"
  diff "$out/want" "$out/got" | head -6
  diff "$out/want.err" "$out/got.err" | head -6
  rm -f "$out/want.err" "$out/got.err"
  return 1
}

# check LABEL COMPARE [WANT_CMD GOT_PROGRAM] -- FILE...: compare on each
# file and count. The files are dealt to $jobs workers (CHECK_JOBS, or one
# per core) that run at once, each in a scratch directory of its own with
# the compilers built above linked into it, so their want and got files
# never meet; what each comparison prints is shown afterwards, in file
# order, and the programs eval ran or refused are added up.
jobs=${CHECK_JOBS:-$(getconf _NPROCESSORS_ONLN 2>/dev/null || nproc 2>/dev/null || echo 4)}
check() {
  label=$1
  shift
  how=
  while [ "$1" != -- ]; do
    how="$how $1"
    shift
  done
  shift
  n=$#
  base=$out
  k=0
  while [ "$k" -lt "$jobs" ]; do
    w="$base/w$k"
    rm -rf "$w"
    mkdir -p "$w"
    for b in tokens parse load check lowered tsc; do ln -s "$base/$b" "$w/$b"; done
    (
      out=$w
      ran0=$ran refused0=$refused i=0 bad=0
      for f in "$@"; do
        if [ $((i % jobs)) -eq "$k" ]; then
          $how "$(dirname "$f")" "$(basename "$f")" > "$w/r$i" 2>&1 || bad=$((bad + 1))
        fi
        i=$((i + 1))
      done
      echo "$bad $((ran - ran0)) $((refused - refused0))" > "$w/sum"
    ) &
    k=$((k + 1))
  done
  wait
  out=$base
  i=0
  while [ "$i" -lt "$n" ]; do
    cat "$base/w$((i % jobs))/r$i" 2>/dev/null || true
    i=$((i + 1))
  done
  bad=0 k=0
  while [ "$k" -lt "$jobs" ]; do
    if [ -f "$base/w$k/sum" ]; then
      read -r b r f < "$base/w$k/sum"
      bad=$((bad + b)) ran=$((ran + r)) refused=$((refused + f))
    else
      echo "a worker of \"$label\" stopped before it finished"
      bad=$((bad + 1))
    fi
    rm -rf "$base/w$k"
    k=$((k + 1))
  done
  echo "$((n - bad))/$n $label"
  [ "$bad" -eq 0 ] || failed=1
}

check "files lex the same" compare "$tokdump" tokens -- $files
check "files parse the same" compare "$astdump" parse -- $files
check "edge cases parse the same" compare "$astdump" parse -- selfhost/tests/*.lmn
check "files load the same" compare_load -- $programs
check "edge cases load the same" compare_load -- $load_cases
check "files check the same" compare_check -- $programs
check "edge cases check the same" compare_check -- $check_cases
check "files lower the same" compare_ir -- $programs
check "edge cases lower the same" compare_ir -- $ir_cases
check "files compile to the same C" compare_c -- $programs
check "edge cases compile to the same C" compare_c -- $c_cases
check "files give the same JSON" compare_json -- $programs
check "edge cases give the same JSON" compare_json -- $c_cases selfhost/tests/*.lmn
check "files format the same" compare_fmt -- $files selfhost/tests/*.lmn
check "edge cases format the same" compare_fmt -- $fmt_cases
check "edge cases are written the same by fmt --write" compare_fmt_write -- $fmt_cases
# several files at once, and files that cannot be read
n=0 bad=0
for args in "--check $fmt_cases" "$fmt_cases" "--write selfhost/tests/fmt/missing.lmn" "selfhost/tests/fmt" "selfhost/tests/fmt/comments.lmn selfhost/tests/fmt/parse-error.lmn selfhost/tests/fmt/as-key.lmn"; do
  n=$((n + 1))
  "$limen_abs" fmt $args > "$out/want" 2> "$out/want.err" && echo "exit 0" >> "$out/want" || echo "exit $?" >> "$out/want"
  routed fmt $args > "$out/got" 2> "$out/got.err" && echo "exit 0" >> "$out/got" || echo "exit $?" >> "$out/got"
  same "fmt $args" || bad=$((bad + 1))
done
echo "$((n - bad))/$n fmt command lines give the same results"
[ "$bad" -eq 0 ] || failed=1
check "files are documented the same" compare_doc -- $files selfhost/tests/*.lmn
# the standard library, several modules at once, -o, and modules that
# cannot be read or parsed
n=0 bad=0
for args in "--std" "--std --all" "--std --html" "json list --all --html" "selfhost/doc.lmn json -o $out/doc.out" "--html -o $out/doc.out selfhost/fmt.lmn" "json missing" "selfhost/tests/fmt" "examples/hello.lmn selfhost/tests/fmt/parse-error.lmn json"; do
  n=$((n + 1))
  rm -f "$out/doc.out"
  "$limen_abs" doc $args > "$out/want" 2> "$out/want.err" && echo "exit 0" >> "$out/want" || echo "exit $?" >> "$out/want"
  if [ -f "$out/doc.out" ]; then cat "$out/doc.out" >> "$out/want"; rm "$out/doc.out"; fi
  routed doc $args > "$out/got" 2> "$out/got.err" && echo "exit 0" >> "$out/got" || echo "exit $?" >> "$out/got"
  if [ -f "$out/doc.out" ]; then cat "$out/doc.out" >> "$out/got"; fi
  same "doc $args" || bad=$((bad + 1))
done
echo "$((n - bad))/$n doc command lines give the same results"
[ "$bad" -eq 0 ] || failed=1
# spec, derive, explain, and run, test and new stopped by their arguments
n=0 bad=0
for args in "spec" "derive" "derive a b" "derive missing.lmn" "explain E0302" "explain E0132" "explain e0302" "explain X1" "run" "run a b" "run examples/hello.lmn --grant" "run examples/hello.lmn --grant net=h:99999" "run examples/hello.lmn --grant fs=missing" "run examples/hello.lmn --seed x" "run examples/hello.lmn --interp" "test" "test a b" "test a --zz" "test a --run" "test a --bench-time 0s" "test a --bench-time 5q" "test a --coverage --bench" "new" "new -x" "new a b"; do
  n=$((n + 1))
  "$limen_abs" $args > "$out/want" 2> "$out/want.err" && echo "exit 0" >> "$out/want" || echo "exit $?" >> "$out/want"
  routed $args > "$out/got" 2> "$out/got.err" && echo "exit 0" >> "$out/got" || echo "exit $?" >> "$out/got"
  same "$args" || bad=$((bad + 1))
done
# new: the files it writes, and a directory that is not empty
for args in "new proj" "new --web proj/" "new proj" "new bad.name"; do
  n=$((n + 1))
  mkdir -p "$out/new-w" "$out/new-g"
  (cd "$out/new-w" && "$limen_abs" $args) > "$out/want" 2> "$out/want.err" && echo "exit 0" >> "$out/want" || echo "exit $?" >> "$out/want"
  (cd "$out/new-g" && routed $args) > "$out/got" 2> "$out/got.err" && echo "exit 0" >> "$out/got" || echo "exit $?" >> "$out/got"
  same "$args" || bad=$((bad + 1))
  if ! diff -r "$out/new-w" "$out/new-g" > /dev/null; then
    echo "FAIL $args: the files written differ"
    bad=$((bad + 1))
  fi
  case "$args" in "new --web"*) rm -rf "$out/new-w" "$out/new-g" ;; esac
done
echo "$((n - bad))/$n spec, derive, explain, run, test and new command lines give the same results"
[ "$bad" -eq 0 ] || failed=1
# check and test with no FILE: every file under the limen.toml at or above
# the working directory (selfhost/tests/project/app), from there and from
# a subdirectory, the times left out
n=0 bad=0
for at in . util; do
  for args in "check" "check --json" "test" "test --json" "test --run bang" "test --run zzz" "test --bench --bench-time 3x" "test --bench --bench-time 3x --json" "test --coverage"; do
    n=$((n + 1))
    (cd selfhost/tests/project/app/$at && LIMEN_CACHE="$out/cache-w" "$limen_abs" $args) > "$out/want" 2> "$out/want.err" && echo "exit 0" >> "$out/want" || echo "exit $?" >> "$out/want"
    (cd selfhost/tests/project/app/$at && LIMEN_CACHE="$out/cache-g" routed $args) > "$out/got" 2> "$out/got.err" && echo "exit 0" >> "$out/got" || echo "exit $?" >> "$out/got"
    times_out "$out/want"
    times_out "$out/got"
    same "$at: $args (the whole project)" || bad=$((bad + 1))
  done
done
echo "$((n - bad))/$n project-wide check and test command lines give the same results"
[ "$bad" -eq 0 ] || failed=1
# every method, every tool, programs run and tested, every error code
# explained, and lines that are not JSON, in one session
python3 "$mcp_requests" --protocol > "$out/mcp.jsonl"
"$limen_abs" mcp < "$out/mcp.jsonl" 2> "$out/want.err" | mcp_norm > "$out/want"
routed mcp < "$out/mcp.jsonl" 2> "$out/got.err" | mcp_norm > "$out/got"
if same "the MCP session"; then
  echo "the MCP servers answer all $(wc -l < "$out/mcp.jsonl" | tr -d ' ') lines of the session the same"
else
  failed=1
fi
# neither leaves a process behind when a program runs out of time
for compiler in ocaml "$out/tsc"; do
  LIMEN_COMPILER=$compiler python3 test/mcp_timeout.py "$limen_abs" || { echo "FAIL the MCP server ($compiler) leaves processes behind"; failed=1; }
done
check "examples and edge cases get the same MCP answers" compare_mcp -- $(ls examples/*.lmn) selfhost/tests/*.lmn
mcp_names=0
check "MCP edge cases get the same answers at every name" compare_mcp -- $(ls selfhost/tests/mcp/*.lmn)
mcp_names=8
check "edge cases compile to the same development C" compare_dev_c -- $c_cases
check "examples compile to the same development C" compare_dev_c -- $(ls examples/*.lmn)
check "edge cases compile to the same profiled C" compare_profile_c -- $c_cases
with_tests=$(grep -l '^test \|^bench ' $programs $c_cases)
check "test binaries compile to the same C" compare_test_c -- $with_tests
check "test binaries compile to the same development C" compare_dev_test_c -- $with_tests
check "edge cases compile to the same profiled development C" compare_dev_profile_c -- $c_cases
check "edge cases and examples test the same through limen" compare_test_cmd -- $(grep -l '^test \|^bench ' $c_cases examples/*.lmn) $(ls selfhost/tests/check/*.lmn | head -20)
check "edge cases run the same through limen" compare_run_cmd -- $c_cases $(ls selfhost/tests/check/*.lmn | head -20)
check "test binaries for coverage compile to the same C" compare_cov_c -- $with_tests
check "programs run the same through eval" compare_eval -- $(ls selfhost/tests/eval/*.lmn)
# lint: only the compiler written in Limen has it, so its cases
# (selfhost/tests/lint, each top-level file and each directory's main.lmn)
# are held to what is written beside them: NAME.out is what `lint
# NAME.lmn` says (stdout and stderr, then the status), NAME.json what
# `--json` says, and NAME.fixed each file after `lint --fix`, which must
# check if it did before. commands.out is a run of command lines (bad
# arguments, several programs, a file that cannot be written), mcp.out
# what the MCP server answers `limen_lint`, and lsp.out what the language
# server publishes (lsp.py). LINT_ACCEPT=1 writes them anew.
lint_dir=selfhost/tests/lint
lint_n=0 lint_bad=0
lint_same() {
  lint_n=$((lint_n + 1))
  if [ -n "$LINT_ACCEPT" ]; then
    cp "$2" "$3"
  elif ! cmp -s "$2" "$3"; then
    echo "differs: lint $1"
    diff "$3" "$2" | head -6
    lint_bad=$((lint_bad + 1))
  fi
}
for f in $(find "$lint_dir" -name '*.lmn' | sort); do
  d=$(dirname "$f")
  b=$(basename "$f" .lmn)
  [ "$d" = "$lint_dir" ] || [ "$b" = main ] || continue
  (cd "$d" && routed lint "$b.lmn") > "$out/got" 2>&1 && echo "exit 0" >> "$out/got" || echo "exit $?" >> "$out/got"
  lint_same "$f" "$out/got" "$d/$b.out"
  (cd "$d" && routed lint --json "$b.lmn") > "$out/got" 2>&1 || true
  lint_same "$f --json" "$out/got" "$d/$b.json"
  rm -rf "$out/lint"
  mkdir "$out/lint"
  if [ "$d" = "$lint_dir" ]; then cp "$f" "$out/lint"; else cp "$d"/*.lmn "$out/lint"; fi
  (cd "$out/lint" && routed check "$b.lmn") > /dev/null 2>&1 && before=0 || before=$?
  (cd "$out/lint" && routed lint --fix "$b.lmn") > /dev/null 2>&1 || true
  for g in "$out/lint"/*.lmn; do
    lint_same "$f --fix ($(basename "$g"))" "$g" "$d/$(basename "$g" .lmn).fixed"
  done
  (cd "$out/lint" && routed check "$b.lmn") > /dev/null 2>&1 && after=0 || after=$?
  lint_n=$((lint_n + 1))
  if [ "$before" != "$after" ]; then
    echo "FAIL lint --fix $f: check gave $before before and $after after"
    lint_bad=$((lint_bad + 1))
  fi
  # fixed once, there is nothing left to fix
  cp -R "$out/lint" "$out/lint2"
  (cd "$out/lint" && routed lint --fix "$b.lmn") > /dev/null 2>&1 || true
  lint_n=$((lint_n + 1))
  if ! diff -r "$out/lint" "$out/lint2" > /dev/null; then
    echo "FAIL lint --fix $f: a second --fix changes the files again"
    lint_bad=$((lint_bad + 1))
  fi
  rm -rf "$out/lint2"
done
rm -rf "$out/lint"
mkdir "$out/lint"
cp -R "$lint_dir"/*.lmn "$lint_dir/modules" "$out/lint"
chmod a-w "$out/lint/result.lmn"
(
  cd "$out/lint"
  for args in "" "--zz clean.lmn" "--fix --all clean.lmn" "missing.lmn" "clean.lmn missing.lmn" "clean.lmn result.lmn" "modules/main.lmn modules/helper.lmn clean.lmn" "--json clean.lmn caps.lmn" "--json error.lmn" "caps.lmn error.lmn clean.lmn" "--all modules/main.lmn" "--fix result.lmn" "--fix --json result.lmn" "--fix --json overlap.lmn modules/main.lmn clean.lmn" "overlap.lmn modules/main.lmn"; do
    echo "\$ limen lint $args"
    routed lint $args 2>&1 | sed -n '/^usage:/q;p'
  done
  echo "\$ limen lint clean.lmn (LIMEN_COMPILER=ocaml)"
  "$limen_abs" lint clean.lmn 2>&1 | sed -n '/^usage:/q;p'
  # check --strict: the checker's warnings and the lints fail the check
  for args in "--strict clean.lmn" "--strict result.lmn" "--strict --json caps.lmn" "--strict error.lmn" "--strict contract.lmn" "--strict clean.lmn result.lmn" "--zz --strict clean.lmn"; do
    echo "\$ limen check $args"
    # `&& ||`: under `set -e`, dash leaves the subshell at a failing command
    (routed check $args 2>&1 && echo "exit 0" || echo "exit $?") | sed -n '/^usage:/q;p'
  done
  echo "\$ limen check --strict clean.lmn (LIMEN_COMPILER=ocaml)"
  "$limen_abs" check --strict clean.lmn 2>&1 | sed -n '/^usage:/q;p'
  cat result.lmn
) > "$out/got" 2>&1
lint_same "command lines" "$out/got" "$lint_dir/commands.out"
python3 "$lint_dir/requests.py" "$lint_dir/clean.lmn" "$lint_dir/result.lmn" "$lint_dir/shadow.lmn" > "$out/mcp.jsonl"
routed mcp < "$out/mcp.jsonl" > "$out/got" 2>&1
lint_same "limen_lint through the MCP server" "$out/got" "$lint_dir/mcp.out"
# the language server (this compiler's `limen lsp`) asks the compiler written
# in Limen for the lints of a saved file, as an installed limen-lsp does
LIMEN_COMPILER="$out/tsc" python3 "$lint_dir/lsp.py" "$limen_abs" "$lint_dir/clean.lmn" "$lint_dir/error.lmn" "$lint_dir/modules/main.lmn" "$lint_dir/unused.lmn" > "$out/got" 2>&1 || echo "exit $?" >> "$out/got"
lint_same "lints through the language server" "$out/got" "$lint_dir/lsp.out"
rm -rf "$out/lint"
echo "$((lint_n - lint_bad))/$lint_n lint results are the ones written down"
[ "$lint_bad" -eq 0 ] || failed=1
# gen: only the compiler written in Limen has it. Each schema of
# selfhost/tests/gen gives the file written beside it, main.lmn's tests pass
# with those files, and its command lines say what commands.out says
# (GEN_ACCEPT=1 writes what they give instead).
gen_dir=selfhost/tests/gen
gen_n=0 gen_bad=0
gen_same() {
  gen_n=$((gen_n + 1))
  if [ -n "$GEN_ACCEPT" ]; then
    cp "$2" "$3"
  elif ! cmp -s "$2" "$3"; then
    echo "differs: gen $1"
    diff "$3" "$2" | head -6
    gen_bad=$((gen_bad + 1))
  fi
}
for f in "$gen_dir"/*.yaml "$gen_dir"/*.json; do
  b=$(basename "$f")
  want="$gen_dir/${b%.*}.lmn"
  [ -f "$want" ] || continue
  # these two hold paths, and give their client too
  case $b in shop.yaml | legacy.yaml) flags=--client ;; *) flags= ;; esac
  (cd "$gen_dir" && routed gen "$b" $flags) > "$out/got" 2>&1 || echo "exit $?" >> "$out/got"
  gen_same "$b" "$out/got" "$want"
done
gen_n=$((gen_n + 1))
(cd "$gen_dir" && routed test main.lmn) > "$out/got" 2>&1 || { echo "FAIL gen: the tests of $gen_dir/main.lmn"; cat "$out/got"; gen_bad=$((gen_bad + 1)); }
mkdir -p "$out/genbin"
ln -sf "$out/limen-tsc" "$out/genbin/limen"
(cd "$gen_dir" && PATH="$out/genbin:$PATH" sh commands.sh) > "$out/got" 2>&1
gen_same "command lines" "$out/got" "$gen_dir/commands.out"
rm -rf "$out/genbin"
echo "$((gen_n - gen_bad))/$gen_n gen results are the ones written down"
[ "$gen_bad" -eq 0 ] || failed=1
# Every program of the repository with a `main` runs the same through
# eval or is refused, but for those too slow to interpret in the time this
# check has (the benchmarks and the long fuzzers; each finishes, slowly).
slow="bench/fib.lmn bench/nbody.lmn bench/nbody_array.lmn bench/pipeline.lmn bench/sieve.lmn fuzz/formats.lmn fuzz/numbers.lmn fuzz/regexes.lmn"
corpus=$(grep -l '^fn main' $programs | grep -v '^selfhost/tests/eval/' | grep -v '^bench/agent/' | grep -vxF "$(echo $slow | tr ' ' '\n')")
ran=0 refused=0
check "corpus programs run the same through eval or are refused" eval_corpus -- $corpus
echo "eval: $ran programs, $refused refused"
# every Prim C generation knows, eval runs or refuses (eval_prims.handled)
cg_prims=$(sed -n '/^fn prim(/,/^}/p' selfhost/cgen.lmn | grep -o '"\(keep\|\(array\|chan\|atomic\|shared\|map\|list\|str\|bytes\|int\|uint\|fixed\|float\|bool\|cap\)_[a-z0-9_]*\)"' | tr -d '"' | sort -u)
ev_prims=$(awk '/^pub fn (in_eval|refused|here)\(\)/{on=1} on{print} on&&/^}/{on=0}' selfhost/eval_prims.lmn | grep -o '"[a-z][a-z0-9_]*"' | tr -d '"' | sort -u)
missing=$(echo "$cg_prims" | grep -vxF "$ev_prims" || true)
if [ -n "$missing" ]; then
  echo "eval lacks these built-ins C generation has (add them to selfhost/eval_prims.lmn, or to its refused list):" $missing
  failed=1
else
  echo "eval knows all $(echo "$cg_prims" | wc -l | tr -d ' ') built-ins of C generation"
fi
if [ -d "$book" ]; then
  examples=$(find "$book" -name '*.lmn' | sort)
  book_only=$(grep -l '^// limen-only' $examples 2> /dev/null || true)
  examples=$(echo "$examples" | grep -vxF "$book_only")
  limen_only="$limen_only $book_only"
  check "book examples parse the same" compare "$astdump" parse -- $examples
  check "book examples load the same" compare_load -- $examples
  check "book examples check the same" compare_check -- $examples
  check "book examples lower the same" compare_ir -- $examples
  # the examples the book runs with `limen run main.lmn`, a seed and a
  # file on stdin at most, through eval with that seed and file
  ran=0 refused=0 n=0 bad=0
  for d in "$book"/*/; do
    line=$(grep -m1 -E '^\$ limen run main\.lmn( --seed [0-9]+)?( < input\.txt)?$' "$d/commands" 2> /dev/null) || continue
    eval_seed=$(echo "$line" | sed -n 's/.*--seed \([0-9]*\).*/\1/p')
    eval_input=
    case "$line" in *input.txt) eval_input="$d/input.txt" ;; esac
    n=$((n + 1))
    eval_corpus "${d%/}" main.lmn || bad=$((bad + 1))
  done
  eval_seed= eval_input=
  echo "$((n - bad))/$n book examples run the same through eval (eval: $ran programs, $refused refused)"
  [ "$bad" -eq 0 ] || failed=1
  check "book examples compile to the same C" compare_c -- $examples
  check "book examples give the same JSON" compare_json -- $examples
  check "book examples format the same" compare_fmt -- $examples
  check "book examples are written the same by fmt --write" compare_fmt_write -- $examples
  check "book examples are documented the same" compare_doc -- $examples
  check "book examples get the same MCP answers" compare_mcp -- $examples
  book_tests=$(grep -l '^test \|^bench ' $examples)
  check "book test binaries compile to the same C" compare_test_c -- $book_tests
  # programs built by both compilers, run: concurrency, HTTP, TLS, JSON,
  # SQL, C calls, embedded files, files, running programs, defer, catch,
  # dyn, tests
  runs=0 bad_runs=0
  run() {
    runs=$((runs + 1))
    compare_run "$book/$1" "$2" $3 || bad_runs=$((bad_runs + 1))
  }
  run ch13-01-group main.lmn
  run ch13-03-channels main.lmn
  run ch13-04-select main.lmn
  run ch13-05-deadline main.lmn
  run ch14-01-files main.lmn "--grant fs=work"
  run ch14-02-http main.lmn "--grant listen=127.0.0.1:0 --grant net=127.0.0.1"
  run ch14-03-tls main.lmn
  run ch14-04-json main.lmn
  run ch14-05-sql main.lmn
  run ch15-01-strtol main.lmn "--grant foreign=c"
  run ch15-02-more-c main.lmn "--grant foreign=c"
  run ch12-08-embed main.lmn
  run ch12-06-exec main.lmn "--grant exec=echo --grant exec=ls"
  run ch08-07-defer main.lmn
  run ch08-06-catch main.lmn
  run ch10-05-dyn main.lmn
  for t in ch11-01-tests/slug.lmn ch11-02-failing/slug.lmn; do
    runs=$((runs + 1))
    compare_tests "$book/$(dirname "$t")" "$(basename "$t")" || bad_runs=$((bad_runs + 1))
  done
  echo "$((runs - bad_runs))/$runs programs run the same built by either compiler"
  [ "$bad_runs" -eq 0 ] || failed=1
else
  echo "skipped the book's examples: no $book"
fi
# Git dependencies (selfhost/gitdeps.lmn against src/package.ml): a
# package depending on a local repository, each compiler with a cache of its
# own. Fetching by tag and by commit, the lock a build writes and later loads
# reuse, a changed cached copy, a lost cache, a malformed lock, a missing tag
# and a commit that is not there: same output, diagnostics, exit status and
# limen.lock. The Limen compiler runs through `limen`, as installed.
gw="$out/git"
mkdir -p "$gw/repo"
(cd "$gw/repo" && git init -q && printf 'pub fn hi() -> Str {\n    "hi"\n}\n' > lib.lmn && mkdir sub && echo x > sub/f \
  && ln -s lib.lmn link && git add -A && git -c user.email=check@limen -c user.name=check commit -qm one && git tag v1)
# git_app TABLE: the program, for both compilers, depending on the
# repository as TABLE says (`tag = "v1"`)
git_app() {
  for who in want got; do
    rm -rf "$gw/app-$who"
    mkdir -p "$gw/app-$who"
    printf '[package]\nname = "app"\n\n[dependencies]\nlib = { git = "file://%s/repo", %s }\n' "$gw" "$1" > "$gw/app-$who/limen.toml"
    printf 'use lib\n\nfn main(root: Root) {\n    root.stdout.print(lib.hi())\n}\n' > "$gw/app-$who/main.lmn"
  done
}
# compare_git LABEL ARGS...: both compilers on the program, then its lock;
# each one's directories read the same in the output
compare_git() {
  label=$1
  shift
  (cd "$gw/app-want" && LIMEN_CACHE="$gw/cache-want" "$limen_abs" "$@") > "$out/want" 2> "$out/want.err" && echo "exit 0" >> "$out/want" || echo "exit $?" >> "$out/want"
  (cd "$gw/app-got" && LIMEN_CACHE="$gw/cache-got" routed "$@") > "$out/got" 2> "$out/got.err" && echo "exit 0" >> "$out/got" || echo "exit $?" >> "$out/got"
  for who in want got; do
    if [ -f "$gw/app-$who/limen.lock" ]; then cat "$gw/app-$who/limen.lock" >> "$out/$who"; fi
    sed -e "s|cache-$who|cache-X|g" -e "s|app-$who|app-X|g" "$out/$who" > "$out/$who.s" && mv "$out/$who.s" "$out/$who"
    sed -e "s|cache-$who|cache-X|g" -e "s|app-$who|app-X|g" "$out/$who.err" > "$out/$who.s" && mv "$out/$who.s" "$out/$who.err"
  done
  same "git dependency: $label"
}
git_n=0 git_bad=0
git_case() {
  git_n=$((git_n + 1))
  compare_git "$@" || git_bad=$((git_bad + 1))
}
git_app 'tag = "v1"'
git_case "check, fetching" check main.lmn
git_case "check --json" check --json main.lmn
git_case "build writes the lock" build main.lmn --emit-c -o out
git_case "build with the lock" build main.lmn --emit-c -o out
git_case "caps" caps main.lmn
for d in "$gw"/cache-want/git/*/*/ "$gw"/cache-got/git/*/*/; do echo changed >> "$d/lib.lmn"; done
git_case "a changed cached copy" check main.lmn
rm -rf "$gw/cache-want" "$gw/cache-got"
git_case "the locked commit fetched again" check main.lmn
for who in want got; do echo "not a lock line" >> "$gw/app-$who/limen.lock"; done
git_case "a malformed lock" check main.lmn
git_app 'tag = "v9"'
git_case "a missing tag" build main.lmn --emit-c -o out
commit=$(git -C "$gw/repo" rev-parse HEAD)
git_app "commit = \"$(echo "$commit" | cut -c1-7)\""
git_case "a short commit" build main.lmn --emit-c -o out
git_app 'commit = "deadbee"'
git_case "a commit not there" check main.lmn
# Packages with dependencies of their own: three levels, the later of two
# versions, conflicts, a circle, capabilities, C and an undeclared one.
# pkg NAME TAG LIMEN.TOML USES...: NAME released at TAG in $gw/NAME, whose
# v() says so and what those it uses say; @ in LIMEN.TOML is $gw
pkg() {
  n=$1 tag=$2 toml=$3
  shift 3
  [ -d "$gw/$n" ] || { mkdir -p "$gw/$n" && git -C "$gw/$n" init -q; }
  printf "$toml" | sed "s|@|file://$gw|g" > "$gw/$n/limen.toml"
  {
    for u in "$@"; do echo "use $u"; done
    printf '\npub fn v() -> Str {\n    "%s %s"' "$n" "$tag"
    for u in "$@"; do printf ' + " " + %s.v()' "$u"; done
    printf '\n}\n'
    cat "$gw/extra" 2> /dev/null || true
  } > "$gw/$n/$n.lmn"
  rm -f "$gw/extra"
  git -C "$gw/$n" add -A
  git -C "$gw/$n" -c user.email=check@limen -c user.name=check commit -qm "$tag"
  git -C "$gw/$n" tag "$tag"
}
# pkg_app LIMEN.TOML USES...: the program for both compilers; with no USES
# the files it has stay, limen.lock too
pkg_app() {
  toml=$1
  shift
  for who in want got; do
    [ "$#" -eq 0 ] || rm -rf "$gw/app-$who"
    mkdir -p "$gw/app-$who"
    printf "$toml" | sed "s|@|file://$gw|g" > "$gw/app-$who/limen.toml"
    [ "$#" -eq 0 ] || {
      for u in "$@"; do echo "use $u"; done
      printf '\nfn main(root: Root) {\n'
      for u in "$@"; do echo "    root.stdout.print($u.v())"; done
      echo '}'
    } > "$gw/app-$who/main.lmn"
  done
}
at() { printf '%s' "$1 = { git = \"@/$1\", tag = \"$2\" }\n"; }
D='[dependencies]\n'
pkg color v1.0.0 ''
pkg color v1.4.0 ''
pkg color v2.0.0 ''
pkg table v1.0.0 "$D$(at color v1.0.0)" color
pkg table v1.1.0 "$D$(at color v1.4.0)" color
pkg table v1.2.0 ''
pkg report v1.0.0 "$D$(at table v1.0.0)\n[later]\nx = \"y\"\n" table
printf '\npub fn dial(net: Net) -> Bool {\n    net.connect("localhost:1").is_ok()\n}\n' > "$gw/extra"
pkg socket v1.0.0 ''
pkg fetch v1.0.0 "$D"'socket = { git = "@/socket", tag = "v1.0.0", caps = ["net", "a later one"], later = "x" }\n[caps]\nsocket = ["net"]\n[trust]\nforeign = ["x"]\n' socket
printf '\nforeign "c" {\n    fn getpid() -> Int32\n}\n\npub fn pid(f: Foreign) -> Int {\n    getpid(f).to_int()\n}\n' > "$gw/extra"
pkg cfun v1.0.0 ''
pkg wrap v1.0.0 "$D$(at cfun v1.0.0)" cfun
pkg ringa v1 "$D$(at ringb v1)" ringb
pkg ringb v1 "$D$(at ringa v1)" ringa
pkg lean v1 '' color
pkg away v1 "$D"'mine = { path = "../../../.." }\n' mine
pkg roots v1 '[embed]\nroots = ["x"]\n'
pkg torn v1 "$D"'mine = { tag = "v1" }\n'
pkg same v1 "$D"'color = { git = "@/table", tag = "v1.0.0" }\n'
pkg_app "$D$(at report v1.0.0)" report
git_case "three levels, checked" check main.lmn
git_case "three levels, built" build main.lmn --emit-c -o out
git_case "three levels, with the lock" build main.lmn --emit-c -o out
git_case "three levels, run" run main.lmn
pkg_app "$D$(at report v1.0.0)$(at color v1.4.0)"
git_case "a later version from the program" run main.lmn
pkg_app "$D$(at report v1.0.0)$(at table v1.2.0)"
git_case "a later version that needs less" run main.lmn
git_case "caps of a tree" caps main.lmn
git_case "caps --json of a tree" caps --json main.lmn
pkg_app "$D$(at report v1.0.0)$(at color v2.0.0)"
git_case "versions that do not fit" check main.lmn
git_case "versions that do not fit, --json" check --json main.lmn
pkg_app "$D$(at report v1.0.0)"'color = { git = "@/color", commit = "'"$(git -C "$gw/color" rev-parse v2.0.0)"'" }\n'
git_case "the program's commit for everybody" run main.lmn
pkg_app "$D$(at table v1.0.0)$(at same v1)" table same
git_case "two packages of one name" check main.lmn
pkg_app "$D$(at ringa v1)" ringa
git_case "a circle" check main.lmn
pkg_app "$D$(at table v1.0.0)" color
git_case "using a package not listed" check main.lmn
pkg_app "$D$(at lean v1)$(at color v1.0.0)" lean
git_case "a package that does not list what it uses" check main.lmn
for bad in away roots torn; do
  pkg_app "$D$(at $bad v1)" $bad
  git_case "a package's limen.toml: $bad" check main.lmn
done
pkg_app "$D"'fetch = { git = "@/fetch", tag = "v1.0.0", caps = ["net"] }\n' fetch
git_case "a capability nobody granted" check main.lmn
pkg_app "$D"'fetch = { git = "@/fetch", tag = "v1.0.0", caps = ["net"] }\n[caps]\nsocket = ["net"]\n'
git_case "a capability granted" run main.lmn
git_case "caps of what it brings" caps main.lmn
for who in want got; do sed "s|file://$gw/socket|https://example.com/socket|" "$gw/app-$who/limen.lock" > "$gw/lock" && cp "$gw/lock" "$gw/app-$who/limen.lock"; done
git_case "a package from another repository" check main.lmn
for bad in 'old = ["net"]' 'fetch = []' 'socket = "net"' 'socket = ["foreign"]' 'socket = ["nett"]' 'socket = []\nsocket = []' 'socket = []\n[trust]\nforeign = ["old"]'; do
  pkg_app "$D$(at fetch v1.0.0)[caps]\n$bad\n" fetch
  git_case "[caps] $bad" check main.lmn
done
pkg_app "$D$(at wrap v1.0.0)" wrap
git_case "C nobody trusted" check main.lmn
pkg_app "$D$(at wrap v1.0.0)"'[trust]\nforeign = ["cfun"]\n'
git_case "C trusted" run main.lmn
git_case "caps with C" caps main.lmn
pkg_app "$D$(at wrap v1.0.0)"'[caps]\ncfun = ["foreign=z"]\n[trust]\nforeign = ["cfun"]\n'
git_case "C of another library" check main.lmn
if [ -n "$(ls "$gw/cache-got/git" | grep '^tmp-')" ]; then
  echo "git dependency: a failed fetch left $(ls "$gw/cache-got/git" | grep '^tmp-') in the cache"
  git_bad=$((git_bad + 1))
fi
echo "$((git_n - git_bad))/$git_n git dependency cases give the same results"
[ "$git_bad" -eq 0 ] || failed=1
# The package index (selfhost/registry.lmn against src/registry.ml): an
# index directory and git repositories made here. `index entry` on a
# package with a limen.toml, a pure one, one with no remote, one that calls
# C, one that does not check and the ones it refuses; `search` on a
# directory, a file, a git repository and the hosted index (git's insteadOf
# points it at the local one), with the errors; `add` with the latest and a
# chosen version, into an existing limen.toml and a new one, and the ones it
# refuses. Same output, errors, exit status, limen.toml and limen.lock; each
# compiler has a cache and programs of its own.
rw="$out/registry"
mkdir -p "$rw/index" "$rw/plain"
rg() {
  r=$1
  shift
  git -C "$rw/$r" -c user.name=check -c user.email=check@limen "$@" > /dev/null 2>&1
}
# reg_case LABEL DIR ARGS...: both compilers in $rw/DIR, or in $rw/DIR-want
# and $rw/DIR-got and then their limen.toml and limen.lock
reg_case() {
  label=$1 dir=$2
  shift 2
  for who in want got; do
    d="$rw/$dir"
    [ -d "$rw/$dir-$who" ] && d="$rw/$dir-$who"
    if [ "$who" = want ]; then
      (cd "$d" && LIMEN_CACHE="$rw/cache-want" "$limen_abs" "$@") > "$out/want" 2> "$out/want.err" && echo "exit 0" >> "$out/want" || echo "exit $?" >> "$out/want"
    else
      (cd "$d" && LIMEN_CACHE="$rw/cache-got" routed "$@") > "$out/got" 2> "$out/got.err" && echo "exit 0" >> "$out/got" || echo "exit $?" >> "$out/got"
    fi
    for f in limen.toml limen.lock; do
      if [ "$d" != "$rw/$dir" ] && [ -f "$d/$f" ]; then
        echo "--- $f" >> "$out/$who"
        cat "$d/$f" >> "$out/$who"
      fi
    done
    for f in "$out/$who" "$out/$who.err"; do
      sed -e "s|-$who|-X|g" "$f" > "$f.s" && mv "$f.s" "$f"
    done
  done
  reg_n=$((reg_n + 1))
  same "package index: $label" || reg_bad=$((reg_bad + 1))
}
# reg_app NAME [LIMEN.TOML]: a program for each compiler
reg_app() {
  for who in want got; do
    rm -rf "$rw/$1-$who"
    mkdir -p "$rw/$1-$who"
    if [ -n "$2" ]; then printf "$2" > "$rw/$1-$who/limen.toml"; fi
  done
}
reg_n=0 reg_bad=0
for r in color peek mover cfun broken rooty; do
  mkdir -p "$rw/$r"
  rg "$r" init -q
done
printf '[package]\nname = "color"\ndescription = "Colors for terminal output"\n' > "$rw/color/limen.toml"
printf 'pub fn name() -> Str {\n    "red"\n}\n' > "$rw/color/color.lmn"
rg color add -A
rg color commit -qm one
rg color tag v1.2.0
rg color remote add origin "file://$rw/color"
printf 'pub fn name() -> Str {\n    "red"\n}\n\npub fn red(out: Stdout, s: Str) {\n    out.print(s)\n}\n' > "$rw/color/color.lmn"
reg_case "entry with uncommitted changes" color index entry
rg color commit -qam two
reg_case "entry with no tag" color index entry
rg color tag v1.10.0
reg_case "entry" color index entry
(cd "$rw/color" && "$limen_abs" index entry > "$rw/index/color-1.10.0.toml" 2> /dev/null)
rg color checkout -q v1.2.0
reg_case "entry, pure" color index entry
(cd "$rw/color" && "$limen_abs" index entry > "$rw/index/color-1.2.0.toml" 2> /dev/null)
printf 'pub fn peek(fs: Fs) -> Bool {\n    fs.exists("x")\n}\n' > "$rw/peek/peek.lmn"
mkdir -p "$rw/peek/sub"
rg peek add -A
rg peek commit -qm one
rg peek tag v1
reg_case "entry with no remote" peek index entry
reg_case "entry of another directory" color index entry ../peek
reg_case "entry below the top" peek/sub index entry
reg_case "entry outside a repository" plain index entry
reg_case "entry of no directory" plain index entry nowhere
printf 'foreign "c" {\n    fn getpid() -> Int32\n}\n\npub fn pid(f: Foreign) -> Int {\n    getpid(f).to_int()\n}\n' > "$rw/cfun/cfun.lmn"
rg cfun add -A
rg cfun commit -qm one
rg cfun tag v0.1.0
reg_case "entry, calls C" cfun index entry
printf 'pub fn f() -> Int {\n    "no"\n}\n' > "$rw/broken/broken.lmn"
rg broken add -A
rg broken commit -qm one
rg broken tag v1
reg_case "entry that does not check" broken index entry
printf 'pub fn f(root: Root) {\n    root.stdout.print("hi")\n}\n' > "$rw/rooty/rooty.lmn"
rg rooty add -A
rg rooty commit -qm one
rg rooty tag v1
reg_case "entry that takes Root" rooty index entry
printf '[[package]]\nname = "%s"\ngit = "file://%s/%s"\ntag = "%s"\ncommit = "%s"\ndescription = "%s"\ncaps = [%s]\n' \
  peek "$rw" peek v1 "$(git -C "$rw/peek" rev-parse v1)" "Looks for a file" "" > "$rw/index/peek.toml"
printf 'pub fn hi() -> Str {\n    "one"\n}\n' > "$rw/mover/mover.lmn"
rg mover add -A
rg mover commit -qm one
rg mover tag v1
printf '[[package]]\nname = "mover"\ngit = "file://%s/mover"\ntag = "v1"\ncommit = "%s"\ndescription = "Says hi"\n' "$rw" "$(git -C "$rw/mover" rev-parse v1)" > "$rw/index/mover.toml"
printf 'pub fn hi() -> Str {\n    "two"\n}\n' > "$rw/mover/mover.lmn"
rg mover commit -qam two
rg mover tag -f v1
printf '[[package]]\nname = "cfun"\ngit = "file://%s/cfun"\ntag = "v0.1.0"\ncommit = "%s"\ndescription = "The process id, from C"\ncaps = ["foreign"]\n' "$rw" "$(git -C "$rw/cfun" rev-parse v0.1.0)" > "$rw/index/cfun.toml"
export LIMEN_INDEX="$rw/index"
reg_case "search" plain search
reg_case "search for words" plain search terminal COLORS
reg_case "search for nothing there" plain search nothing-like-this
reg_app app '[package]\nname = "app"\n\n[dependencies]\n\n[grants]\nenv = ["HOME"]\n'
reg_case "add" app add color
reg_case "add twice" app add color
reg_case "add beside one with a lock line" app add cfun
reg_app new
reg_case "add a version to a new limen.toml" new add color@1.2.0
reg_case "add a version not there" new add color@v9
reg_case "add a package not there" new add nosuch
reg_case "add one that uses more than listed" new add peek
reg_case "add one whose tag moved" new add mover
reg_app lib '[package]\nname = "lib"\n[grants]\nenv = ["HOME"]'
reg_case "add one that calls C" lib add cfun
# packages that bring others: what they take goes to [caps], C is named, a
# package listed now takes its [caps] along, and nothing is written when the
# versions do not fit
for r in socket fetch wrap out lean; do
  mkdir -p "$rw/$r"
  rg $r init -q
  rg $r remote add origin "file://$rw/$r"
done
printf 'pub fn dial(net: Net) -> Bool {\n    net.connect("localhost:1").is_ok()\n}\n' > "$rw/socket/socket.lmn"
printf 'use color\nuse socket\n\npub fn get(net: Net) -> Bool {\n    socket.dial(net) && color.name() == ""\n}\n' > "$rw/fetch/fetch.lmn"
printf '[dependencies]\nsocket = { git = "file://%s/socket", tag = "v1.0.0", caps = ["net"] }\ncolor = { git = "file://%s/color", tag = "v1.2.0" }\n' "$rw" "$rw" > "$rw/fetch/limen.toml"
printf 'use cfun\n\npub fn pid(f: Foreign) -> Int {\n    cfun.pid(f)\n}\n' > "$rw/wrap/wrap.lmn"
printf '[dependencies]\ncfun = { git = "file://%s/cfun", tag = "v0.1.0" }\n[trust]\nforeign = ["cfun"]\n' "$rw" > "$rw/wrap/limen.toml"
printf 'pub fn f() -> Int {\n    1\n}\n' > "$rw/out/out.lmn"
printf '[dependencies]\ncolor = { path = "../color" }\n' > "$rw/out/limen.toml"
mkdir -p "$rw/lean/old"
printf 'use old\n\npub fn f() -> Str {\n    old.f()\n}\n' > "$rw/lean/lean.lmn"
printf 'use color\n\npub fn f() -> Str {\n    color.name()\n}\n' > "$rw/lean/old/old.lmn"
printf '[dependencies]\nold = { path = "old" }\ncolor = { git = "file://%s/color", tag = "v1.2.0" }\n' "$rw" > "$rw/lean/limen.toml"
for r in socket fetch wrap out lean; do
  rg $r add -A
  rg $r commit -qm one
  rg $r tag v1.0.0
  reg_case "entry of $r" $r index entry
  (cd "$rw/$r" && "$limen_abs" index entry > "$rw/index/$r.toml" 2> /dev/null && echo 'later = "a field of a later version"' >> "$rw/index/$r.toml") || rm -f "$rw/index/$r.toml"
done
reg_app brings
reg_case "add one that brings others" brings add fetch
reg_case "add one that brings C" brings add wrap
reg_case "add what another brought" brings add socket
reg_app fits '[dependencies]\ncolor = { git = "file://'"$rw"'/color", tag = "v0.9.0" }\n'
rg color tag v0.9.0 v1.2.0
reg_case "add one whose versions do not fit" fits add fetch
printf '[[package]]\nname = "x"\ngit = "ftp://x"\ntag = "v1"\ncommit = "abcdef0"\n' > "$rw/bad.toml"
for bad in '[package]\nname = "x"\n' '[[package]]\nname = "x"\ngit = "https://x"\ntag = "v1"\n' '[[package]]\nname = "x"\nhome = "y"\n' \
  '[[package]]\nname = "X"\ngit = "https://x"\ntag = "v1"\ncommit = "abcdef0"\n' '[[package]]\nname = "x"\ngit = "https://x"\ntag = "v1"\ncommit = "abcdef0"\ncaps = ["root"]\n' \
  '[[package]]\nname = "x"\ngit = "https://x"\ntag = "v1"\ncommit = "abcdef0"\n[[package]]\nname = "x"\ngit = "https://y"\ntag = "v1"\ncommit = "abcdef1"\n' '[[package]]\nname = 1\n'; do
  printf "$bad" > "$rw/bad.toml"
  LIMEN_INDEX="$rw/bad.toml"
  reg_case "a malformed index: $(printf "$bad" | tr '\n' ' ')" plain search
done
LIMEN_INDEX="$rw/plain"
reg_case "an index with no files" plain search
LIMEN_INDEX="no such index"
reg_case "an index that is not there" plain search
LIMEN_INDEX="file://$rw/nowhere"
reg_case "an unreachable index" plain search
rg index init -q
rg index add -A
rg index commit -qm index
LIMEN_INDEX="file://$rw/index"
reg_case "a git index" plain search color
reg_app hosted
LIMEN_INDEX=
GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="url.file://$rw/index.insteadOf" GIT_CONFIG_VALUE_0="https://github.com/AlfonsoCampodonico/limen-index.git"
export GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0
reg_case "the hosted index" hosted add color
GIT_CONFIG_KEY_0="url.file://$rw/nowhere.insteadOf"
reg_case "the hosted index, unreachable" plain search
unset LIMEN_INDEX GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0
echo "$((reg_n - reg_bad))/$reg_n package index cases give the same results"
[ "$reg_bad" -eq 0 ] || failed=1
# The commands that only the compiler written in Limen has for packages
# (selfhost/pkgcmds.lmn): what they say and write is in expected.txt.
pk=selfhost/tests/pkgcmds
if sh $pk/run.sh "$out/limen-tsc" "$out/pkgcmds" > "$out/got" 2> "$out/got.err" && diff $pk/expected.txt "$out/got"; then
  echo "limen update, remove and deps say and write what $pk/expected.txt has"
else
  echo "differs: limen update, remove and deps ($pk/expected.txt)"
  cat "$out/got.err"
  failed=1
fi
# The front-end stamp's check is long, so it is not run by default:
# CHECK_STAMP=1 runs it.
if [ -n "${CHECK_STAMP:-}" ]; then
# The front-end stamp (selfhost/stamp.lmn), which only the compiler
# written in Limen has: what a command said of a program, kept with every
# input that decided it. A command answered from its stamp must say what
# the command run in full says, and must not be answered from it once an
# input has changed. LIMEN_PHASES tells which it was: a run answered from
# its stamp prints `limen: phase stamp ... (hit ...)` and no `parse` phase.
#
# st_run WHO STAMP PHASES DIR ARGS...: the Limen compiler in DIR with
# LIMEN_STAMP and LIMEN_PHASES so, the cache in $out/stamps: stdout and the
# status in $out/WHO, stderr in $out/WHO.err, its phase lines in
# $out/WHO.phases
st_run() {
  st_who=$1 st_stamp=$2 st_phases=$3 st_dir=$4
  shift 4
  (
    cd "$st_dir"
    LIMEN_STAMP=$st_stamp LIMEN_PHASES=$st_phases LIMEN_CACHE="$out/stamps"
    export LIMEN_STAMP LIMEN_PHASES LIMEN_CACHE
    tsc "$@"
  ) > "$out/$st_who" 2> "$out/$st_who.all" && echo "exit 0" >> "$out/$st_who" || echo "exit $?" >> "$out/$st_who"
  grep '^limen: phase ' "$out/$st_who.all" > "$out/$st_who.phases" || true
  grep -v '^limen: phase ' "$out/$st_who.all" > "$out/$st_who.err" || true
}
# st_same LABEL: got is want, stdout, stderr and status
st_same() {
  if cmp -s "$out/want" "$out/got" && cmp -s "$out/want.err" "$out/got.err"; then return 0; fi
  echo "differs: $1"
  diff "$out/want" "$out/got" | head -6
  diff "$out/want.err" "$out/got.err" | head -6
  return 1
}
# st_hit: the last `got` was answered from its stamp, with no front end
st_hit() {
  grep -q '^limen: phase stamp .*(hit' "$out/got.phases" && ! grep -qE '^limen: phase (parse|check|cgen)' "$out/got.phases"
}
# st_full: the last `got` ran in full
st_full() {
  grep -q '^limen: phase parse' "$out/got.phases"
}

# stamped_check DIR FILE: `check` and `check --json` in full, then writing
# the stamp, then with the stamp there: the same stdout, stderr and status
# each time, and a program that checks is answered from its stamp
stamped_check() {
  ok=0
  for args in "check" "check --json"; do
    rm -rf "$out/stamps"
    st_run want off "" "$1" $args "$2"
    st_run got on "" "$1" $args "$2"
    st_same "$1/$2 ($args, writing the stamp)" || ok=1
    st_run got on 1 "$1" $args "$2"
    st_same "$1/$2 ($args, with the stamp)" || ok=1
    if grep -q '^exit 0$' "$out/want" && ! st_hit; then
      echo "not answered from its stamp: $1/$2 ($args)"
      cat "$out/got.phases"
      ok=1
    fi
  done
  rm -rf "$out/stamps"
  return $ok
}

# stamped_build DIR FILE: `build` in full, then writing the stamp, then
# with the stamp there: the same stdout, stderr and status, and where
# there is a binary, the binary the build with no stamp made, found
# without generating C
stamped_build() {
  ok=0
  rm -rf "$out/stamps" "$out/sb0" "$out/sb1" "$out/sb2"
  st_run want off "" "$1" build "$2" -o "$out/sb0"
  rm -rf "$out/stamps"
  st_run got on "" "$1" build "$2" -o "$out/sb1"
  st_same "$1/$2 (build, writing the stamp)" || ok=1
  st_run got on 1 "$1" build "$2" -o "$out/sb2"
  st_same "$1/$2 (build, with the stamp)" || ok=1
  if [ -f "$out/sb0" ]; then
    if ! st_hit; then
      echo "not built from its stamp: $1/$2"
      cat "$out/got.phases"
      ok=1
    fi
    if ! cmp -s "$out/sb0" "$out/sb1" || ! cmp -s "$out/sb1" "$out/sb2"; then
      echo "differs: $1/$2 (the binaries)"
      ok=1
    fi
  elif [ -f "$out/sb1" ] || [ -f "$out/sb2" ]; then
    echo "differs: $1/$2 (a binary only with the stamp)"
    ok=1
  fi
  rm -rf "$out/stamps" "$out/sb0" "$out/sb1" "$out/sb2"
  return $ok
}

check "files check the same with a stamp" stamped_check -- $programs
check "edge cases check the same with a stamp" stamped_check -- $load_cases $check_cases $c_cases
# every program built costs a run of the C compiler, so a sample, and all
# of them with CHECK_STAMP_ALL=1
if [ -n "${CHECK_STAMP_ALL:-}" ]; then
  check "files build the same with a stamp" stamped_build -- $programs $c_cases
else
  check "files build the same with a stamp (a sample; CHECK_STAMP_ALL=1 for all)" stamped_build -- $(echo "$programs" | awk 'NR % 25 == 1') examples/todo_api.lmn selfhost/tests/c/embed/main.lmn
fi

# Then what must not be answered from a stamp. A package with a module of
# its own, a dependency, an embedded file and an embedded directory, and a
# module of the standard library: after each change the command runs in
# full and says what it says with no stamp, and the run after that is
# answered from the stamp again.
st=$out/st
rm -rf "$st" "$out/stamps"
mkdir -p "$st/app/assets" "$st/dep"
printf '[package]\nname = "app"\n\n[dependencies]\ndep = { path = "../dep", caps = [] }\n' > "$st/app/limen.toml"
printf '[package]\nname = "dep"\n' > "$st/dep/limen.toml"
printf 'pub fn two() -> Int {\n    2\n}\n' > "$st/dep/dep.lmn"
printf 'pub fn greeting() -> Str {\n    "hello"\n}\n' > "$st/app/helper.lmn"
printf 'one\n' > "$st/app/data.txt"
printf 'a\n' > "$st/app/assets/a.txt"
cat > "$st/app/main.lmn" <<'LMN'
use dep
use helper
use json

fn main(root: Root) {
    let out = root.stdout
    out.print(helper.greeting())
    out.write(embed("data.txt"))
    out.print("{embed_dir("assets").len()} {dep.two()}")
    out.print(json.encode([1, 2]))
}
LMN
st_n=0 st_bad=0
# st_case LABEL WANT ARGS...: the command with no stamp and with stamps,
# which must say the same; WANT is `full` or `hit`, which the run with
# stamps must have been
st_case() {
  st_label=$1 st_want=$2
  shift 2
  st_n=$((st_n + 1))
  mv "$out/stamps" "$out/stamps.kept" 2> /dev/null || true
  st_run want off "" "$st/app" "$@"
  rm -rf "$out/stamps"
  mv "$out/stamps.kept" "$out/stamps" 2> /dev/null || true
  st_run got on 1 "$st/app" "$@"
  if ! st_same "the stamp: $st_label"; then
    st_bad=$((st_bad + 1))
  elif ! "st_$st_want"; then
    echo "the stamp: $st_label: not $st_want"
    cat "$out/got.phases"
    st_bad=$((st_bad + 1))
  fi
}
# st_changed LABEL: `check` and `build` each run in full once, then from
# their stamps
st_changed() {
  st_case "$1 (check)" full check main.lmn
  st_case "$1 (check again)" hit check main.lmn
  st_case "$1 (build)" full build main.lmn -o "$out/st.bin"
  st_case "$1 (build again)" hit build main.lmn -o "$out/st.bin"
}
st_changed "a new program"
if [ "$("$out/st.bin" --no-sandbox 2>&1)" != "$(printf 'hello\none\n1 2\n[1,2]')" ]; then
  echo "the stamp: the program built says: $("$out/st.bin" --no-sandbox 2>&1)"
  st_bad=$((st_bad + 1))
fi
printf '// more\n' >> "$st/app/main.lmn"
st_changed "the main file edited"
printf 'pub fn greeting() -> Str {\n    "good day"\n}\n' > "$st/app/helper.lmn"
st_changed "a module edited"
printf 'pub fn two() -> Int {\n    3\n}\n' > "$st/dep/dep.lmn"
st_changed "a dependency's file edited"
printf 'two\n' > "$st/app/data.txt"
st_changed "an embedded file edited"
printf 'b\n' > "$st/app/assets/b.txt"
st_changed "a file added to an embedded directory"
printf '# a comment\n' >> "$st/app/limen.toml"
st_changed "limen.toml edited"
printf '[package]\nname = "dep"\nversion = "2"\n' > "$st/dep/limen.toml"
st_changed "a dependency's limen.toml edited"
if [ "$("$out/st.bin" --no-sandbox 2>&1)" != "$(printf 'good day\ntwo\n2 3\n[1,2]')" ]; then
  echo "the stamp: the program built after the changes says: $("$out/st.bin" --no-sandbox 2>&1)"
  st_bad=$((st_bad + 1))
fi
# a module beside the program comes before the standard library's
printf 'pub fn encode(x: List[Int]) -> Str {\n    "mine"\n}\n' > "$st/app/json.lmn"
st_changed "a module that shadows the standard library's"
if [ "$("$out/st.bin" --no-sandbox 2>&1)" != "$(printf 'good day\ntwo\n2 3\nmine')" ]; then
  echo "the stamp: the program with its own json says: $("$out/st.bin" --no-sandbox 2>&1)"
  st_bad=$((st_bad + 1))
fi
rm "$st/app/json.lmn"
st_changed "the shadowing module removed"
# an error is answered from the stamp too, and mending it is seen
printf 'pub fn greeting() -> Str {\n    1\n}\n' > "$st/app/helper.lmn"
st_case "an error" full check main.lmn
st_case "an error again" hit check main.lmn
st_case "an error (build)" full build main.lmn -o "$out/st.bin"
st_case "an error again (build)" hit build main.lmn -o "$out/st.bin"
printf 'pub fn greeting() -> Str {\n    "good day"\n}\n' > "$st/app/helper.lmn"
st_changed "the error mended"
# limen.toml removed: the program is no package any more, and its
# dependency is not found
mv "$st/app/limen.toml" "$st/limen.toml.kept"
st_case "limen.toml removed" full check main.lmn
st_case "limen.toml removed, again" hit check main.lmn
mv "$st/limen.toml.kept" "$st/app/limen.toml"
st_changed "limen.toml back"
# the flags are part of which stamp it is
st_case "check --json after check" full check --json main.lmn
st_case "check --json again" hit check --json main.lmn
st_case "build --tests after build" full build --tests main.lmn -o "$out/st.bin"
st_case "build --tests again" hit build --tests main.lmn -o "$out/st.bin"
# and so is the environment a build depends on: another C compiler (the
# same one under another name) is another stamp, and another binary
st_cc=$(command -v "${CC:-cc}")
ln -s "$st_cc" "$out/st-cc"
st_n=$((st_n + 2))
(
  CC="$out/st-cc"
  export CC
  st_run got on 1 "$st/app" build main.lmn -o "$out/st.bin"
  st_full || { echo "the stamp: another CC: not full"; cat "$out/got.phases"; exit 1; }
  st_run got on 1 "$st/app" build main.lmn -o "$out/st.bin"
  st_hit || { echo "the stamp: another CC again: not hit"; cat "$out/got.phases"; exit 1; }
) || st_bad=$((st_bad + 1))
st_case "the first CC again" hit build main.lmn -o "$out/st.bin"
# a binary gone from the cache is built again, whatever the stamp says
for f in "$out/stamps"/*; do
  case "$(basename "$f")" in front | git | *.*) ;; *) rm -f "$f" ;; esac
done
st_case "the binary gone from the cache" full build main.lmn -o "$out/st.bin"
st_case "the binary built again" hit build main.lmn -o "$out/st.bin"
# LIMEN_CACHE=off is no cache and no stamp
st_n=$((st_n + 1))
(cd "$st/app" && LIMEN_STAMP=on LIMEN_PHASES=1 LIMEN_CACHE=off && export LIMEN_STAMP LIMEN_PHASES LIMEN_CACHE && tsc check main.lmn) > /dev/null 2> "$out/got.phases" || true
if ! grep -q '^limen: phase stamp .*(off)' "$out/got.phases" || ! grep -q '^limen: phase parse' "$out/got.phases"; then
  echo "the stamp: LIMEN_CACHE=off: a stamp was used"
  st_bad=$((st_bad + 1))
fi
# an entry another build of the compiler wrote is not read: every entry
# rewritten to name another build, the next run is in full
st_case "before the entries are another compiler's" hit check main.lmn
st_n=$((st_n + 1))
if ! python3 -c '
import sys
head = b"13:limen front 116:"
for path in sys.argv[1:]:
    data = open(path, "rb").read()
    if not data.startswith(head) or data[len(head) + 16:len(head) + 17] not in b"0123456789":
        sys.exit(1)
    open(path, "wb").write(head + b"0123456789abcdef" + data[len(head) + 16:])
' "$out/stamps/front"/*; then
  echo "the stamp: an entry does not start with the build that wrote it"
  st_bad=$((st_bad + 1))
fi
st_case "entries another compiler wrote" full check main.lmn
st_case "the entry written anew" hit check main.lmn
# and a damaged entry is no entry
for f in "$out/stamps/front"/*; do
  printf 'x' > "$f"
done
st_case "damaged entries" full check main.lmn
# the compiler's identity is a digest of its sources (selfhost/identity.lmn),
# which must name every one of them
for f in selfhost/*.lmn; do
  st_n=$((st_n + 1))
  if ! grep -q "(\"$(basename "$f")\", embed_bytes(\"$(basename "$f")\"))" selfhost/identity.lmn; then
    echo "selfhost/identity.lmn does not embed $f: a change to it would leave the front-end stamps of the compiler before it standing"
    st_bad=$((st_bad + 1))
  fi
done
# With CHECK_STAMP_ALL=1, the compiler built again from sources one comment
# longer: another build, which reads none of the first one's stamps
if [ -n "${CHECK_STAMP_ALL:-}" ]; then
  st_n=$((st_n + 2))
  st_case "before another compiler" hit check main.lmn
  rm -rf "$out/st-src"
  mkdir -p "$out/st-src"
  cp -R selfhost "$out/st-src/selfhost"
  rm -rf "$out/st-src/selfhost/tests"
  ln -s "$PWD/src" "$out/st-src/src"
  printf '// another build\n' >> "$out/st-src/selfhost/paths.lmn"
  "$limen" build "$out/st-src/selfhost/limen.lmn" -o "$out/tsc2"
  mv "$out/tsc" "$out/tsc1"
  mv "$out/tsc2" "$out/tsc"
  st_run got on 1 "$st/app" check main.lmn
  st_full || { echo "the stamp: another compiler read the first one's stamp"; cat "$out/got.phases"; st_bad=$((st_bad + 1)); }
  mv "$out/tsc" "$out/tsc2"
  mv "$out/tsc1" "$out/tsc"
  st_run got on 1 "$st/app" check main.lmn
  st_hit || { echo "the stamp: the first compiler's stamp is gone"; cat "$out/got.phases"; st_bad=$((st_bad + 1)); }
  rm -rf "$out/st-src" "$out/tsc2"
fi
rm -rf "$st" "$out/stamps" "$out/st.bin" "$out/st-cc"
echo "$((st_n - st_bad))/$st_n front-end stamp cases are answered from the stamp only while nothing changed"
[ "$st_bad" -eq 0 ] || failed=1
fi
# the files only the compiler written in Limen can compile (`// limen-only`,
# above): it checks each without errors, in its own directory
lo_n=0 lo_bad=0
for f in $limen_only; do
  lo_n=$((lo_n + 1))
  if ! (cd "$(dirname "$f")" && routed check "$(basename "$f")") > "$out/got" 2>&1; then
    echo "limen-only: $f does not check"
    head -20 "$out/got"
    lo_bad=$((lo_bad + 1))
  fi
done
echo "$((lo_n - lo_bad))/$lo_n limen-only files check with the compiler written in Limen"
[ "$lo_bad" -eq 0 ] || failed=1
# the compiler built to WebAssembly, for the playground, against this one
if sh dev/wasm/build.sh --probe; then
  if sh dev/wasm/build.sh && LIMEN_TSC="$out/tsc" sh dev/wasm/check.sh; then :; else failed=1; fi
else
  echo "wasm: skipped, no wasm32-wasip1 toolchain"
fi
[ "$failed" -eq 0 ]
