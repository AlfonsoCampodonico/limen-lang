# Signed integer types: design note

Status: Accepted (2026-12-03), with every open question settled as proposed. ROADMAP.md had this after 1.0; it moves before it, so the
types are settled by the stability promise.

## Intent

`UInt8` to `UInt64` (0.7) cover bytes, hashes and C's unsigned formats.
Their signed partners are missing: a 16-bit sample, a 32-bit protobuf
`int32` or `sint32`, a C `int8_t` field, a file format's signed offsets.
Today such a value is an `Int` that the program keeps in range by hand.

## The rule

`Int8`, `Int16`, `Int32` follow every rule of the `UInt` types (SPEC.md
section 3), with two's-complement wrapping:

- Arithmetic wraps modulo 2^bits (`Int8` 127 + 1 is -128); `x / -1` and
  `x % -1` of the smallest value wrap, as for `Int`; division by zero panics.
- `>>` shifts in the sign; a shift by the width or more gives 0, or -1 for a
  negative value under `>>`.
- An integer literal takes the type where one is expected and must fit
  (E0201); unary minus is allowed (`let x: Int8 = -128`).
- They never mix with `Int` or with each other (E0201). Conversions wrap:
  `n.to_int8()`, `to_int16()`, `to_int32()` on `Int` and on every fixed-size
  type, and `x.to_int()` (exact for these); the `UInt` types gain the signed
  conversions and the signed types `to_uint8()` to `to_uint64()`.
- Methods: those of the `UInt` types (`to_str`, `to_float`, `min`, `max`,
  `rotate_left`, `rotate_right`) plus `abs()` (wrapping, as `Int`'s).
- Ordered, map keys, printed in decimal, in `match` and C `switch`es.
- json, yaml and sql convert them (and the `UInt` types, which they refuse
  today) as numbers, refusing on decode a number out of range.

### `Int64`

`Int` is already 64-bit and wraps, so an `Int64` that never mixes with it
would differ from it only in needing conversions. Proposed: `Int64` is a
built-in alias of `Int` (one type, two names), so it reads naturally beside
`UInt64` and in foreign blocks, and costs nothing.

### Foreign blocks

`Int32` already appears in foreign declarations, meaning C's `int32_t`
crossing as an `Int` with a range check. Two names for two things would
confuse, so proposed:

- In a foreign block `Int32` is the new type: an `Int32` parameter takes an
  `Int32`, an `Int32` result is one, a C struct's `Int32` field is one. The
  range-check panic goes away. Breaking: callers write `n.to_int32()` and
  `r.to_int()` (about 27 declarations in the standard library and their
  callers, changed in the same PR; other code gets E0201 with a fix).
- `Int8`, `Int16`, `UInt8` to `UInt64` cross too (`int8_t` ... `uint64_t`),
  in parameters, results, `Out`, `mut` parameters and struct fields.

## Cost

`TUInt of int` becomes one fixed-size integer type with a signedness flag
in both compilers (`TFixed of bool * int`), so most of the work is
mechanical: the checker's literals and operators, the interpreters'
wrapping, `cgen`'s `intN_t` casts and signed shifts, runtime show and hash
macros, derive's leaves. FFI in both compilers and the interpreter's call
stub. SPEC sections 3, 5 (operators table, which also omits the `UInt`
types today), 9 (foreign types), 11, 19 (json, yaml, sql).

## Open questions

1. `Int64` as an alias of `Int` (proposed), a separate wrapping type like
   the others, or left out.
2. Foreign `Int32` becoming the real type, breaking the standard library's
   declarations (proposed), or keeping today's meaning inside foreign blocks.
3. json, yaml and sql converting the fixed-size types (proposed: yes, in
   this change).
