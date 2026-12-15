# HTTP/3, starting with UDP: design

Status: proposed. The picks below are recommendations until the user
approves them; nothing is built yet.

## Intent

The "HTTP/3, in three steps" item of ROADMAP.md ("After 1.0"), brought
forward: UDP sockets as a capability, QUIC over them, then HTTP/3 and QPACK.
Each step is released on its own and is useful alone. UDP alone gives DNS
queries, statsd metrics and syslog.

## Goals

- A program sends and receives UDP only where a grant says so, in both
  compilers, and the kernel enforces as much of that as it can.
- An HTTP/3 client and server whose handlers are the ones `http2` takes.
- What reads bytes from the network stays in Limen, where it can be fuzzed
  and cannot corrupt memory.

## Non-goals

- Multicast, broadcast, raw sockets and ICMP.
- 0-RTT, client connection migration, WebTransport, QUIC datagrams
  (RFC 9221), server push, gRPC over HTTP/3.
- A `dns` or `syslog` module. The example shows how; a module can follow.

## Anti-goals

- A grant that exists today starts to allow more than it did.
- A `Listen` grant becomes a way to send to any host.
- A second TLS stack, with its own trust store.

## What is there today

- `Net` and `Listen` each hold a list of `HOST[:PORT]` entries. All of it is
  TCP: `SOCK_STREAM` is written into each socket call and lookup in
  `src/runtime/limen_rt.c`.
- The poller (kqueue, epoll) parks a task on a descriptor whatever its kind,
  so UDP needs nothing new there. Deadlines, cancellation, closing under a
  waiting task and `revocable` work on descriptors too.
- The OS sandbox has one network switch: everything when `Net` or `Listen`
  is granted, nothing otherwise. So a program with any `net` grant can
  already send UDP anywhere through C or a child process.

### OpenSSL on each target

A native program links the OpenSSL of the machine it is built on, so that
version decides, not the one the release was built with. Looked up on
2026-12-13:

| Where | OpenSSL | OpenSSL's QUIC |
| --- | --- | --- |
| macOS, Homebrew `openssl@3` (development, the release) | 3.5.10 | client and server |
| Debian 13 (`dev/linux`) | 3.5 | client and server |
| Ubuntu 26.04 | 3.5.5 | client and server |
| Ubuntu 24.04 (Linux CI) | 3.0.13 | none |
| Debian 12 | 3.0 | none |
| Ubuntu 22.04 (builds the `.deb`) | 3.0.2 | none |

3.2 added a QUIC client. 3.5 added the server and `SSL_set_quic_tls_cbs`,
which lets another QUIC implementation use OpenSSL for the TLS handshake
alone. GitHub has `ubuntu-26.04` runners, on x86-64 and arm64.

So OpenSSL's QUIC is usable on macOS and the newest Linux releases, and on
neither the Linux CI nor the oldest systems the `.deb` supports.

## QUIC: approaches

Line counts are estimates. For scale, `http2.lmn` is 2,248 lines.

**A. QUIC in Limen, the TLS handshake in OpenSSL (recommended).** A `quic`
module does packets, acknowledgements, loss recovery, congestion control,
flow control and streams over the UDP sockets of step 1. OpenSSL does what it
does for TCP: the handshake, certificates and ciphers, through
`SSL_set_quic_tls_cbs`.

- Costs the most: about 3,000 to 4,000 lines of Limen and 400 of C, and
  loss recovery becomes ours to get right. It will also be slower per packet
  than C.
- Needs OpenSSL 3.5 at first. Older versions can follow: nginx and HAProxy
  get QUIC handshakes out of OpenSSL 1.1.1 and later by reading the secrets
  from its key-log callback and the messages from its message callback
  (about 650 lines in nginx, without 0-RTT). Both use it as servers. That it
  works for a client is not verified.
- Trust stays in one place: `trusting`, `presenting` and `offering` apply.

**B. OpenSSL's own QUIC.** Limen passes datagrams in and out through memory
BIOs and maps its streams to ours.

- Costs the least: about 800 lines of C and a thin module. Others maintain
  the protocol.
- Needs OpenSSL 3.5 for good. Ubuntu 22.04, 24.04 and Debian 12 never get
  HTTP/3, and there is no way around it.
- The protocol's parsing of hostile input is C in our process, and its
  timers and locks have to be fitted to Limen's tasks.

**C. ngtcp2 (C).** A complete, well-used transport.

- Ubuntu 24.04 and Debian 12 package 0.12.1, Ubuntu 22.04 0.1.0, Debian 13
  1.11 and Ubuntu 26.04 1.16, so it would have to be shipped inside Limen.
- It still needs a TLS library with QUIC support, so it does not help with
  OpenSSL 3.0 unless a second TLS stack comes with it.

**Dropped.** quiche and lsquic are built on BoringSSL, a second TLS stack;
MsQuic brings its own threads and sockets, past Limen's checks. TLS 1.3
written in Limen would work everywhere, but a home-made handshake is the
wrong place to save a dependency.

**Recommendation: A.** With OpenSSL 3.5 alone, A and B reach the same
machines, and B is clearly cheaper. A is worth its cost for two reasons: it
is the only one that can reach the systems the `.deb` supports, and it keeps
the protocol in Limen, as `http2`, `hpack`, `websocket` and `postgres` are.
If HTTP/3 soon matters more than either, B is the right choice. The `quic`
module's interface does not depend on which is under it.

Where OpenSSL is too old, `quic` functions return
`Err(Failed("quic: needs OpenSSL 3.5 or later, and this is 3.0.13"))`, and
nothing else in the program changes.

## UDP as a capability

### The grant

UDP is written as a `/udp` suffix on an entry of the grants that exist:

```
--grant net=1.1.1.1:53/udp            # send to this host and port
--grant net=statsd.internal/udp       # this host, any port
--grant 'net=*/udp'                   # any host and port
--grant listen=0.0.0.0:514/udp        # receive here
```

An entry without the suffix is TCP, `*` included. So no grant that exists
widens, and a host that needs both protocols has two entries. It is the
notation of Docker and `/etc/services`, and `net=1.1.1.1:53/udp` is refused
today ("a port is a decimal number"), so it changes the meaning of nothing.
`only`, `[grants]` in limen.toml, IPv6 brackets and `revocable` take it as
they take the rest: `net.only("1.1.1.1:53/udp")`.

Other shapes considered:

- **A `Udp` capability with its own grant and `Root` field.** A function's
  signature would then say UDP. But `http3.connect` would need a `Net` for
  its trust and a `Udp` for its packets, and a listener would need a third.
- **UDP under the entries as they are.** Shortest to write, but every
  `net=HOST` in use would start to allow UDP.

### The API

```
let dns = root.net.udp("1.1.1.1:53")?                   // UdpConn
dns.send(query)?
let answer = dns.recv_within(root.clock, 2000)?         // Bytes

let l = root.listen.udp("0.0.0.0:514")?                 // UdpListener
let (data, peer) = l.recv()?                            // (Bytes, UdpPeer)
peer.send(reply)?
```

| Capability | Method | Result |
| --- | --- | --- |
| `Net` | `udp(addr)` | `Result[UdpConn, IoError]` |
| `UdpConn` | `send(data)` | `Result[(), IoError]` |
| `UdpConn` | `recv()`, `recv_within(clock, ms)` | `Result[Bytes, IoError]` |
| `Listen` | `udp(addr)` | `Result[UdpListener, IoError]` |
| `UdpListener` | `recv()`, `recv_within(clock, ms)` | `Result[(Bytes, UdpPeer), IoError]` |
| `UdpListener` | `port()` | `Int` |
| `UdpPeer` | `send(data)` | `Result[(), IoError]` |
| `UdpPeer` | `address()` | `Str`, `ip:port` or `[ipv6]:port` |
| `UdpConn`, `UdpListener` | `close()` | `()` |

- **A `UdpConn` speaks to one peer.** The socket is connected, so the kernel
  drops datagrams from anyone else. The name is checked against the grant
  before it is looked up, as in `connect`.
- **A listener can answer and cannot call.** Nothing turns a `Str` into a
  `UdpPeer`: one comes only with a datagram that arrived. So `listen` does
  not become `net`. A source address can be forged, as always in UDP; the
  docs say not to send much to a peer that has not proved itself.
- **`Bytes`, not `Str`,** as `Fs.read_at` and `Rand.bytes` use.
- **One datagram in, one out.** An empty one is valid and does not mean
  closed. One too large is an `Err` and nothing is sent. `recv` takes the
  largest possible, so none is cut short.
- **Waiting** is as for `Conn`: one task at a time receives, the deadline
  leaves the socket usable, and closing or revoking wakes the task. Several
  tasks may send at once, since datagrams do not mix. When the system has no
  room to send (`EAGAIN`, or `ENOBUFS` on macOS) the task waits and retries.
- **Refused:** on a `UdpConn`, an ICMP "port unreachable" is the `Err` of the
  next `send` or `recv`, and the socket stays usable.

### `limen caps`

The new types are capabilities like `Conn`:

```
ask    UdpConn
serve  UdpListener
main   Root
grant net=1.1.1.1:53/udp
grant listen=0.0.0.0:514/udp
```

A function that takes a `Net` shows `Net` whether or not it uses UDP; the
`grant` lines say which protocol its hosts allow. In a dependency's `caps`,
`net` covers `UdpConn`, and `listen` covers `UdpListener` and `UdpPeer`.

### The OS sandbox

Today the kernel allows all networking once `Net` or `Listen` is granted. For
UDP it can do better, by port:

| | macOS | Linux 7.2 or later (Landlock ABI 10) | Older Linux |
| --- | --- | --- | --- |
| No `net` or `listen` grant | no network | no network | no network |
| TCP grants only | no UDP | UDP only to port 53, for name lookups | any UDP |
| `net=HOST:PORT/udp` | UDP to that port, any host | the same, and port 53 | any UDP |
| `net=HOST/udp` | UDP to any port | the same | any UDP |
| `listen=HOST:PORT/udp` | receives on that port only; sends to any port | the same | any UDP |

- **Hosts are never the kernel's to check.** A macOS profile accepts only `*`
  or `localhost` as a host, and Landlock rules hold only a port. Limen's own
  check covers hosts everywhere.
- **A listener's answers go to any port,** since a client's port can be any.
- **Older Linux cannot tell.** seccomp sees that a socket is UDP but not
  where it sends, and refusing UDP sockets would break the C library's name
  lookups. Ubuntu 26.04's 7.0 kernel is in this group. Limen's check still
  holds; what is open is C code and child processes, as today.
- **macOS needs no port 53,** because lookups go through a system service.

Checked with a probe on macOS 27: the kernel enforces these rules by port for
sending and binding, and lookups and TCP work with UDP denied. The Landlock
column is from the kernel's documentation and headers; the Linux kernel at
hand is 7.0, so it has not been run.

**Breaking:** a program with only TCP grants whose C library or child process
uses UDP (`dig`, `curl --http3`) has to add a `/udp` grant on macOS and on
Linux 7.2 or later.

TCP could be limited by port in the same way. That is a separate change.

## Later steps, in outline

Each gets its own plan. What is fixed now is what the UDP step has to leave
room for.

- **Trust.** A `UdpConn` keeps the trust, client certificate and protocols of
  the `Net` it came from, as a `Conn` does for `start_tls`.
- **No background task.** A group's tasks cannot outlive it, so the client
  uses `http2`'s scheme: the task waiting for a response reads for all and
  serves the timers, waiting in `recv_within` until the next is due. A
  connection nobody waits on goes idle and times out.
- **Signatures.** QUIC needs time and randomness, so it is
  `http3.connect(net, clock, rand, "host:443")`, with the grant
  `net=host:443/udp`.
- **The server** has one task that receives and hands each datagram to its
  connection's task by connection ID.
- **Fragmentation.** QUIC must not be fragmented (RFC 9000, section 14), so
  the QUIC step adds a way to set "don't fragment" on these sockets.
- **QPACK** starts with the static table and literals, which RFC 9204 allows,
  and shares HPACK's Huffman code. `http3` takes `http2`'s `Request` and
  `Response`, and an `Alt-Svc` header tells browsers it is there.

## Pull requests

1. **UDP sockets.** The grant suffix, the three types, the sandbox rules, an
   example (`examples/dns_lookup.lmn`), SPEC.md and ROADMAP.md.
2. **QUIC's cryptography.** Packet protection and the handshake through
   `SSL_set_quic_tls_cbs`, checked against RFC 9001's vectors. Adds
   `ubuntu-26.04` to the CI matrix, since 24.04 cannot run it.
3. **QUIC packets and frames.** Encoding and decoding, pure, with a fuzzer.
4. **The `quic` module.** Client and server connections, streams, flow
   control, loss recovery and congestion control.
5. **The `qpack` module.** Pure. It depends on none of the others.
6. **The `http3` module.** Client, server and `Alt-Svc`, run against curl and
   nginx.
7. **OpenSSL 1.1.1 to 3.4.** The key-log method. It starts with a throwaway
   test of the client side; if that fails, servers only, or 3.5 stays the
   minimum.

## The UDP step in detail

**Where it changes, in both compilers.** The types and methods (`types.ml`,
`check.ml`, `lower.ml`, `cgen.ml`; `builtins.lmn`, `checker.lmn`,
`lower.lmn`, `cgen.lmn`), the lists of built-in types (`modules.ml`,
`doc.ml`; `loader.lmn`, `derive.lmn`, `doc.lmn`), the grants (`caps.ml`,
`package.ml`, `registry.ml`; `package.lmn`, `caps.lmn`, `registry.lmn`) and
the error texts that list the types. The runtime and the sandbox are shared
C. The WebAssembly build refuses the new operations as it refuses `connect`.

**The grant parser** exists in OCaml, C and Limen. Each splits `/udp` off
first and parses the rest as now. Any other suffix is refused before the
program runs, like a bad port.

**The sandbox** takes, in place of one flag, the UDP ports that may be sent
to and bound, each with an "any" case.

**Tests.** On loopback: both directions over IPv4 and IPv6, empty and largest
datagrams, one too large, deadlines, cancellation, close and revoke under a
waiting task, two receivers, and a refused port. For grants: UDP refused
under a TCP entry and the reverse, under `*` too, and narrowing with `only`.
For the sandbox: C code through `foreign` sending to a port that is not
granted is refused on macOS, and on Linux where the kernel has ABI 10 (the
test says so when it skips). The parsers are compared on the same entries.

**Left to the builder:** the wording of errors beyond the ones above, and
how a datagram's peer is stored in the runtime.
