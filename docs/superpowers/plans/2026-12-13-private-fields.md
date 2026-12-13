# Private fields Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Struct fields are private to their module unless marked `pub`, and a struct or enum that ends with `..` may gain fields or variants.

**Architecture:** Both compilers keep `pub` per field and `..` per type in the syntax tree. The checker compares the file of each written use with the file that declares the type, as it does for private methods. Code the compiler writes is exempt; the call that asked for it is checked instead.

**Tech Stack:** OCaml 5 and dune (`src/`), Limen (`selfhost/`).

**Spec:** [2026-12-13-private-fields-design.md](../specs/2026-12-13-private-fields-design.md)

## Global Constraints

- Every change goes into both compilers; `sh selfhost/check.sh` compares them on every file, message for message.
- `dune build`, `dune exec ./test/test_limen.exe`, `sh selfhost/check.sh` and `sh selfhost/bootstrap.sh` pass.
- Codes: E0402 a private field, E0406 a literal of a struct that may grow, E0206 a pattern without `..`, E0204 a match without `_`, E0212 a conversion, E0133 and E0132 a shape. Only E0406 is new.
- The generated C does not change.
- No Claude attribution in commits. No merge, tag or release without the user.

## Review Focus

- A program in one file, with no `pub` anywhere, converts and shapes its own types as before.
- `q.size` where `size` is a private field and a `pub` method gives the method in another module, the field in its own.
- A private field added to an embedded struct neither hides a deeper name nor makes one ambiguous.
- A match on a growing enum nested in a tuple, an `Option` or an or-pattern still needs its `_`, and that `_` is never W0002.
- A field and a type declared in a module of the same package but another file are private too, the standard library's included.

## Tasks

### Task 1: Syntax

**Files:** `src/ast.ml`, `src/parser.ml`, `src/prelude.ml`, `src/astdump.ml`, `src/fmt.ml`; `selfhost/ast.lmn`, `parser.lmn`, `prelude.lmn`, `ast_print.lmn`, `fmt.lmn`; `grammar/limen.gbnf`, `grammar/tests/`; tests in `test/test_limen.ml`, `selfhost/tests/fmt/`, `selfhost/tests/`.

**Produces:** OCaml `st_pub_fields : string list`, `st_grows : span option`, `en_grows : span option`; Limen `Field.public: Bool`, `StructDecl.grows: Option[Span]`, `EnumDecl.grows: Option[Span]`.

- [ ] Tests: `limen fmt` gives `pub x: Int,`, `pub auth.User,` and `..` on its own line last, and is unchanged on its own output; `..` before another field or variant is E0003 "`..` comes last"; `..` in a C struct is refused; `pub` in an enum is refused
- [ ] Parse, print and format in both compilers, and the grammar
- [ ] Commit

### Task 2: Migration

**Files:** `bin/main.ml`, `src/fmt.ml`, `selfhost/limen.lmn`, `selfhost/fmt.lmn`; every `pub struct` in `src/std`, `selfhost`, `packages/k8s`, `selfhost/tests`, `examples`; `test/test_limen.ml`; `packages/k8s/gen`.

- [ ] Test: `limen fmt --pub-fields FILE` marks each field of each `pub struct`, C structs and embedded structs included, leaves a struct that is not `pub` alone, and is unchanged on its own output
- [ ] Implement it, with `--write` and `--check`
- [ ] Run it over the repository, the prelude and the k8s generator's output; commit apart from the code

### Task 3: Field privacy

**Files:** `src/check.ml`, `src/embed.ml`, `src/diag.ml`; `selfhost/checker.lmn`, `env.lmn`, `forwarders.lmn`, `explain.lmn`; cases in `selfhost/tests/check/private-fields/`.

- [ ] Cases: read, assign, `mut` argument, `with`, literal, pattern with and without `..`, `let` and `for` patterns, `?.`, accessor named as the field, embedded `pub` and private, ambiguity, interface through a private embedded struct, generic code, printing and `==` allowed
- [ ] Implement with the messages of the design, the constructor note and the `pub` fix
- [ ] Commit

### Task 4: Conversions and shapes

**Files:** `src/derive.ml`, `src/deriving.ml`; `selfhost/derive.lmn`, `deriving.lmn`; cases in `selfhost/tests/check/private-conversions/`.

- [ ] Cases: encode and decode of a type with a private field from its own module (allowed), from another (E0212), nested in a local struct, list and map (E0212), through `@encode`/`@decode` (allowed), a growing struct (allowed), sql and protobuf; `shape.of()` the same (E0133), `@derive(shape)` over another module's (E0132); `default()` (allowed)
- [ ] Implement, commit

### Task 5: Types that may grow

**Files:** `src/check.ml`; `selfhost/checker.lmn`, `exhaust.lmn`; cases in `selfhost/tests/check/growing/`.

- [ ] Cases: literal E0406, pattern E0206, `with` allowed, match E0204 with the `_` fix, nested matches, `_` not W0002, own module unchanged
- [ ] Implement, commit

### Task 6: The standard library

**Files:** `src/std/*.lmn`, `src/prelude.ml`, `fuzz/`, `examples/`, tests.

- [ ] Narrow the types as the design's tables say; add `http.new_request`, `http.respond`, `uuid.to_bytes`
- [ ] Test: from outside, `collections.Deque` cannot be built by literal or by `json.decode`
- [ ] Commit

### Task 7: Tools and documents

**Files:** `src/doc.ml`, `src/lsp.ml`, `src/mcp.ml`, `selfhost/doc.lmn`, `selfhost/mcp.lmn`; `SPEC.md`, `ROADMAP.md`, `editors/`; the book.

- [ ] Tests: `limen doc` hides private fields and says so, `--all` shows them, `..` is shown; completion in another file leaves them out
- [ ] Implement; write SPEC sections 4, 5, 7, 13, 15, 16, 18, 19 and the ROADMAP entry; commit
- [ ] The book: migrate its examples and say it in the modules chapter, as its own PR

### Task 8: Finish

- [ ] Merge `origin/main`, run the four checks, read the whole diff once, open the PR
