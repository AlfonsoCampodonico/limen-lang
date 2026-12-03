# Signed integer types: implementation plan

**Goal:** `Int8`, `Int16`, `Int32` as wrapping fixed-size types following
the `UInt` rules, `Int64` an alias of `Int`, foreign `Int32` the real type,
and json, yaml, sql and protobuf converting every fixed-size integer type.

**Spec:** `docs/superpowers/specs/2026-12-03-signed-ints-design.md`.

## Global constraints

As in `2026-12-03-mut-everywhere.md`: every change in `src/` and
`selfhost/`, both backends, identical messages and C; `dune test --root .`,
`DUNE_ROOT=$PWD sh selfhost/check.sh`, `selfhost/bootstrap.sh`,
`sh grammar/check-suite.sh`, outside Claude's sandbox; no attribution.
Breaking only where the note says (foreign `Int32`).

## Tasks

1. **Type.** `TUInt of int` becomes `TFixed of bool * int` (signed, bits)
   in `src/types.ml` and selfhost's `Ty`; `show` writes `Int8`..`Int32`,
   `UInt8`..`UInt64`. `Int64` resolves to `TInt` wherever type names
   resolve (both compilers), so it never appears in messages as itself.
2. **Checker.** Literals take the expected fixed type and must fit (E0201,
   negative literals through unary minus); operators, comparisons, `match`
   patterns, map keys as for `UInt`; no mixing (E0201 with the conversion as
   the fix). Methods: `to_int8/16/32` and `to_uint8..64` on `Int` and every
   fixed type, `to_int`, `to_str`, `to_float`, `min`, `max`,
   `rotate_left`, `rotate_right`, and `abs` on the signed ones.
3. **Interpreter.** Signed wrapping by sign-extending from `bits` after
   each operation; arithmetic `>>`; shift by >= width gives 0 or -1;
   `MIN / -1` wraps; division by zero panics with `Int`'s message.
4. **IR and C.** `int8_t`/`int16_t`/`int32_t` C types; casts after
   arithmetic as `UInt` has; signed shift helper for `>>` and the
   width rule; show and hash; `switch`. Runtime macros as needed.
5. **Foreign.** `Int8`, `Int16`, `Int32` and the `UInt` types cross in
   parameters, results, `Out`, `mut` parameters and struct fields, in the
   interpreter's stub and in C. Drop the `Int32` range-check panic. Update
   the standard library's foreign declarations and their callers
   (`n.to_int32()`, `r.to_int()`), and the examples and tests.
6. **Derive.** json, yaml and sql encode the fixed types as numbers and
   decode refusing out-of-range numbers with a path error; protobuf maps
   `Int32` to `int32`, `UInt32` to `uint32`, `UInt64` to `uint64`, `Int8`,
   `Int16`, `UInt8`, `UInt16` through the 32-bit encodings with a range
   check on decode. Both compilers.
7. **Tests and docs.** Both backends: arithmetic and wrapping edge cases,
   shifts, literals and E0201s, conversions, maps, matches, FFI round trips
   (a C file in the test), each format's round trip and range errors;
   `selfhost/tests` (parse, check, ir, c). SPEC sections 3, 5 (operators
   table, including the `UInt` types), 9, 11, 19 and the changelog of
   breaking changes if there is one; ROADMAP moves signed types to done.
