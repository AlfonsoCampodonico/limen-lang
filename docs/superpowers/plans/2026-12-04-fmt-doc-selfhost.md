# fmt and doc in the self-hosted compiler: Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** `limen fmt` and `limen doc` run in `limen-compiler` (selfhost/limen.lmn) with output identical to the OCaml ones.

**Architecture:** Port `src/fmt.ml` and `src/doc.ml` over `selfhost/ast.lmn`; add `fmt`/`doc` commands to `selfhost/limen.lmn`; route them from `bin/main.ml` via `routed`; prove parity in `selfhost/check.sh`.

**Tech Stack:** Limen (selfhost), OCaml (bin/), POSIX sh.

**Spec:** docs/superpowers/specs/2026-12-04-fmt-doc-selfhost-design.md

## Global Constraints

- Byte-identical stdout, stderr, exit status and written files against `LIMEN_COMPILER=ocaml`.
- OCaml `src/fmt.ml`, `src/doc.ml` unchanged; lsp/mcp keep calling them.
- Usage errors (`fmt needs at least one FILE`, unknown doc option, `-o` without file) stay in OCaml: route only valid argument lists.
- Done = `dune build`, `dune exec ./test/test_limen.exe`, `sh selfhost/check.sh`, `sh selfhost/bootstrap.sh` pass.

## Review Focus

- A file that does not parse: same rendered diagnostic, exit 1, earlier files' output kept.
- A missing file / a directory as FILE: same `limen: ...` message, exit 2.
- `as "key"` (E0130) inputs: rewritten the same, including several in one file.
- Comments everywhere (after operators, in arg lists, after attributes, end of file).
- `--write` with unchanged input must not touch the file; `--check` lists files in order.

Each is a file in `selfhost/tests/fmt/` compared by check.sh (Task 3).

---

### Task 1: comments from the lexer

**Files:** Modify `selfhost/lexer.lmn`

- [ ] `pub struct Comment { lo: Int, hi: Int, text: Str }`; `pub fn lex_comments(src: Str) -> Result[(List[Token], List[Comment]), LexError]`; `lex` returns its tokens. Text trimmed as OCaml `String.trim`.
- [ ] check.sh "files lex the same" still passes.

### Task 2: selfhost/fmt.lmn

**Files:** Create `selfhost/fmt.lmn`

**Produces:** `pub fn format(file: Str, src: Str) -> Result[Str, diag.Diag]` (Err: the parse error as a Diag over file 0, path `file`, the migrated text).

- [ ] Port fmt.ml function by function (ctx as `mut self` struct; comment cursor; line starts for `line_of`; `seq` over `List[ast.Expr]`).
- [ ] `parse_migrating`: on E0130 with a fix, splice and reparse.

### Task 3: the command, routing and parity

**Files:** Modify `selfhost/limen.lmn`, `bin/main.ml`, `selfhost/check.sh`, `ROADMAP.md`, `SPEC.md` if it names what is routed; Create `selfhost/tests/fmt/*.lmn`.

- [ ] `fmt` in limen.lmn: mode from `--write`/`--check`, read errors as OCaml's `Sys_error` text, exit 2; parse error rendered, exit 1; `not formatted: F` on stderr, exit 1.
- [ ] bin/main.ml: `routed ("fmt" :: rest)` when files are non-empty.
- [ ] check.sh `compare_fmt`: stdout+stderr+exit for `fmt F`, `fmt --check F`, and `fmt --write` on a copy (file contents compared) over `$files`, `selfhost/tests/*.lmn`, `selfhost/tests/fmt/*.lmn`, book examples.
- [ ] Locally also: every program the test suite dumps (`LIMEN_DUMP_DIR`).
- [ ] Four checks; commit; PR.

### Task 4: selfhost/doc.lmn (second PR)

**Files:** Create `selfhost/doc.lmn`; modify `selfhost/limen.lmn`, `bin/main.ml`, `selfhost/check.sh`, `ROADMAP.md`.

**Produces:** `pub fn markdown(mods: List[ModuleDoc]) -> Str`, `pub fn html(mods: List[ModuleDoc]) -> Str`, `pub fn load(...)`.

- [ ] Port doc.ml; CSS/mark embedded from `src/design` as OCaml's `Design` has them; std module order as `Modules.std_modules`.
- [ ] `doc` command with `--std --all --html -o`; route after argument parsing.
- [ ] check.sh `compare_doc`: Markdown, `--all`, `--html` per file; `--std` once; book examples.
- [ ] Four checks; commit; PR.
