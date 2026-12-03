# `@field(n)`, protobuf and gRPC: design note

Status: Accepted (2026-12-03), with every open question settled as proposed. `@field(n)` is reserved in the attributes design
(2026-12-02) and in ROADMAP.md's 1.0 section.

## Intent

Kubernetes, etcd, most cloud APIs and many internal services speak gRPC,
whose messages are protobuf. The attributes design kept one slot for it: a
stable number per field. This change adds that attribute, the conversion the
compiler writes from it, and then a gRPC client.

## Where things stand

- Bytes and integers are enough for the wire format: `Bytes` slices and
  `+`, `Int` bit operations and `shift_right_unsigned` (varints, zigzag),
  `UInt32`/`UInt64`. Missing: a `Float`'s bits in public (a trusted module has
  `limen_float_bits`) and any 32-bit float conversion (proto `float`).
- **There is no HTTP/2**, which gRPC needs: `http` is HTTP/1.1 only, no
  HPACK, no frames, and its chunked reader drops trailers (where gRPC puts
  its status). **TLS cannot set ALPN**, so a TLS connection can never
  negotiate `h2`; `limen_tls.h` never calls `SSL_set_alpn_protos`. HTTP/2
  over plain TCP with prior knowledge (h2c) needs nothing new below Limen.

So the change has three parts, in order, each useful alone.

## Part 1: `@field(n)` and the `protobuf` module

```
pub struct Ping {
    @field(1) id: Int,
    @field(2) note: Option[Str],
    @field(3) tags: List[Str],
}

let b: Bytes = protobuf.encode(ping)
let p: Ping = protobuf.decode(b)?
```

- `@field(n)` on a struct field: an integer 1 to 536870911, not 19000 to
  19999 (E0128 otherwise); numbers unique within a struct (E0124, as keys
  are). Attributes take integers for the first time.
- `protobuf.encode[T](x) -> Bytes` and `protobuf.decode[T](b) ->
  Result[T, Str]`, written by the compiler as json's are. A struct used with
  them has `@field` on every field (E0212 naming the first without one).
- The mapping (proto3):

| Limen | proto | wire |
| --- | --- | --- |
| `Int` | `int64` | varint |
| `UInt32`, `UInt64` | `uint32`, `uint64` | varint |
| `Int32` (fourth change) | `int32` | varint |
| `Bool` | `bool` | varint |
| `Float` | `double` | fixed64 |
| `Str` | `string` | length-delimited, UTF-8 checked on decode |
| `Bytes` | `bytes` | length-delimited |
| a struct with `@field`s | message | length-delimited |
| an enum of variants without payloads | enum | varint, the variant's index; `@field(n)` on variants sets the number |
| `List[T]` | `repeated T` | packed for scalars |
| `Map[K, V]`, `K` `Str` or an integer | `map<K, V>` | entries |
| `Option[T]` | `optional T` | present or not |

  `sint`, `fixed32`/`fixed64`, `sfixed` and `float` need either more
  attributes (`@field(3, "sint64")`) or the signed types of the fourth
  change; proposed: leave them until a real `.proto` needs them, and say so
  in SPEC.
- Decoding skips unknown fields, takes the last of a repeated scalar field
  as proto3 says, and gives a plain field its zero value when absent (`0`,
  `""`, `false`, an empty list); `Option` tells absent from zero.
- `oneof` is an enum whose variants carry one value each, field numbers on
  the variants; deferred unless needed.
- No `.proto` compiler: types are written by hand or by a generator in
  Limen later, as `dev/k8s/gen.lmn` does for OpenAPI.

## Part 2: HTTP/2 client

- Runtime and both compilers: `Net.connect_tls` with ALPN, through a
  narrowing like `trusting`: `net.alpn(["h2"])`, and `Conn.protocol() ->
  Str` for what was negotiated (`""` if none).
- A `http2` std module in Limen: frames, SETTINGS, flow control, HPACK
  (static table, Huffman decoding, dynamic table), one reader task routing
  frames to streams over channels, trailers kept. Client only.

## Part 3: gRPC client

- A `grpc` std module on `http2`: `grpc.connect(net, "host:443")`,
  `c.call[Req, Resp](path: "/pkg.Service/Method", req) -> Result[Resp,
  grpc.Status]` for unary calls, encoding with `protobuf`; status and message
  from the trailers; deadlines through `Clock`. Streaming calls after unary.

## Cost

Part 1 is a derive in both compilers plus a module, about the size of
yaml's derive. Parts 2 and 3 are mostly Limen (HPACK and flow control are the
bulk), plus ALPN in the runtime, `src/tls.ml` and both compilers' built-ins.

## Open questions

1. One PR for all three parts, or one per part (proposed: one per part,
   since HTTP/2 is large and useful alone; this branch carries Part 1).
2. The integer encodings beyond the defaults (`sint64`, `fixed64`): an
   attribute argument now, or later (proposed: later).
3. Server side (gRPC services in Limen): out of scope (proposed).
