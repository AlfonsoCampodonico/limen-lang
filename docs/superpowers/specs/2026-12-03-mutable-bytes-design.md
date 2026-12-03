# Byte buffers that change in place: design note

Status: Accepted (2026-12-03), with every open question settled as proposed. ROADMAP.md had this after 1.0; it moves before it.

## Intent

`Bytes` cannot change (`b[i] = x` is E0209), so every module that builds
binary data goes through a `List[Int]` (8 bytes per byte) and `bytes(...)`
(another copy), or `+` (copies both sides):

- `compress` inflates into a `List[Int]`, copying back-references one item
  at a time and the 32 KB window every 96 KB.
- `websocket` rebuilds its receive buffer on every read
  (`buf.slice(at, n) + more.to_bytes()`) and joins fragments with a fold of
  `+`, quadratic in their number.
- `hex`, `base64`, `uuid`, `hash`, `postgres`, `redis` push into `List[Int]`.

Limen stays reference-counted, with values and no pointers: a list is a value
that a `let mut` variable changes in place, copied only when shared. Bytes
should be the same.

## Proposed: `Bytes` changes in place, as `List` does

No new type. A `Bytes` in a `mut` place can be changed:

```
let mut b = bytes([])
b.push(0x16)                 // one byte, an Int 0..255 (panics outside)
b.push_all(header)           // another Bytes
b[0] = 0x17                  // E0209 no more; panics out of range or outside 0..255
b.put_u32_be(4, len)         // fixed-size writes, big and little endian
b.truncate(n)
let n = b.u32_be(4)          // and reads
```

- Value semantics, as for lists (SPEC.md section 8): `let c = b` then
  `b.push(1)` leaves `c` as it was. Natively a write checks that the buffer is
  held once and copies it if not; a literal or a `Str`'s bytes are copied on
  the first write. Held once, `push` grows in place with doubling, so building
  is amortised O(1) per byte.
- `to_str()` and `s.to_bytes()` still cost one reference when the other side
  is never written; a write after `to_str()` copies.
- The new methods: `push(n)`, `push_all(b)`, `truncate(n)`, `clear()`,
  `reserve(n)`, `bytes_of(n, len)` (a function: `len` copies of `n`), and
  reads and writes of fixed-size integers at an offset, `u16_be`, `u32_le`,
  ... `put_u64_le`, taking and giving the `UInt` and signed types of the
  fourth change (so `put_u32_be(at, x: UInt32)`). Each panics out of range.
- `mut` parameters work as for any value: `fn fill(mut b: Bytes)`.
- In a foreign block, `mut b: Bytes` crosses as `void *` that C may write
  (its length fixed for the call): `read(fd, mut buf, buf.len())` after
  `buf = bytes_of(0, 4096)`. A foreign `Bytes` parameter without `mut` stays
  `const void *`.
- The standard library modules above are rewritten to build `Bytes`
  directly.

### Considered

- **A separate `Buf` type** with `to_bytes()`: a second type for the same
  bytes, conversions at every boundary, and `Bytes` still immutable for no
  reason the rest of the language keeps (lists, maps and strings in a
  `let mut` all change).
- **`List[UInt8]`**: natively already packed and copy-on-write, but has none
  of `Bytes`' methods, is not what capabilities and `foreign` take, and
  every byte would need `.to_uint8()`.

## Cost

- Runtime: `Bytes` natively gets a capacity, so it no longer shares `Str`'s
  exact layout; `to_str()`/`to_bytes()` keep sharing when held once (the
  header layout stays compatible, with `cap` after `data`). Unique checks
  and growth as for lists.
- Checker: `Bytes` index assignment and the new methods; `push`, `push_all`,
  `truncate`, `clear`, `reserve` and `put_*` change their receiver (E0205 on a
  non-`mut` place), as `push` does.
- Both interpreters (OCaml `VBytes` becomes a buffer like `VBuf`), lowering
  (`Mutate` on `Bytes`), Own/Hoist (unique checks), both `cgen`s.
- SPEC sections 3, 8, 9 (foreign), 11; ROADMAP; the std modules.

## Open questions

1. `Bytes` itself changing in place (proposed) or a separate buffer type.
2. The fixed-size reads and writes in this change, or later (proposed: now,
   they are what framing code needs most).
