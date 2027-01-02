# Limen in Limen

The Limen compiler, written in Limen. Limen is self-hosting: it is built
from a C seed, this compiler as one C file from an earlier commit
(`bootstrap/seed.txt`), and it emits exactly the C it was built from
(about a million lines, the embedded standard library and runtime
included). `sh bootstrap/build.sh` builds it into `_build/limen` with
nothing but a C compiler and checks that fixed point; see
[bootstrap/README.md](../bootstrap/README.md).

`limen.lmn` is the program: every command, its options, its output and its
exit codes. It holds only the authority it is granted: files, a fixed list
of environment variables, and the programs a build runs (the C compiler and
a few file tools); `limen caps selfhost/limen.lmn` shows that checking,
lowering and C generation are pure. The standard library and the C runtime
are built in (`sources.lmn`; `selfhost/limen.toml` declares `src/std` and
`src/runtime` embed roots), so the binary reads nothing of its own when it
runs.

Each file begins with a comment that says what it does and how. This is the
map, in the order a program goes through them.

## From text to a checked program

| File | What it does |
|---|---|
| `lexer.lmn` | source text into tokens |
| `parser.lmn`, `ast.lmn` | tokens into the syntax tree; `ids.lmn` numbers its expressions, `walk.lmn` visits them |
| `fmtspec.lmn` | the `.2` of `"{total:.2}"` |
| `loader.lmn` | the modules a program uses, found and merged into one program |
| `package.lmn`, `versions.lmn`, `choose.lmn`, `gitdeps.lmn` | limen.toml, versions, which packages a program gets, and fetching them |
| `rename.lmn`, `naming.lmn` | qualified names, type aliases, pipes and tuple assignment made plain |
| `embeds.lmn`, `deriving.lmn`, `forwarders.lmn` | the files `embed` names, `@derive`, the methods struct embedding promotes |
| `types.lmn`, `env.lmn` | types and unification; what the checker knows and what it learns |
| `typecheck.lmn`, `checker.lmn` | declarations, then function bodies |
| `prove.lmn` | the contracts that hold however the program runs: `@proven`, `limen check --prove`, and the checks a release build leaves out |
| `exhaust.lmn`, `errsets.lmn`, `units.lmn`, `platforms.lmn`, `exports.lmn`, `ffi.lmn` | the rules of `match`, error sets, units, `@os` and `@arch`, `@export`, and `foreign` |
| `builtins.lmn`, `prelude.lmn` | the built-in methods and types, and the items every program has |
| `finish.lmn` | the values of `@must_finish` types: finished once, on every way out |
| `derive.lmn` | the conversions `json.encode(x)`, `sql.decode(row)` and the like write |
| `caps.lmn` | what limen.toml lets each dependency and module do |
| `routes.lmn` | the names handlers read, checked against the paths of their routes |
| `queries.lmn`, `sqlread.lmn`, `sqlschema.lmn`, `sqlcheck.lmn` | `[sql]` in limen.toml: the program's tagged queries, SQL as tokens and a tree, the tables that the migrations leave, and the queries checked against them |
| `diag.lmn`, `explain.lmn` | diagnostics, and `limen explain` |
| `disk.lmn`, `paths.lmn`, `clocks.lmn`, `wrapping.lmn`, `release.lmn` | reading files, paths as text, times, arithmetic that wraps, and this release's version |

The syntax tree holds only what the program says. What the checker learns
about an expression (its type, the type arguments of a generic function's
use, the function a call reaches, its new form when it is rewritten) is in
maps keyed by the expression's id, in `env.State`. A type variable is a
number, and what it stands for is in the State's substitution. The State is
threaded through as a `mut` parameter: a function that took it by value
would copy a large struct on every call.

## From a checked program to a binary

| File | What it does |
|---|---|
| `ir.lmn` | the IR: A-normal form, every type concrete, every variable owning its value |
| `lower.lmn`, `free.lmn`, `gen.lmn`, `consts.lmn`, `prune.lmn` | the program into the IR: generics instantiated, closures lifted, pipelines fused, generators, `@const`, other platforms' code left out |
| `pure.lmn`, `pieces.lmn`, `own.lmn`, `grow.lmn`, `hoist.lmn`, `sums.lmn`, `counts.lmn` | passes on the IR: repeated pure calls, loops over `split` and `lines` and lists only joined without the list, retains and releases, text built in place, loops, recursive sums made loops, counting without checks (`intset.lmn`, `irmap.lmn` and `par.lmn` help them) |
| `cgen.lmn`, `floats.lmn` | the IR as C |
| `native.lmn`, `facts.lmn`, `phases.lmn`, `target.lmn`, `fetched.lmn`, `board.lmn`, `bundle.lmn`, `builtin.lmn` | the C compiler, the build cache, units compiled apart, what a build is for, and the grants built into a program |
| `layout.lmn`, `mc.lmn`, `asm.lmn` | `--dev`: machine code straight from the IR |
| `inline.lmn`, `quick.lmn`, `lir.lmn`, `tidy.lmn`, `regs.lmn`, `emit.lmn` | `--quick`: machine code through a low-level form with registers |
| `x64.lmn`, `a64.lmn`, `obj.lmn`, `elf.lmn`, `macho.lmn`, `dwarf.lmn`, `little.lmn` | encoding instructions, and writing objects with their debug information |
| `link.lmn`, `maclink.lmn`, `start.lmn`, `helpers.lmn` | linking for Linux and macOS, how a program starts, and the helpers `limen` brings compiled |

The order in which C generation first meets a type, a string or a callback
decides its number, so it is part of the output: the same program always
gives the same C.

## The other commands

| File | Command |
|---|---|
| `eval.lmn`, `eval_value.lmn`, `eval_prims.lmn` | `limen eval`: the IR interpreted, for the playground, where there is no C compiler |
| `repl.lmn`, `eval_host.lmn`, `lineedit.lmn` | `limen repl` |
| `fmt.lmn`, `doc.lmn`, `lint.lmn`, `scaffold.lmn`, `coverage.lmn` | `fmt`, `doc`, `lint`, `new`, and `test --coverage` |
| `lsp.lmn`, `mcp.lmn`, `refs.lmn`, `hover.lmn` | the language server and the MCP server |
| `registry.lmn`, `pkgcmds.lmn` | `search`, `add` and `index`; `update`, `remove` and `deps` |
| `schemagen.lmn`, `cbind.lmn`, `cdecl.lmn`, `cpre.lmn`, `svdgen.lmn` | `limen gen` from a schema, a C header or a chip's SVD file |
| `watch.lmn` | `limen run --watch` |
| `deploy.lmn`, `cluster.lmn`, `oci.lmn`, `manifests.lmn`, `chart.lmn`, `roles.lmn` | `limen deploy`: the command, the `[deploy]` tables, the image and registries, the YAML, the Helm chart, and the role from the program's calls |
| `stamp.lmn`, `identity.lmn`, `links.lmn` | what a command said of a program, kept until one of its inputs changes, and which declarations a module depends on |

`identity.lmn` lists every `.lmn` file of this directory, since a digest of
them says which build of the compiler this is; `check.sh` checks the list.

A few programs look into the compiler: `lowered.lmn` prints a program's IR after every pass (`ir_print.lmn`), and `mcbuild.lmn`,
`mclayout.lmn` and `mcsmoke.lmn` are for the scripts of `tests/mc/`.
`../dev/wasm` builds the compiler to WebAssembly and compares it with the
native one.

## Tests

`sh selfhost/check.sh` holds the compiler to what is written down and to
itself: `eval` against native builds, on `tests/eval/` and on every program
with a `main`; `lint`, `gen` and the package commands against the output
kept in `tests/` (`LINT_ACCEPT=1`, `GEN_ACCEPT=1` write it anew); the
front-end stamp (with `CHECK_STAMP=1`); and the WebAssembly build when a
toolchain is there. The programs in `tests/` are packages of their own.
The rest of the tests are in [test/](../test).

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
