# `limen fmt` and `limen doc` in the compiler written in Limen

Status: approved in the task brief (port both, route both, keep OCaml as
the reference); `fmt` first, `doc` second, one PR each.

## Intent

Next step of the self-hosted default (see
2026-12-04-selfhost-default-design.md, "what moves to Limen"): `fmt` and
`doc` run in `limen-compiler`, so a C-only build of Limen does more of
what `limen` does. Nothing users see changes.

Anti-goals: any byte of difference in stdout, stderr, exit status or a
written file; the language server or MCP server changing what they call.

## Approaches

1. **Port each over the self-hosted AST** (chosen). `selfhost/fmt.lmn` and
   `selfhost/doc.lmn` follow `src/fmt.ml` and `src/doc.ml` function by
   function over `selfhost/ast.lmn`, whose trees and spans `check.sh`
   already proves equal to the OCaml parser's. The lexer also hands back
   the comments, as `Lexer.comments` does.
2. Print from tokens instead of the tree. Rejected: a second design that
   would have to be proved equal case by case; the OCaml one is the spec.
3. Keep them in OCaml behind `limen-compiler`. Rejected: the point is to
   move them.

## Design

- `selfhost/lexer.lmn`: `lex` keeps the top-level comments
  (`lex_comments`), as the OCaml lexer's `comments` (start, end, trimmed
  text). Interpolations, lexed apart, keep none, as in OCaml.
- `selfhost/fmt.lmn`: the formatter. The OCaml mutable context becomes a
  struct passed `mut`; pending comments are a sorted list with a cursor;
  `line_of` uses precomputed line starts. `parse_migrating` applies the
  E0130 fix (`as "key"` to `@key("key")`) and parses again.
- `selfhost/doc.lmn` (second PR): Markdown and `--html`, with the design's
  CSS and mark embedded from `src/design`, standard library modules from
  `sources.std()` in the OCaml order.
- `selfhost/limen.lmn`: `fmt FILE... [--write|--check]` and `doc ...`
  with bin/main.ml's argument handling, messages and exit codes.
- `bin/main.ml`: `fmt` and `doc` go through `routed` once their arguments
  are valid; usage errors stay in OCaml (the Limen compiler's usage text
  has an extra `eval` line). `LIMEN_COMPILER=ocaml` keeps them in OCaml.
- `selfhost/check.sh`: `fmt` (stdout, `--check`, `--write` on a copy) and
  later `doc` (Markdown, `--html`, `--all`, `--std`) compared through
  `limen` on every repository file, the edge cases, `selfhost/tests/fmt`
  and the book.

Left to the builder: Limen idioms, file layout inside `selfhost/`.
