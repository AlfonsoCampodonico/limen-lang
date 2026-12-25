# Limen in Limen

The Limen compiler, written in Limen. Limen is self-hosting: it is built
from a C seed, this compiler as one C file from an earlier commit
(`bootstrap/seed.txt`), and it emits exactly the C it was built from
(about a million lines, the embedded standard library and runtime
included). `sh bootstrap/build.sh` builds it into `_build/limen` with
nothing but a C compiler and checks that fixed point; see
[bootstrap/README.md](../bootstrap/README.md). It began as a port of an
earlier compiler written in OCaml, and was held to it, byte for byte, until
it replaced it; where a note below says what the OCaml compiler did, that
is why this one does the same.

`limen.lmn` is the compiler program: `check`, `caps` and `build` (with
`--emit-c` and `--tests`), and the package index commands (`registry.lmn`), with the output and exit codes the CLI has always had. It holds only the authority it is granted: files, a fixed list of
environment variables, and the programs a build runs (the C compiler and a
few file tools); `limen caps selfhost/limen.lmn` shows that checking,
lowering and C generation are pure. It has the
standard library and the C runtime built in: `selfhost/limen.toml`
declares `src/std` and `src/runtime` embed roots, and `sources.lmn` embeds
them, so the binary reads nothing of its own when it runs. The language
server `limen lsp` is `lsp.lmn`.

What each file does, in pipeline order:

- `lexer.lmn` turns source text into tokens, with the same rules, positions
  and errors as `src/lexer.ml`.
- `ast.lmn` is the syntax tree, the shape of `src/ast.ml` without the slots
  the checker fills in. A Limen value cannot be changed from elsewhere,
  so the checker will keep what it learns about an expression (its type,
  the type arguments of a generic function's use, which function a call
  reaches) in maps keyed by the expression's `id`, and every span names its
  file by number.
- `ids.lmn` numbers the expressions of a tree: the parser numbers each file
  from a first id the loader gives it, so ids are unique in a program.
- `parser.lmn` turns the tokens into that tree, with the same structure,
  positions, errors and messages as `src/parser.ml`. `floats.lmn` writes
  Floats the way OCaml's `%h` and `%g` do, for the tree dumps and for
  messages.
- `loader.lmn` is `src/modules.ml`: it finds the modules a file uses (next
  to it, at the package's root, in a limen.toml dependency, in the
  standard library; `use util/strings` from the root alone), with
  `package.lmn` reading limen.toml, and makes one program of them. A
  standard library module's `use` always finds the standard library's
  module; when the program has a module of the same name besides, the
  standard library's is named `std/NAME`.
  `rename.lmn` gives every item its qualified name and rewrites the
  references, expands type aliases, pipes, tuple unpacking and tuple
  assignment; `embeds.lmn` reads the files `embed` names, in the package
  or under the embed roots its limen.toml declares (the loader reads
  only through the Fs it is handed, for the program; the standard
  library's sources come built in, from `sources.lmn`); `deriving.lmn`
  writes what the types' `@derive`s ask for (`src/deriving.ml`), which
  `limen derive FILE` prints; `forwarders.lmn` adds the methods
  struct embedding promotes. The diagnostics are the OCaml loader's, in
  the same order.
- The type checker is `src/check.ml` and `src/types.ml`. `types.lmn` has
  the types and unification: OCaml's type variables
  are mutable cells, so here a variable is a number and what it stands for
  is in a substitution the checker threads through everything, next to
  what it learns (`env.lmn`'s `State`: each expression's type and type
  arguments by id, the problems, and the new form of each expression it
  rewrites, `x.m()` into `T::m(x)`, named arguments into parameter order,
  method values, promoted fields, `#go`, `map_err`, and a value boxed as
  `dyn I`, which becomes `EDyn`). `typecheck.lmn` checks the declarations
  and then the bodies, and reports what each function can do (its
  capabilities, whether it runs callbacks: what `limen caps` prints);
  `checker.lmn` the expressions, statements and patterns, with whether a
  type satisfies an interface (`satisfies`, which boxing, `?` into
  `dyn Error` and the bounds of generic calls and types all ask);
  `exhaust.lmn` whether a `match` covers every value; `ffi.lmn` what a
  foreign function's declaration means at the boundary to C (`src/ffi.ml`);
  `builtins.lmn` has the built-in methods, and `prelude.lmn` the items
  every program gets. Suggestions ("did you mean") pick between equally
  close names in the order OCaml's hash tables list them, which
  `ocamlhash.lmn` reproduces.
- `caps.lmn` is what `src/package.ml` checks after the checker: each
  dependency (and each standard library module) takes only the
  capabilities its limen.toml line grants (E0320), and a dependency
  trusted with C calls only the libraries limen.lock recorded (E0324).
  Checking reads limen.lock through the Fs and never writes it; a
  build then records the libraries it has no line for (`caps.record`),
  as the OCaml compiler's build does.
- The backend is `src/lower.ml`, `src/ir.ml`, `src/pure.ml`,
  `src/own.ml`, `src/hoist.ml` and `src/free.ml`, in the order
  `src/native.ml` runs them before C generation. `ir.lmn` is the IR:
  A-normal form, every type concrete, every variable owning its value. `lower.lmn`
  lowers the checked program (its prelude and the built-in methods it
  uses included) to it, one instance per generic function and type
  arguments, closures lifted, list pipelines fused into loops (`free.lmn`
  says which closures can be inlined). The OCaml lowering keeps a mutable
  context per function; here it is one value, threaded through, with the
  enclosing functions of a closure in a list, and a nested block is
  `open` then `close` around its statements. Types come from the
  checker's State through its final substitution and `types.zonk`.
  `pure.lmn` finds the pure functions, reuses repeated pure calls (CSE)
  and plans which heavy calls to keep across a loop; `own.lmn` places the
  retains and releases (liveness in `intset.lmn`'s sorted lists);
  `hoist.lmn` finds the loops C generation makes faster (copy-on-write
  checks made once, fill loops, versioned loops). `ffi.lmn` gives C
  generation the C signature, the results and the libraries of foreign
  functions. `facts.lmn` is what `pure.lmn` and `own.lmn` need to know of
  functions in other modules when a release build compiles each module on
  its own: each unit's lines, and what all of them come to.
- `cgen.lmn` is `src/cgen.ml`: the IR as C. The OCaml generator names
  types (`T0`, `T1`, ...), string literals, callback wrappers and C
  structs in the order it first meets them, in a mutable context; here
  the context is one value, `Cg`, threaded through, and the order is
  OCaml's order of evaluation, which takes a call's arguments from right
  to left. The loops that keep pure calls in slots are found by their
  number in the function, as `pure.plan` numbers them.
  A value released right after its parts are read (`match`, `?`, `let (a,
  b) =`) is taken apart: the parts move out and only what was not read is
  released (`taken`). `let a = p.x` just before `p.x = b` moves the same
  way (`replaced`).
- `native.lmn` is the rest of `src/native.ml`: the TLS core pasted in
  when the program may use TLS, the C compiler's command line, and the
  build cache, keyed as the OCaml compiler keys it (MD5, from the standard
  library's `hash` module), so
  the two compilers share it. The Fs gives the C compiler's size and
  modification time for the key (`Fs.info`), copies a binary keeping it
  executable (`Fs.copy`), touches a cache entry (`Fs.touch`) and moves a
  finished file into place (`Fs.rename`); the link xcode-select keeps is
  outside the Fs, so it asks `readlink` through the Exec; OpenSSL is
  found through `LIMEN_OPENSSL` or `pkg-config`, and for a `--target`
  downloaded (`fetched.lmn`, `dev/openssl`). A `Builder` holds the
  Exec and the Fs for the steps that need both (the cache key, the cache);
  the others take only the one they use.
- `sources.lmn` is the standard library's sources and the C runtime,
  embedded from `src/std` and `src/runtime` when the compiler is built, as
  `src/dune` builds them into the OCaml compiler.
- `consts.lmn` runs a program's `@const` functions with `eval.lmn` once the
  program checks (SPEC.md section 14). Their values go in the checker's
  state; lowering makes each such function's body its value (`Rhs.Static`),
  which `cgen.lmn` writes as static data that is never freed.
- `eval.lmn` is the second way out of the compiler, beside `cgen.lmn`:
  `limen eval FILE` runs the program by interpreting the IR C generation
  would get (lowered with `Line` marks, `pure.cse`, `own.program`), for
  the playground, where there is no C compiler. Only this compiler has
  it. It runs with the native build's output, panics and exit status, or
  refuses before running (`eval.refusal`: tasks, channels, select, C
  calls, and the capabilities the playground does not grant).
  `eval_value.lmn` has its values, with the native equality, order, sort
  and map-key rules; `eval_prims.lmn` the built-in methods, one case per
  `Prim` of `cgen.prim`, each run on the evaluator's own value so results
  and panic messages come from the same runtime code. Nested blocks run
  on a stack of `exec`'s own, so each call of the program costs two
  frames of the evaluator's: in the WebAssembly build that stack is the
  engine's (about 1 MB), and `eval.max_depth` (1200 calls) stops a
  program before it. `check.sh` compares it with the native binary on
  `tests/eval` and the repository's programs.
- `repl.lmn` is `limen repl`. Each entry becomes a function of a program
  of its own, the declarations so far and the entry, with the session's
  variables as parameters; it goes through the loader, the checker and
  the lowering as any program does, and `eval.Session` runs it and keeps
  the values. A function value belongs to the program that made it, so
  `eval.World` keeps those programs while a variable reaches them.
  `eval_host.lmn` is the files, environment, programs and connections an
  entry reaches, on capabilities `limen.lmn` narrowed to the grants (the
  tool holds `net=*` for it; `limen` links no OpenSSL, so there is no
  TLS). `lineedit.lmn` reads a line at a terminal, set through `stty`.
- `../dev/wasm` builds this compiler to WebAssembly (`build.sh`: its C
  from `_build/limen`, clang for `wasm32-wasip1` with the runtime's
  `LIMEN_WASM` mode), runs it in node through the WASI shim the
  playground uses (`run.mjs`, `wasi.mjs`), and compares it with the
  native one (`check.sh`, which `selfhost/check.sh` runs when a toolchain
  is installed).
- `limen.lmn` is the compiler: `check FILE`, `caps FILE`, `derive FILE` and `build FILE
  [-o OUT] [--emit-c]`, every other command, and `build --tests` for
  the test binary of `limen test --native`. The standard library and the
  C runtime are built into it (`sources.lmn`). The diagnostics and their
  count, and the usage, go to stderr, and a build records the C libraries
  of trusted dependencies in limen.lock (`check` and `caps` only read it).
- `lint.lmn` is `limen lint`: what the
  checker does not ask for (L0001 to L0005: a variable, a `Result` or a
  capability parameter never used, a `match` that `?` says, a shadowed
  name), found in the loaded program with the checker's types, in the
  program's own files only, each with its fix when one is safe.
  `limen.lmn` applies the fixes for `--fix` and checks the program
  again, and `mcp.lmn` answers `limen_lint` with it; `lsp.lmn` lints in
  process, when the editor's text is the saved file's. `check.sh` holds
  it to the results written in `tests/lint/` (what it reports, as text
  and JSON, each file after `--fix`, and what the language server
  publishes); `LINT_ACCEPT=1 sh
  selfhost/check.sh` writes them anew.
- `schemagen.lmn` is `limen gen`: Limen
  types from a CustomResourceDefinition or an OpenAPI 3 or Swagger 2
  description (SPEC.md section 17), as text for the program to keep.
  `check.sh` holds it to the files written in `tests/gen/` (one per
  schema there), runs the tests of `tests/gen/main.lmn` on them, and
  compares its command lines with `tests/gen/commands.out`;
  `GEN_ACCEPT=1 sh selfhost/check.sh` writes them anew.
- `watch.lmn` is `limen run --watch`: it builds and runs the program in
  other `limen` processes and watches the files its stamp lists. It starts
  and stops them through commands the runtime has only under
  `-DLIMEN_TOOL` (`limen:start` and the rest, in
  `src/runtime/limen_rt.c`). `python3 test/watch.py` tests it.
- `cbind.lmn` is `limen gen` for a C header: the foreign block, constants
  and struct layouts (SPEC.md section 17). `cpre.lmn` is the C
  preprocessor it reads headers with (macros, conditions, includes, the
  predefined macros and the headers a compiler brings, such as
  `stddef.h`), and `cdecl.lmn` the reader of C declarations, with the
  layout of structs. `test/cli/gen-header` holds it to the module of a
  header made for it, and calls the functions of `test/ffi_test.c`
  through that module.
- `stamp.lmn` is the front-end stamp, which only this compiler has: what
  `check`, `build`, `run` and `test` said of a program, kept in the build
  cache (`front/KEY`) with every input that decided it, so a command on
  an unchanged program neither parses nor checks it (SPEC.md section 17).
  The loader collects the inputs as it loads (`Program.inputs`: each
  question it asked of the disk and the answer), and the stamp asks them
  again before it is used. `identity.lmn` says which build of the
  compiler this is, a digest of its own sources, embedded for that: every
  `.lmn` file of this directory must be listed there, which
  `selfhost/check.sh` checks. `phases.lmn` is `src/phase.ml`: with
  `LIMEN_PHASES=1`, how long each phase took, on stderr.
- `registry.lmn` is `src/registry.ml`: `search [WORDS...]`, `add
  NAME[@VERSION]` and `index entry [DIR]` over the package index
  (`LIMEN_INDEX`, or the hosted one cloned with git), with the same
  output, errors and edits to limen.toml and limen.lock. A package is
  fetched as a git dependency is (`gitdeps.lmn`) and type-checked as a
  dependency of an empty program, which `limen.lmn` does for it; what its
  functions take is what `add` holds to the index's caps and `index
  entry` prints.

The compiler's grants, in full:

```sh
_build/limen build selfhost/limen.lmn -o tsc
./tsc --grant fs=/ \
  --grant env=PWD --grant env=CC --grant env=PATH --grant env=HOME \
  --grant env=LIMEN_CACHE --grant env=LIMEN_STAMP --grant env=XDG_CACHE_HOME --grant env=DEVELOPER_DIR --grant env=LIMEN_OPENSSL \
  --grant env=LIBRARY_PATH --grant env=CPATH --grant env=C_INCLUDE_PATH --grant env=SDKROOT --grant env=MACOSX_DEPLOYMENT_TARGET \
  --grant exec=cc --grant exec=git --grant exec=readlink --grant exec=pkg-config \
  -- build examples/hello.lmn -o hello
```

  The Fs must hold the program, the output and (to use it) the build
  cache, and the C compiler for the cache key to match the OCaml
  compiler's; `fs=/` is the simple choice. The package index commands also read
  `LIMEN_INDEX` and `TMPDIR` (`limen` grants `env=*`).
- `tokens.lmn` prints a file's tokens one per line.
- `parse.lmn` prints a file's tree (with `ast_print.lmn`): the compiler's
  position-free format, then every span in the tree,
  or the error.
- `load.lmn` prints the loaded program (its items in the same format, then
  the C declarations, the embed roots, the embedded files and every span
  with its file), or
  the loader's diagnostics in order.
- `check.lmn` prints what the checker makes of a program: its problems as
  `limen check` reports them (with notes and fixes, the capability
  checks included), what `limen caps` reports of each function, then
  each item as rewritten, with every expression's type and type arguments
  in the order `walk.lmn` visits them.
- `lowered.lmn` prints the IR a program lowers to after every pass, as
  C generation gets it, with what C generation decides about it (the
  pure functions, the calls kept across loops, the loops it hoists,
  fills or versions), in `ir_print.lmn`'s format: as `limen build`
  compiles it, and as `limen test` does when it has tests.
- `check.sh` holds what only this compiler checks against itself to what
  is written down: `eval` against the native build on `tests/eval/` and
  every program with a `main`, `lint`, `gen`, the package commands, the
  front-end stamp (with `CHECK_STAMP=1`) and the WebAssembly build. The
  edge cases in `tests/` (constructs that are easy to get wrong, one file
  for each error the parser, the loader and the checker can report) are
  programs of their own: `tests/limen.toml` keeps them out of the
  compiler's package (and its embed roots), and the ones that embed files
  have a limen.toml in their own directory, so their package is that
  directory:

```sh
sh selfhost/check.sh
```

The loader sees only what its Fs grants: a dependency or an embedded
file outside the granted directory does not exist for it. The compiler
fetches git dependencies as the OCaml one does (`gitdeps.lmn`, which is
`resolve` in `src/package.ml`): `git` through the Exec, into the cache
through the Fs, checked against limen.lock by a BLAKE2b hash of their files
(`hash.blake2b256`), the lock written by a build only. So it needs `exec=git`
and the cache inside its Fs, and git sees only the environment its Env
grants. The programs that print a stage (`load.lmn`, `check.lmn`,
`lowered.lmn`) only read: they refuse a git dependency (E0322). `check.sh`
compares the two compilers on a package that depends on a local repository:
fetching by tag and by commit, the lock, a changed cache, a lost cache, a
malformed lock, a missing tag and a missing commit.

## The compiler as one C file

`dev/compiler-c.sh` writes this compiler as one C file (`c OUT.c`, from
`_build/limen`; about 37 MB) and builds it with nothing but a C compiler
and libm (`bin C_FILE EXE`, `.c` or `.c.gz`, about a minute). `check EXE
C_FILE` asks the binary to emit its own C from `selfhost/` again (it must
be the C it was built from: the fixed point) and to check, build and run
a program. A release ships the C as `limen-VERSION.c.gz` and `bin/limen`
built from it on each platform (with `-DLIMEN_TOOL`: it reads every
argument as its own and holds every file, variable and program), and, for
one release, `bin/limen-lsp`, a script that runs `limen lsp`. CI builds
`limen` from the seed and checks the fixed point on Linux and macOS
machines. The C is not in the repository:
it is a build product, like the binaries.
