# QUIC's cryptography: design

Status: proposed. Step 2 of `2026-12-13-http3-design.md`, which settled the
approach: packets in Limen, the TLS handshake in OpenSSL 3.5 or later. This
settles what it left open: how Limen code reaches that handshake. Nothing is
built yet.

## Goals

- The TLS handshake of a QUIC client and server, with the trust, client
  certificate and protocols of the `Net` or `Listen` it comes from.
- Packet protection (RFC 9001, section 5), checked against the RFC's vectors.
- No packets, streams or timers: those are steps 3 and 4.

## What a probe showed

A throwaway C program ran both ends in memory on OpenSSL 3.5.10:

- The handshake completes, and both ends get the same secrets.
- A certificate for another name, or one that is not trusted, stops the
  client before it has the application's secrets. The alert to send arrives
  through the callback.
- A client that offers no protocol is let through. QUIC requires one
  (RFC 9001, section 8.1), so the runtime has to refuse it.
- The first client message is about 1,450 bytes, because of its post-quantum
  key. It does not fit one packet, so step 4 must split it from the start.

## How Limen code reaches the handshake

The handshake has state in C, and needs the trust that a `Net` holds.

**A. A new type, `QuicTls` (recommended).** An opaque value like `UdpPeer`,
made only from a socket that was granted:

```
let udp = net.offering(["h3"])?.udp("example.com:443")?
let tls = udp.quic_tls("example.com", params)?         // client

let l = listen.offering(["h3"])?.udp_tls("0.0.0.0:443", cert, key)?
let tls = l.quic_tls(params)?                          // server, one per connection
```

It is freed with its last reference, as a `Conn` is, also when a task is
cancelled. The cost is one more built-in type, in both compilers, that few
programs will name.

**B. Methods on `UdpConn` and `UdpPeer`.** No new type. But a server makes a
`UdpPeer` per datagram and needs one handshake per connection, so the state
would sit on whichever peer came first, and a client whose address changes
would lose it.

**C. A `foreign "limen"` function with a `Handle`,** as `crypto` has. No new
surface. But a `Handle` is a plain number: nothing frees it when a task is
cancelled, a wrong one is a crash, and a `Net`'s trust cannot be passed to a
foreign function.

## The API of A

| On | Method | Result |
| --- | --- | --- |
| `UdpConn` | `quic_tls(host, params)` | `Result[QuicTls, IoError]` |
| `Listen` | `udp_tls(addr, cert, key)` | `Result[UdpListener, IoError]` |
| `UdpListener` | `quic_tls(params)` | `Result[QuicTls, IoError]` |
| `QuicTls` | `receive(level, data)` | `Result[(), IoError]` |
| `QuicTls` | `next()` | `Option[(Int, Int, Bytes)]` |
| `QuicTls` | `protocol()` | `Str` |

- **It does no I/O.** `receive` takes the handshake bytes that arrived, in
  order. `next` gives what to do about them, one at a time, until `None`:
  bytes to send, a secret to read or write with, the peer's transport
  parameters, an alert, or that the handshake is done. The three values are
  which of those, the encryption level and the bytes; the `quic` module gives
  them names. `params` are this end's transport parameters, encoded.
- **The certificate is always checked,** as in `connect_tls`: the chain
  against the `Net`'s trust, and the name against `host`. There is no switch.
- **A protocol is required.** A `Net` or `Listen` that offers none is an
  `Err` at the call, and no protocol in common fails the handshake.
- **The secrets are `Bytes`,** since packets are protected in Limen. They are
  one connection's keys, as secret as `crypto`'s; the docs say not to print
  them.
- **Grants do not change.** `QuicTls` can send nothing itself. In a
  dependency's `caps` it comes with `net` or `listen`. Revoking the `Net` or
  `Listen` stops it.
- **OpenSSL older than 3.5:** `quic_tls` and `udp_tls` return
  `Err(Failed("quic: needs OpenSSL 3.5 or later, and this is 3.0.13"))`.

## Packet protection

A pure module, `quic_packet`, beside `quic` as `hpack` is beside `http2`.
Step 3 adds packets and frames to it.

- Initial secrets, the key, IV and header key of a secret, and the next
  secret for a key update: HKDF in Limen, over `hash.hmac_sha256`.
- Protecting and opening a packet, header included, and the Retry tag.
- The ciphers are C, through the entry point that `crypto` uses: AES-128-GCM,
  ChaCha20-Poly1305, and the two header masks. They work on every OpenSSL
  that Limen supports.
- `crypto` gets no new functions. Choosing nonces by hand is how AES-GCM goes
  wrong, so this stays inside the module that gets them right.

**Two ciphers, not three.** Both ends offer `TLS_AES_128_GCM_SHA256`, which
TLS 1.3 says every implementation must have, and
`TLS_CHACHA20_POLY1305_SHA256`. `TLS_AES_256_GCM_SHA384` is left out, because
it needs SHA-384, which `hash` does not have. A peer set up to accept only
that one cannot connect; adding it later breaks nothing.

## Tests and CI

- RFC 9001's appendix A: the client and server Initial packets, the Retry tag
  and the ChaCha20-Poly1305 packet, in both compilers and on every platform.
- The handshake in memory, client against server: agreed secrets, protocol and
  parameters; a wrong name, an untrusted certificate, no protocol, no common
  protocol, a client certificate, changed and cut-off bytes, a wrong level,
  revoking, and cancelling halfway. ASan and TSan too.
- `ubuntu-26.04` joins the CI matrix. On 24.04 the handshake tests check the
  "needs OpenSSL 3.5" error instead.

## Left to the builder

The numbers `next` uses, and the names inside `quic_packet`.
