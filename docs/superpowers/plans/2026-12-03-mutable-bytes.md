# Byte buffers that change in place: implementation plan

**Goal:** `Bytes` in a `mut` place changes in place with value semantics
(copy when shared), with `push`, `push_all`, `truncate`, `clear`, `reserve`,
index assignment, `bytes_of`, fixed-size integer reads and writes, and
`mut b: Bytes` reaching C as a writable `void *`.

**Spec:** `docs/superpowers/specs/2026-12-03-mutable-bytes-design.md`.
Builds on the signed integer types (`2026-12-03-signed-ints.md`).

## Global constraints

As in `2026-12-03-mut-everywhere.md`: every change in `src/` and
`selfhost/`, both backends, identical messages and C; `dune test --root .`,
`DUNE_ROOT=$PWD sh selfhost/check.sh`, `selfhost/bootstrap.sh`,
`sh grammar/check-suite.sh`, outside Claude's sandbox; no attribution.
Nothing that builds today breaks: `Bytes` that is never written behaves and
costs as before.

## Tasks

1. **Runtime.** Native `Bytes` gains a capacity after `data`, keeping the
   header compatible with `Str` so `to_str()`/`to_bytes()` still share when
   held once. A unique-making helper (copy if shared, or if the data is a
   literal or borrowed from a `Str`), growth by doubling. Leak check stays
   at zero.
2. **Checker.** Index assignment on `Bytes` (E0209 no more for it); the
   methods `push(n: Int)`, `push_all(b: Bytes)`, `truncate(n)`, `clear()`,
   `reserve(n)` and `put_{u,i}{8,16,32,64}_{be,le}(at, x)` (8-bit without
   endianness) change their receiver (E0205 on a non-`mut` place, as
   `List.push`); reads `u16_be(at)` ... `i64_le(at)` return the fixed-size
   types (`u64`/`i64` as `UInt64`/`Int`); `bytes_of(n, len)`. Panics: a byte
   outside 0..255, an offset out of range.
3. **Interpreters.** OCaml `VBytes` becomes a growable buffer with
   copy-on-write by sharing count as lists are; selfhost eval the same.
4. **IR and C.** Lowering as `Mutate` on lists; Own/Hoist unique checks;
   both `cgen`s; the runtime functions.
5. **Foreign.** `mut b: Bytes` crosses as `void *` (length fixed for the
   call, made unique first); a plain `Bytes` stays `const void *`. Both
   backends.
6. **Standard library.** Rewrite `compress`, `websocket`, `hex`, `base64`,
   `uuid`, `hash`, `postgres`, `redis` (and anything else building through
   `List[Int]` then `bytes(...)`, or by `+` in a loop) to build `Bytes`
   directly, keeping their tests' outputs.
7. **Tests and docs.** Both backends plus TSan where the runtime changed:
   value semantics (alias then write), growth, every method's edges and
   panics, `mut` parameters, a C function writing into a buffer, a large
   build staying linear; `selfhost/tests` (check, ir, c, eval). SPEC
   sections 3, 8, 9, 11; ROADMAP moves byte buffers to done.
