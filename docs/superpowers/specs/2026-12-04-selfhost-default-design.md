# The self-hosted compiler as the default (0.9)

Status: design, waiting on two decisions and on the PR split.

## Intent

ROADMAP 0.9: `limen check`, `limen caps` and `limen build` run through the
compiler written in Limen (`selfhost/limen.lmn`), shipped as one generated
C file, so building Limen needs only a C compiler. Then a written
recommendation on whether the interpreter, `fmt`, the language server,
`doc` and the MCP server move to Limen or stay in OCaml.

Why it matters for 0.9 ("installing and sharing") and 1.0: the language
stops depending on an OCaml toolchain to install, and the compiler people
run is the one written in the language.

Non-goals: migrating the interpreter, `fmt`, `lsp`, `doc` or `mcp`;
removing the OCaml compiler (it stays the reference and the way to build
from scratch, and `selfhost/check.sh` keeps comparing the two).

Anti-goals: any change to what the three commands print, their exit
status or their `--json`; a slower edit-check loop that users notice;
a release that needs more tools than today.

## What exists today

- `selfhost/limen.lmn` already does `check`, `caps`, `build` (with
  `-o`, `--emit-c`, `--dev`, `--profile`, `--tests`) and `eval`.
  `selfhost/check.sh` proves it matches `bin/main.ml` byte for byte on
  every program in the repository, the edge cases and the book: the C,
  the stdout, the stderr diagnostics, the exit status, and `check --json`
  / `caps --json` in both argument orders. `bootstrap.sh` proves the
  fixed point.
- The generated C (`limen build --emit-c selfhost/limen.lmn`) is 18 MB,
  539,000 lines, 3.1 MB gzipped. `cc -O2 -fwrapv -ffp-contract=off -w
  limen.c -lm` builds it in 39 s on an M-series Mac into a 6.8 MB binary.
  No OpenSSL, no other library: it already needs only a C compiler.
- `bin/main.ml` dispatches every command itself; nothing execs another
  binary.

## Findings that shape the design

1. **Grants are command-line only.** The compiler binary is a Limen
   program and runs with nothing until given `--grant fs=... --grant
   exec=cc ... --`. Something must supply them: the OCaml CLI, or a
   default baked into the binary.
2. **The OS sandbox and the compiler disagree on Linux.** A writable fs
   grant over `/usr` or `/lib` keeps `cc` from starting, and the
   compiler needs to read the program wherever it is, write the output
   anywhere and use the cache in `$HOME`. The compiler is code we ship;
   its capability checks still hold inside the language. Run it with
   `--no-sandbox` and `fs=/`.
3. **The self-hosted loader does not fetch git dependencies** (E0322,
   "this loader does not fetch git dependencies"). The OCaml loader runs
   git and writes limen.lock. Whatever routes to it must fetch first, or
   fall back.
4. **It works from `PWD`, not `getcwd`.** A stale or missing `PWD`
   (scripts, `env -i`, some editors) gives "the working directory is
   outside the granted directory". The caller must set `PWD` itself.
5. **It is slower to check.** `check selfhost/limen.lmn` (the biggest
   program there is): 0.45 s against OCaml's 0.10 s. Fine for `check` on
   the command line, felt in an editor's check-on-save (that path is
   `lsp`, which stays OCaml, so it is unaffected).
6. **The rest of the CLI is OCaml**: `run` (the interpreter), `test`,
   `fmt`, `lsp`, `mcp`, `doc`, `new`, `search`, `add`, `index`,
   `explain`, `spec`. A C-only build gives the commands the self-hosted
   compiler has (`check`, `caps`, `build`, `eval`) and nothing else
   until those move.

## Decision A: where the generated C lives

| | Committed (`dist/limen.c`) | Built at release |
|---|---|---|
| What it is | The 18 MB file in git, `linguist-generated`, `-diff`. CI regenerates it and fails if it differs. | `release.sh` writes `limen-VERSION.c.gz` (3 MB) as a release asset. CI builds it from the C with `cc` alone on every push. |
| Build from a git checkout with only cc | yes | no (OCaml, or download the release's C) |
| Cost | Every selfhost PR also rewrites an 18 MB file; repo grows by roughly its compressed delta each time; a contributor must regenerate or CI fails. | One more release asset. |
| Precedent | Lua and SQLite ship an amalgamation, not commit it. | Same. |

**Recommendation: built at release.** The goal is "installing Limen
needs only a C compiler", and installing is from a release. A git
checkout is for working on Limen, which needs the OCaml compiler anyway
(it is the reference `check.sh` compares against). The CI check becomes
"the C builds with only cc and the result passes the parity checks",
which is the property that matters, rather than "a committed file is
fresh". If you want the checkout to build with cc alone too, committing
works; the cost is the line above.

## Decision B: which binary is `limen`

1. **OCaml in front.** `limen` (OCaml) handles `check`, `caps` and
   `build` by exec'ing `limen-compiler` (from the generated C) beside it
   with the grants, `--no-sandbox`, `PWD=getcwd()`, after fetching git
   dependencies itself. Everything else is unchanged. Ships two
   binaries. A C-only build gives `limen-compiler`, not `limen`.
2. **Limen in front.** The self-hosted binary becomes `limen`. It runs
   `check`, `caps`, `build`, `eval`, and execs `limen-tools` (today's
   OCaml binary, renamed) for every other command. A C-only build gives a
   real `limen` whose other commands say they need limen-tools. Needs a
   new runtime feature: grants baked in at build time, so `limen check
   x.lmn` works without `--grant`; and git fetching either moves to Limen
   or is delegated to limen-tools.
3. **Link the C into the OCaml binary.** One binary, but dune compiles
   18 MB of C on every build, and two runtimes (two schedulers, signal
   handlers, sandboxes, `main`s) share a process. Rejected.

**Recommendation: 1 for 0.9.** It changes nothing users see (the parity
checks already prove the output), keeps git fetching and the sandbox
decision in one place, and needs no runtime change. 2 is where this goes
once more of the CLI is in Limen (see the recommendation below); doing
it now makes the C-only `limen` a binary that refuses most commands.

## Routing (with B.1)

- `bin/main.ml`: `check`, `caps`, `build` find `limen-compiler` next to
  the running executable (`Sys.executable_name`), then
  `$LIMEN_COMPILER`. Not found, or `LIMEN_COMPILER=ocaml`: the OCaml
  compiler, as today. That keeps `dune exec`, the tests and a checkout
  without the C build working, and is the escape hatch if the
  self-hosted one misbehaves.
- Before exec'ing, OCaml loads the package's limen.toml and fetches git
  dependencies (the `Package` code it runs today), so the self-hosted
  loader finds them on disk.
- The child gets `--no-sandbox --grant fs=/ --grant env=...` (the list
  `bootstrap.sh` uses) `--grant exec=$CC|cc --grant exec=readlink
  --grant exec=pkg-config -- CMD ARGS`, `PWD` set to `getcwd()`, stdin,
  stdout and stderr inherited; `limen` exits with its status.
- dune builds `limen-compiler` in the dev tree from `selfhost/` through
  the OCaml compiler (a rule in `selfhost/dune`), so `dune build` gives
  both and `test_limen.ml` runs the routed path. It takes about a
  minute of C compiling; if that is too slow for `dune build`, make it
  an alias the tests depend on and leave the default target alone.

## Release and Homebrew (with A "at release", B.1)

- `release.sh`: new step that writes `limen-VERSION.c` with the OCaml
  compiler, checks it against the stage 2 C (the bootstrap's fixed
  point), and gzips it as a ninth asset.
- `linux.sh`/Dockerfile and `macos.sh`: build `limen-compiler` with `cc
  -O2 ... -lm` from that C and put it in `bin/` beside `limen`; the
  `.deb` installs both.
- Homebrew formula: unchanged in shape (installs `bin/*`). A source
  formula that builds `limen-compiler` with only cc is possible from the
  `.c.gz` asset; I would wait for B.2, when that binary is `limen`.
- CI: a job on Linux and macOS that writes the C, builds it with only
  `cc`, and runs `selfhost/check.sh`'s JSON and C comparisons with that
  binary.

## Recommendation: what moves to Limen

| Part | OCaml lines | Recommendation | Why |
|---|---|---|---|
| Interpreter (`run`) | 3,861 | Stay in OCaml for 0.9, then replace, not port | `eval.lmn` already interprets the IR for the playground. Make `run` = `build --dev` + run (native, cached), and retire `interp.ml` once the build cache makes that fast enough; no second interpreter in Limen. |
| `fmt` | 1,064 | Move | Pure text in, text out, over the AST the self-hosted parser already has. Small, testable against the OCaml one the way check.sh does. First to move. |
| `doc` | 417 | Move | Same shape as `fmt`: loader + AST + text. |
| `mcp` | 239 | Move after `fmt`/`doc` | Thin JSON-RPC over check/caps/fmt/doc; Limen has JSON and stdio. |
| `lsp` | 1,067 | Stay in OCaml past 1.0 | Long-running, latency-bound (finding 5), incremental. Revisit when the self-hosted checker is within 2x. |
| `search`/`add`/`index`/`new` | ~400 | Move with B.2 | Need Net and Exec (git), which Limen has. |

When `fmt`, `doc`, `mcp` and the package commands are in Limen and `run`
is native, B.2 leaves only `lsp` in limen-tools, and a C-only build is a
complete `limen` but for the editor server.

## How it splits

1. **The C as a build product**: `dev/selfhost-c.sh` (write, check
   against the bootstrap's stage 2, build with cc only), the CI job,
   `release.sh` asset, `linux.sh`/`macos.sh`/`.deb` ship
   `limen-compiler`. No behaviour change.
2. **Routing**: `bin/main.ml` hands `check`/`caps`/`build` to
   `limen-compiler`, the dune rule, the tests, the escape hatch, docs and
   `ROADMAP.md`.
3. **Recommendation**: this section as `docs/` text and the ROADMAP
   follow-ups (can ride with 2).
4. Homebrew formula: no change needed with B.1; the 0.9 release's
   normal bump picks up the second binary.

Each can merge on its own, in this order; 1 is safe to ship in a 0.8.x.
