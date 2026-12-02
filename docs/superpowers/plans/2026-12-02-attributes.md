# Attributes Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** `@key("k")` and `@deprecated("msg")` in Limen, in both compilers and all tooling, with `as "key"` still accepted but warned and migrated.

**Architecture:** The lexer gets an `@` symbol. The parser reads attributes before items, fields and variants, checks them against a closed table (name, where it may go, arguments) and stores their meaning on the existing declarations: `@key` goes into the same per-field key list `as "key"` fills today, and `@deprecated` into a new `deprecated` slot. There is no generic attribute list in the AST. The checker builds a table of deprecated names and warns (W0003) where one is used from another file. The formatter, `doc` and hover print attributes back from those slots.

**Tech Stack:** OCaml compiler (`src/`), self-hosted compiler in Limen (`selfhost/`), GBNF grammar (`grammar/`), test driver `test/test_limen.ml`, parity script `selfhost/check.sh`.

**Spec:** `docs/superpowers/specs/2026-12-02-attributes-design.md`

## Global Constraints

- Every change goes into both compilers (`src/` and `selfhost/`); `selfhost/check.sh` compares tokens, trees, diagnostics and C, so both must say the same thing at the same span.
- Before each commit: `dune build`, `dune exec ./test/test_limen.exe`, `sh selfhost/check.sh`; before the last commit also `sh selfhost/bootstrap.sh`.
- The self-hosted compiler stays at the bootstrap fixed point: no `.lmn` file compiled by the self-hosted compiler (`src/std`, `selfhost/`, `packages/`, `dev/`) uses `@` until Task 4 is committed.
- SPEC.md changes in the same commit as the behaviour it describes.
- Commit messages: plain, British spelling, no em dashes, no attribution lines of any kind (no `Co-Authored-By`, no "Generated with"). Never push.
- New codes: E0125 unknown attribute, E0126 attribute not allowed here, E0127 attribute given twice, E0128 wrong arguments, W0003 use of a deprecated item, W0004 `as "key"`. Each gets an entry in `Diag.explanations` (`src/diag.ml`) and the SPEC code table.
- Attribute arguments are literals only: a plain string (no interpolation, one line), an integer, `true`, `false`.

## Deviations from the spec

- `@deprecated` on interface methods is left out (E0126 there). Calls through `dyn` and bounds go through a different path in `check_method`; add it when someone asks.
- `@field(n)` is not built (the spec defers it to gRPC).
- The book lives in another repository and is not updated here.

## Review Focus

1. A comment between an attribute and its item, or above the attribute, must survive `limen fmt` in place. Test in Task 3.
2. A deprecated item used inside its own file gives no W0003, including recursion and a method calling a deprecated sibling. Test in Task 2.
3. One use reached twice by the checker (a type resolved in a signature and again in the body, a generic instantiated twice) gives one W0003, not two. Test in Task 2.
4. `@key` and `as "key"` on the same field is E0127, and `@key("x")` on two fields is still E0124. Test in Task 1.
5. `@` followed by a newline, `@ key`, `@key()` and `@key("a", "b")` are errors with a span on the attribute, not a crash or a confusing parse of the next line. Test in Task 1.

---

### Task 1: Attributes in the OCaml lexer, AST and parser

**Files:**
- Modify: `src/lexer.ml` (the symbol table and the `unexpected character` branch near line 458)
- Modify: `src/ast.ml` (`fn_decl`, `struct_decl`, `enum_decl`, `iface_decl`, `alias_decl`)
- Modify: `src/parser.ml` (`parse_item` near line 1040, struct fields near line 1047, enum variants, `parse_foreign` near line 1177 and 1230, the top-level `pub` handling)
- Modify: `src/astdump.ml`, `src/diag.ml`
- Test: `test/test_limen.ml`

**Interfaces:**
- Produces, in `src/ast.ml`:
  - `fn_deprecated : (string * span) option` on `fn_decl`; `st_deprecated`, `en_deprecated`, `if_deprecated`, `ty_deprecated` likewise. The string is the message; the span is the attribute's whole text from `@` to `)`.
  - `st_field_deprecated : (string * (string * span)) list` (field name to message and attribute span) and `en_var_deprecated : (string * (string * span)) list` (variant name to the same).
  - `st_key_attrs : (string * span) list`: the fields whose key was written `@key(...)`, with the attribute's span. A field in `st_keys` but not here was written `as "key"`.
  - `st_keys` is unchanged and holds keys from both forms, so `derive.ml` needs no change.
- Produces the attribute table in `src/parser.ml`: `key` allowed on a named struct field, one string argument, not empty; `deprecated` allowed on a function or method, struct, enum, interface, type alias, named struct field and enum variant, one string argument.

- [ ] **Step 1: Write the failing tests** in `test/test_limen.ml`, beside the field-key tests:

```ocaml
out "attr-key-json"
  "use json\n\nstruct M {\n    @key(\"resourceVersion\") resource_version: Str,\n    name: Str,\n}\n\nfn main(root: Root) {\n    root.stdout.print(json.encode(M { resource_version: \"7\", name: \"a\" }))\n}\n"
  "{\"resourceVersion\":\"7\",\"name\":\"a\"}\n";
errs "attr-deprecated-places"
  "@deprecated(\"a\")\npub fn f() {}\n@deprecated(\"b\") struct S {\n    @deprecated(\"c\") x: Int,\n}\n@deprecated(\"d\")\nenum E {\n    @deprecated(\"e\") A,\n    B,\n}\n@deprecated(\"f\") interface I {\n    fn g(self)\n}\n@deprecated(\"g\") type T = Int\nfn main() {}\n" [];
says "attr-unknown" "@depracated(\"x\")\nfn f() {}\nfn main() {}\n" "E0125" "did you mean `deprecated`?";
says "attr-misplaced-key" "@key(\"x\")\nfn f() {}\nfn main() {}\n" "E0126" "`@key` goes on a struct field";
says "attr-on-test" "@deprecated(\"x\")\ntest \"t\" {}\nfn main() {}\n" "E0126" "";
says "attr-on-embedded" "struct U { x: Int }\nstruct A {\n    @key(\"u\") U,\n}\nfn main() {}\n" "E0126" "";
says "attr-twice" "@deprecated(\"a\") @deprecated(\"b\")\nfn f() {}\nfn main() {}\n" "E0127" "";
says "attr-key-and-as" "struct S {\n    @key(\"a\") x: Int as \"b\",\n}\nfn main() {}\n" "E0127" "";
errs "attr-key-dup-key" "struct S {\n    @key(\"k\") a: Int,\n    @key(\"k\") b: Int,\n}\nfn main() {}\n" [ "E0124" ];
says "attr-no-args" "@deprecated\nfn f() {}\nfn main() {}\n" "E0128" "`@deprecated(\"message\")`";
says "attr-empty-args" "struct S {\n    @key() x: Int,\n}\nfn main() {}\n" "E0128" "";
says "attr-two-args" "struct S {\n    @key(\"a\", \"b\") x: Int,\n}\nfn main() {}\n" "E0128" "";
says "attr-int-arg" "@deprecated(3)\nfn f() {}\nfn main() {}\n" "E0128" "";
says "attr-empty-key" "struct S {\n    @key(\"\") x: Int,\n}\nfn main() {}\n" "E0128" "cannot be empty";
says "attr-interp" "@deprecated(\"use {x}\")\nfn f() {}\nfn main() {}\n" "E0128" "plain string";
says "attr-bare-at" "@\nfn f() {}\nfn main() {}\n" "E0003" "";
says "attr-space" "@ deprecated(\"x\")\nfn f() {}\nfn main() {}\n" "E0003" "";
errs "attr-before-pub-and-on-method" "struct P { x: Int }\n@deprecated(\"use y\")\npub fn x2(self: P) -> Int {\n    self.x\n}\nfn main() {}\n" [];
```

Also add `"E0125"; "E0126"; "E0127"; "E0128"` to whatever list the `*-explained` checks use (see `tuple-assign-explained` near line 14332).

- [ ] **Step 2: Run them and see them fail**

Run: `dune build 2>&1 | head; dune exec ./test/test_limen.exe -- attr-` (or the suite's name filter; see `selected`).
Expected: FAIL, `unexpected character `@`` (E0001).

- [ ] **Step 3: Lex `@`** as `SYM "@"`. An identifier must follow with no space between (`@ key` is E0003 "an attribute is `@` and its name, with no space between").

- [ ] **Step 4: Add the AST slots** listed under Interfaces, set to `None`/`[]` at every record built in `parser.ml` (including tests, benches and foreign items) and anywhere else `dune build` reports a missing field.

- [ ] **Step 5: Parse attributes** with `parse_attrs : st -> attr list` (a parser-local record: name, name span, whole span, arguments with spans) called before `pub`/items at top level, before each struct field and before each enum variant. Attributes may be on the same line as what follows or on lines above. Then `apply_attrs : target -> attr list -> ...` validates against the table and fills the AST slots. Messages, all `Diag.Fatal` like the field-key errors:
  - E0125 ``unknown attribute `@NAME` ``, with ``did you mean `deprecated`?`` / `` `key` `` when the edit distance is at most 2 (reuse the `did you mean` helper `check.ml` uses near line 267 if it can be shared, otherwise a local one), and a note listing the known attributes.
  - E0126 `` `@key` goes on a struct field `` / `` `@deprecated` goes on a function, a type, a field or a variant `` (plus for an embedded struct: the existing note `give it a field name to key it`).
  - E0127 `` `@NAME` is given twice `` with a note at the first; for `@key` plus `as`: `` the field's key is given twice, by `@key` and by `as` ``.
  - E0128 `` `@deprecated` takes one string: `@deprecated("message")` `` / `` `@key` takes one string: `@key("name")` ``; empty key: `a field's key cannot be empty`; interpolation: `must be a plain string, without interpolation`.

- [ ] **Step 6: Dump attributes** in `src/astdump.ml` after the item or field they belong to (for example `deprecated "msg"` and `key-attr`), so `selfhost/check.sh` can compare trees in Task 4.

- [ ] **Step 7: Add explanations** for E0125 to E0128 in `src/diag.ml`, in the existing style (what is wrong, one example, what to write instead).

- [ ] **Step 8: Run the tests and see them pass**

Run: `dune build && dune exec ./test/test_limen.exe`
Expected: all pass, including every existing test.

- [ ] **Step 9: SPEC**: a new subsection "Attributes" in section 4 (after the struct field-key bullet) with the rules (closed set, literal arguments, placement, once each) and a table of `@key` and `@deprecated`; the grammar in section 16 gets `attr = "@" IDENT "(" literal { "," literal } ")"` and `{ attr }` before items, fields and variants; the code table gets E0125 to E0128. The field-key bullet says `@key("k")` is the way to write a key and `as "k"` the old form.

- [ ] **Step 10: Commit**

```bash
git add src/lexer.ml src/ast.ml src/parser.ml src/astdump.ml src/diag.ml test/test_limen.ml SPEC.md
git commit -m "Attributes: @key and @deprecated in the OCaml parser"
```

`selfhost/check.sh` still passes: it reads `.lmn` files, and none uses `@` until Task 4. `grammar/check-suite.sh` dumps the suite's sources and will reject the new ones until Task 5; run it only from Task 5 on.

---

### Task 2: W0003, uses of a deprecated item (OCaml)

**Files:**
- Modify: `src/check.ml` (`check_program` near line 3718 to build the table; `check_var` 1363, `check_call` 1586, `check_field` 1762, `check_method` 1878, `check_struct_lit` 2522, `check_pat` 2698, `resolve` 300)
- Modify: `src/diag.ml`
- Test: `test/test_limen.ml`

**Interfaces:**
- Consumes: the `*_deprecated` slots from Task 1.
- Produces: `deprecated : (string, string * string) Hashtbl.t` on the checker context (key to message and declaring file). Keys: a function's or type's qualified name (`m.load`, `Config`); a method `Type::name` (the key `check_method` already builds near line 1866); a field `Struct.field`; a variant `Enum.Variant`.
- Produces: `deprecated_use : ctx -> what:string -> key:string -> span -> unit`, which reports W0003 when the key is in the table and `span.file` differs from the declaring file, at most once per (key, span).

- [ ] **Step 1: Write the failing tests**, using `errs ~modules` and `says`:

```ocaml
let lib = "@deprecated(\"use load_all\")\npub fn load() -> Int {\n    load() + 0\n}\npub fn load_all() -> Int {\n    load()\n}\npub struct S {\n    @deprecated(\"use y\") x: Int,\n    y: Int,\n}\n@deprecated(\"use S\")\npub struct Old { a: Int }\npub enum E {\n    @deprecated(\"use B\") A,\n    B,\n}\n@deprecated(\"use twice2\")\npub fn twice(self: S) -> Int {\n    self.y * 2\n}\n" in
errs ~modules:[ ("lib", lib) ] "deprecated-own-file-silent" "use lib\nfn main() {}\n" [];
errs ~modules:[ ("lib", lib) ] "deprecated-fn" "use lib\nfn main() {\n    let _ = lib.load()\n}\n" [ "W0003" ];
(* give `says` an optional ?modules, passed to `compile`, as `errs` has *)
says ~modules:[ ("lib", lib) ] "deprecated-fn-message" "use lib\nfn main() {\n    let _ = lib.load()\n}\n" "W0003" "`load` is deprecated: use load_all";
errs ~modules:[ ("lib", lib) ] "deprecated-fn-value" "use lib\nfn main() {\n    let f = lib.load\n    let _ = f()\n}\n" [ "W0003" ];
errs ~modules:[ ("lib", lib) ] "deprecated-field" "use lib\nfn main() {\n    let s = lib.S { x: 1, y: 2 }\n    let _ = s.x\n}\n" [ "W0003"; "W0003" ];
errs ~modules:[ ("lib", lib) ] "deprecated-field-pattern" "use lib\nfn f(s: lib.S) -> Int {\n    match s {\n        lib.S { x, .. } => x,\n    }\n}\nfn main() {}\n" [ "W0003" ];
errs ~modules:[ ("lib", lib) ] "deprecated-type-once" "use lib\nfn f(o: lib.Old) -> lib.Old {\n    o\n}\nfn main() {}\n" [ "W0003"; "W0003" ];
errs ~modules:[ ("lib", lib) ] "deprecated-variant" "use lib\nfn f(e: lib.E) -> Int {\n    match e {\n        lib.A => 1,\n        lib.B => 2,\n    }\n}\nfn main() {\n    let _ = f(lib.A)\n}\n" [ "W0003"; "W0003" ];
errs ~modules:[ ("lib", lib) ] "deprecated-method" "use lib\nfn main() {\n    let s = lib.S { x: 1, y: 2 }\n    let _ = s.twice()\n}\n" [ "W0003"; "W0003" ];
```

Counts above are one per written use: in `deprecated-field` the literal's `x:` and `s.x`; in `deprecated-type-once` the parameter and the return type, each once however often the checker resolves them; in `deprecated-method` the literal's `x:` and the call. If a qualified struct pattern (`lib.S { x, .. }`) or unit variant (`lib.A`) is not valid syntax, write the test the way the language allows and keep the expected count. Add one test that W0003 does not stop the program running (an `out` test using `lib.load()` with modules). Add `W0003` to the explained list.

- [ ] **Step 2: Run them and see them fail** (no W0003 reported).

- [ ] **Step 3: Build the table** in `check_program` from every item's `*_deprecated` slot, the declaring file being the slot's span `file`.

- [ ] **Step 4: Call `deprecated_use`** at each place a name is resolved to one of those items: a function or unit variant by name (`check_var`), a constructor call (`check_call`), a field read (`check_field`), a method (`check_method`, the resolved `Type::name`), a field in a struct literal (`check_struct_lit`), a variant or field in a pattern (`check_pat`), a named type (`resolve`). The span is the name's span. Message: `` `NAME` is deprecated: MESSAGE ``, severity warning, code W0003, no fix.

- [ ] **Step 5: W0003 explanation** in `src/diag.ml`: what deprecation means, that uses inside the declaring file are not reported, that the program still builds.

- [ ] **Step 6: Run the tests and see them pass.** Run: `dune build && dune exec ./test/test_limen.exe`. Expected: all pass.

- [ ] **Step 7: SPEC**: in the Attributes subsection, what W0003 reports and where (uses in other files only), and the code table row.

- [ ] **Step 8: Commit** `git commit -m "W0003: a use of a deprecated item from another file"` with `src/check.ml src/diag.ml test/test_limen.ml SPEC.md`.

---

### Task 3: Formatter, doc and hover (OCaml)

**Files:**
- Modify: `src/fmt.ml` (`item` near line 787, `field_end`, `struct_close`, the enum printer, item start for `leading`)
- Modify: `src/doc.ml` (near line 128), `src/lsp.ml` (`hover_items` near line 232)
- Test: `test/test_limen.ml` (`fmt_case`, the `doc-*` and `lsp-hover-*` tests)

**Interfaces:**
- Consumes: the AST slots from Task 1.
- Produces: one printed form, used by all three: an item's `@deprecated(...)` on its own line above the item (above `pub`); a field's or variant's attributes on its line before its name, `@key` first; each attribute printed from its source text (slice of its span), so string escapes stay as written. `as "k"` is printed as `@key("k")`.

- [ ] **Step 1: Write the failing tests**:

```ocaml
fmt_case "fmt-attr-item" "@deprecated(\"x\")  pub fn f() {}\nfn main() {}\n" "@deprecated(\"x\")\npub fn f() {}\n\nfn main() {}\n";
fmt_case "fmt-attr-field" "struct S {\n    @key(\"k\")\n    x: Int,\n    @deprecated(\"d\")   @key(\"m\") y: Int,\n}\n" "struct S {\n    @key(\"k\") x: Int,\n    @key(\"m\") @deprecated(\"d\") y: Int,\n}\n";
fmt_case "fmt-as-to-key" "struct S {\n    x: Int as \"k\",\n}\n" "struct S {\n    @key(\"k\") x: Int,\n}\n";
fmt_case "fmt-attr-comments" "// above\n@deprecated(\"x\")\n// between\nfn f() {}\n" "// above\n@deprecated(\"x\")\n// between\nfn f() {}\n";
fmt_case "fmt-attr-variant" "enum E {\n    @deprecated(\"x\") A,\n    B,\n}\n" "enum E {\n    @deprecated(\"x\") A,\n    B,\n}\n";
```

A `doc-deprecated` test: the Markdown for `@deprecated("use g") pub fn f()` contains `@deprecated("use g")\npub fn f()` inside the signature block, and a field with `@key("k") x: Int` shows that text. An `lsp-hover-field-attr` test like `lsp-hover-field-key` expecting `` ```limen\n@key("current-context") current_context: Str\n``` ``. Update `lsp-hover-field-key` and the doc field-key test to the `@key` form, since `as` is now printed as `@key`.

The `fmt-attr-comments` expectation is a decision: a comment between an attribute and its item stays there. If the formatter's comment model cannot hold it, the test changes to move it above the attribute, and the plan's reviewer is told.

- [ ] **Step 2: Run and see them fail.**

- [ ] **Step 3: Implement** the printed form above. An item's start for comment placement is its first attribute's span when it has one; a field's end (`field_end`) is unchanged for `@key` fields (the type), and still the key's string for `as` fields until they are rewritten.

- [ ] **Step 4: Run** `dune build && dune exec ./test/test_limen.exe`. Expected: all pass; the formatter's own idempotence checks (`fmt_checked`) pass on every source in the suite.

- [ ] **Step 5: Commit** `git commit -m "fmt, doc and hover print attributes; fmt writes as \"key\" as @key"`.

---

### Task 4: The self-hosted compiler

**Files:**
- Modify: `selfhost/lexer.lmn`, `selfhost/ast.lmn` (`FnDecl`, `Field`, `StructDecl`, `Variant`, `EnumDecl`, `IfaceDecl`, `AliasDecl`), `selfhost/parser.lmn` (`struct_field` near line 1537, items, variants, foreign), `selfhost/ast_print.lmn`, `selfhost/astdump/astdump.ml`, `selfhost/loaddump/loaddump.ml` if it prints the AST, `selfhost/typecheck.lmn` (`fields_and_variants` near line 658), `selfhost/checker.lmn` (`check_var` 566, `check_call` 1133, `check_field` 1316, `check_method` 1623, `check_struct_lit` 2960, `check_pat` 3156, `check_variant_pat` 3336), `selfhost/env.lmn` (`resolve_named` 563, and a `deprecated` map on `State` or `Cx`)
- Create: `selfhost/tests/attrs.lmn`, `selfhost/tests/err-attr-unknown.lmn`, `err-attr-misplaced.lmn`, `err-attr-twice.lmn`, `err-attr-args.lmn`, `err-attr-space.lmn`, `selfhost/tests/check/attr-deprecated/` (a loader-style directory with `main.lmn` and `lib.lmn`, if `tests/check` takes directories; otherwise in `selfhost/tests/load/`), `selfhost/tests/c/attrs.lmn`

**Interfaces:**
- Consumes: everything Tasks 1 and 2 decided; the self-hosted compiler must give the same tokens, tree dump, diagnostics (code, span, message, notes) and C.
- Produces, in `selfhost/ast.lmn`: `deprecated: Option[(Str, Span)]` on `FnDecl`, `StructDecl`, `EnumDecl`, `IfaceDecl`, `AliasDecl`, `Field` and `Variant`; `key_attr: Option[Span]` on `Field` (the `@key` attribute's span; `key` keeps holding the key from either form).

- [ ] **Step 1: Write the edge cases** listed under Files, one per error from Task 1 (same sources as the OCaml tests), `attrs.lmn` with every allowed placement, `c/attrs.lmn` with `@key` round-tripping through json and yaml, and the deprecated pair across two files.

- [ ] **Step 2: Run** `sh selfhost/check.sh`. Expected: FAIL on the new files (the self-hosted lexer rejects `@`).

- [ ] **Step 3: Implement** the lexer, AST, parser and validation, then the dump, then W0003 (`deprecated_use` with the same keys, file test and once-per-span rule as Task 2), mirroring the OCaml code function for function.

- [ ] **Step 4: Run** `sh selfhost/check.sh` and `dune exec ./test/test_limen.exe`. Expected: both pass.

- [ ] **Step 5: Commit** `git commit -m "Attributes and W0003 in the self-hosted compiler"`.

---

### Task 5: Grammar

**Files:**
- Modify: `grammar/limen.gbnf` (`top`, `item`, `field` line 63, `variant` line 70)
- Create: `grammar/tests/accept/attributes.lmn`, `grammar/tests/reject/attr-unknown.lmn`, `grammar/tests/reject/attr-space.lmn`, `grammar/tests/reject/attr-no-args.lmn`

**Interfaces:**
- Produces: `attr ::= "@" ("key" | "deprecated") "(" ws plainstr ws ")"` (reuse the rule that `fkey` uses for a one-line plain string), `(attr (sp1 | nl))*` before `top`'s items, and `(attr sp1)*` before `field` and `variant`. The grammar only knows the two names, so constrained decoding never writes an unknown one.

- [ ] **Step 1:** Add the accept file (every placement from `attr-deprecated-places` plus `@key` fields and `as` fields) and the three reject files.
- [ ] **Step 2:** Run `sh grammar/check-suite.sh`. Expected: FAIL on the new files.
- [ ] **Step 3:** Change the grammar.
- [ ] **Step 4:** Run `sh grammar/check-suite.sh`. Expected: PASS, including every program the test suite dumps.
- [ ] **Step 5:** Commit `git commit -m "Grammar: attributes"`.

---

### Task 6: W0004 and moving every key to `@key`

**Files:**
- Modify: `src/check.ml` (beside E0124 near line 3718), `src/diag.ml`, `selfhost/typecheck.lmn` (beside E0124 near line 658)
- Modify: `src/std/kube.lmn`, `dev/k8s/gen.lmn` (its own fields and the code that writes `as "..."` into the package), `packages/k8s/k8s.lmn`, `grammar/tests/accept/field-keys.lmn` (keep: it tests the old form), `selfhost/tests/c/field-keys.lmn` (keep), every `test/test_limen.ml` test whose source uses `as "key"` and expects no diagnostics
- Test: `test/test_limen.ml`

**Interfaces:**
- Consumes: `st_keys` and `st_key_attrs` (OCaml), `key` and `key_attr` (self-hosted): a field with a key and no `@key` attribute was written with `as`.
- Produces: W0004 at the `as` clause, `` `as "KEY"` is now written `@key("KEY")` ``, with a fix of two edits: insert `@key(LITERAL) ` at the field name's start, and delete from the end of the field's type to the end of the key's string. LITERAL is the key's source text; if the checker has no source text, quote the key escaping `\`, `"` and `{` the way the lexer reads them back.

- [ ] **Step 1: Write the failing tests**:

```ocaml
errs "as-key-warns" "struct S {\n    x: Int as \"k\",\n}\nfn main() {}\n" [ "W0004" ];
(let src = "struct S {\n    x: Int as \"k-1\",\n    y: Int,\n}\nfn main() {}\n" in
 let _, ds, _ = compile "as-key-fix" src in
 let fixed = apply_fixes src ds in
 let _, ds2, _ = compile "as-key-fixed" fixed in
 ok "as-key-fix" (codes ds2 = [] && Interp_util.find_sub fixed "@key(\"k-1\") x: Int," 0 <> None) fixed);
errs ~modules:[] "kube-no-warnings" "use kube\nfn main() {}\n" [];
```

and a test that `packages/k8s/k8s.lmn` checks with no W0004 (whatever test already loads it; see `test/k8s/use.lmn`).

- [ ] **Step 2: Run and see them fail.**

- [ ] **Step 3: Implement W0004** in both checkers, with the explanation (old form still read, removed at 1.0, the fix and `limen fmt` both rewrite it).

- [ ] **Step 4: Move the sources:** `limen fmt` `src/std/kube.lmn`, `dev/k8s/gen.lmn` and `packages/k8s/k8s.lmn` (the formatter writes `@key` from Task 3); change `gen.lmn`'s emitter to write `@key("...") name: T,`; if the OpenAPI inputs are available, rerun `dev/k8s/gen.lmn` and confirm its output is byte-identical to the formatted `packages/k8s/k8s.lmn`. Change the `test_limen.ml` sources that use `as` and expect `[]` to `@key`, leaving `field-key-*` tests that are about `as` itself on `as` with `W0004` added to their expected codes.

- [ ] **Step 5: Run everything:** `dune build && dune exec ./test/test_limen.exe && sh selfhost/check.sh && sh grammar/check-suite.sh && sh selfhost/bootstrap.sh`. Expected: all pass, bootstrap at the fixed point.

- [ ] **Step 6: SPEC and ROADMAP:** the field-key bullet and the json/yaml/sql sections write keys as `@key`; `as "key"` described once as the old form (W0004, removed at 1.0); W0004 in the code table. ROADMAP 1.0: replace "Attributes: decide before 1.0" with "Attributes (done): `@key`, `@deprecated`; remove `as \"key\"`; `@field(n)` with gRPC". The design note's status line becomes "Accepted; `@key` and `@deprecated` built".

- [ ] **Step 7: Commit** `git commit -m "W0004: as \"key\" is now @key; std, k8s and the generator use @key"`.
