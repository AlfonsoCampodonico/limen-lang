#!/bin/sh
# The checks of the compiler written in Limen that are not program tests
# (test/run.py has those): what it writes is held to what is written down
# beside its cases, and what it runs to what it builds.
#   - `eval` runs selfhost/tests/eval and every program of the repository
#     with a `main` as the native build does, or refuses it, and knows every
#     built-in C generation knows;
#   - `lint` (selfhost/tests/lint): the text, the JSON and the fixes;
#   - `gen` (selfhost/tests/gen): the files each schema gives;
#   - `update`, `remove`, `deps` and `audit` (selfhost/tests/pkgcmds);
#   - with CHECK_STAMP=1, the front-end stamp (selfhost/stamp.lmn);
#   - with a wasm32-wasip1 toolchain, the compiler built to WebAssembly
#     gives the JSON this one does (dev/wasm/check.sh).
#   sh selfhost/check.sh
# limen is _build/limen, built from the C seed (bootstrap/build.sh).
set -e
cd "$(dirname "$0")/.."
# the compiler runs every command in full: its front-end stamps
# (selfhost/stamp.lmn) are off, but where they are what is checked
LIMEN_STAMP=off
export LIMEN_STAMP
sh bootstrap/build.sh
limen=$PWD/_build/limen
limen_abs=$limen
book=${LIMEN_BOOK:-../limen-book}/examples
if [ -d "${LIMEN_BOOK:-../limen-book}/tools" ]; then
  python3 dev/design_sync.py --check "${LIMEN_BOOK:-../limen-book}"
fi
# in the repository, so the compiler's grant (see tsc) holds it
mkdir -p _build
out=$(mktemp -d "$PWD/_build/check.XXXXXX")
trap 'rm -rf "$out"' EXIT
# the compiler as a program built like any other, which runs with grants
"$limen" build selfhost/limen.lmn -o "$out/tsc"

files=$({ git ls-files '*.lmn' | grep -v '^test/run/'; ls selfhost/*.lmn; } | sort -u)
programs=$(echo "$files" | grep -v '^selfhost/tests/load/' | grep -v '^selfhost/tests/check/' | grep -v '^selfhost/tests/ir/' | grep -v '^selfhost/tests/c/' | grep -v '^selfhost/tests/fmt/')
failed=0

# The compiler reads more than the file's directory: the package around it,
# its dependencies, the files it embeds. The Limen one is granted the
# directory that holds this repository and the book, and runs in DIR.
grant=$(cd .. && pwd)
if [ -d "$book" ]; then
  bookdir=$(cd "$book" && pwd)
  while [ "$grant" != / ] && case "$bookdir/" in "$grant/"*) false ;; *) true ;; esac; do
    grant=$(dirname "$grant")
  done
fi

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


# routed ARGS...: limen itself (the name stays from when `limen` handed
# commands to the compiler written in Limen)
routed() {
  "$limen" "$@"
}
ln -s "$limen" "$out/limen-tsc"

# compare_eval DIR FILE: the program run natively (built by limen) and by
# `eval`, both with --seed $eval_seed (1 unless set),
# FILE.in beside it (or $eval_input) on stdin and FILE.args (if any)
# after `--`: same stdout, same stderr, same exit status. With
# FILE.expected beside it, `eval`'s stderr and status are compared with
# that instead (a refusal, or the playground's own limit). `eval` is
# granted what the loaders are (the program's package may reach outside
# DIR) and `uname`, which says what platform the program is for, and works
# in DIR.
compare_eval() {
  base=${2%.lmn}
  input=${eval_input:-/dev/null}
  [ -f "$1/$base.in" ] && input="$1/$base.in"
  args=
  [ -f "$1/$base.args" ] && args=$(cat "$1/$base.args")
  (cd "$1" && PWD=$(pwd) "$out/tsc" --seed "${eval_seed:-1}" --grant "fs=$grant:ro" --grant env=PWD --grant exec=uname -- eval "$2" -- $args) < "$input" > "$out/got" 2> "$out/got.err" && echo "exit 0" >> "$out/got.err" || echo "exit $?" >> "$out/got.err"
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
  (cd "$1" && PWD=$(pwd) "$out/tsc" --seed "${eval_seed:-1}" --grant "fs=$grant:ro" --grant env=PWD --grant exec=uname -- eval "$2") < "${eval_input:-/dev/null}" > /dev/null 2> "$out/refused" || true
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
    for b in tsc; do ln -s "$base/$b" "$w/$b"; done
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
  # check --strict: the checker's warnings and the lints fail the check
  for args in "--strict clean.lmn" "--strict result.lmn" "--strict --json caps.lmn" "--strict error.lmn" "--strict contract.lmn" "--strict clean.lmn result.lmn" "--zz --strict clean.lmn"; do
    echo "\$ limen check $args"
    # `&& ||`: under `set -e`, dash leaves the subshell at a failing command
    (routed check $args 2>&1 && echo "exit 0" || echo "exit $?") | sed -n '/^usage:/q;p'
  done
  cat result.lmn
) > "$out/got" 2>&1
lint_same "command lines" "$out/got" "$lint_dir/commands.out"
python3 "$lint_dir/requests.py" "$lint_dir/clean.lmn" "$lint_dir/result.lmn" "$lint_dir/shadow.lmn" > "$out/mcp.jsonl"
routed mcp < "$out/mcp.jsonl" > "$out/got" 2>&1
lint_same "limen_lint through the MCP server" "$out/got" "$lint_dir/mcp.out"
# the language server (`limen lsp`) publishes the lints of a saved file
python3 "$lint_dir/lsp.py" "$limen" "$lint_dir/clean.lmn" "$lint_dir/error.lmn" "$lint_dir/modules/main.lmn" "$lint_dir/unused.lmn" > "$out/got" 2>&1 || echo "exit $?" >> "$out/got"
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
ev_prims=$(awk '/^pub fn (in_eval|refused|unmade|here)\(\)/{on=1} on{print} on&&/^}/{on=0}' selfhost/eval_prims.lmn | grep -o '"[a-z][a-z0-9_]*"' | tr -d '"' | sort -u)
missing=$(echo "$cg_prims" | grep -vxF "$ev_prims" || true)
if [ -n "$missing" ]; then
  echo "eval lacks these built-ins C generation has (add them to selfhost/eval_prims.lmn, or to its refused list):" $missing
  failed=1
else
  echo "eval knows all $(echo "$cg_prims" | wc -l | tr -d ' ') built-ins of C generation"
fi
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
# the compiler built to WebAssembly, for the playground, against this one
if sh dev/wasm/build.sh --probe; then
  if sh dev/wasm/build.sh && LIMEN_TSC="$out/tsc" sh dev/wasm/check.sh; then :; else failed=1; fi
else
  echo "wasm: skipped, no wasm32-wasip1 toolchain"
fi
[ "$failed" -eq 0 ]
