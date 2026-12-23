# Results, 2026-12-18

Machine: a 4-core x86-64 cloud VM (Intel Xeon, 2.1 GHz), Linux 6.18, gcc
13.3 as `cc`, clang 18.1, Go 1.24.7, Rust 1.97.0, tcc from its mob branch.
The Limen compiler is the OCaml one (`_build/default/bin/main.exe`) from
this branch. The installed `limen` is the compiler written in Limen,
whose front end is slower (about 9 s checking declarations on gen200),
so these numbers flatter Limen's front end. Build times are the median
of 3 runs. Read README.md's caveats before quoting any of this.

## Build time

Times are in seconds, for cold / clean / no-op / incremental (a
one-number change in one function). "Front end" is `limen build
--emit-c`, and the rest of a Limen build is the C compiler.

**gen200**: 200 modules, about 73,000 lines in each language.

| | cold | clean | no-op | incr | front end |
|---|---|---|---|---|---|
| Limen debug (`--dev`) | 10.6 | 10.4 | 2.5 | 3.1 | 1.3 |
| Limen release | 23.3 | 22.6 | 0.2 | 3.4 | 1.0 |
| Go debug (`-N -l`) | 4.4 | 1.9 | 0.1 | 0.3 | |
| Go release | 6.0 | 2.1 | 0.1 | 0.3 | |
| Rust debug | 6.6 | 6.8 | 0.05 | 1.2 | |
| Rust release | 12.1 | 12.0 | 0.06 | 12.3 | |

**gen50**: 50 modules, about 18,000 lines.

| | cold | clean | no-op | incr | front end |
|---|---|---|---|---|---|
| Limen debug | 2.5 | 2.3 | 0.6 | 1.1 | 0.3 |
| Limen release | 6.9 | 5.6 | 0.06 | 2.1 | 0.2 |
| Go debug | 3.3 | 0.6 | 0.06 | 0.2 | |
| Go release | 4.4 | 0.7 | 0.05 | 0.2 | |
| Rust debug | 2.0 | 2.0 | 0.05 | 0.4 | |
| Rust release | 3.4 | 3.4 | 0.05 | 3.4 | |

**http**: the server, using Limen's http and json modules, Go's net/http,
and axum with tokio and serde for Rust.

| | cold | clean | no-op | incr |
|---|---|---|---|---|
| Limen debug | 1.1 | 0.5 | 0.12 | 0.4 |
| Limen release | 4.5 | 1.6 | 0.03 | 1.0 |
| Go debug | 7.6 | 0.4 | 0.08 | 0.4 |
| Go release | 9.5 | 0.4 | 0.09 | 0.4 |
| Rust debug | 12.1 | 1.4 | 0.08 | 0.5 |
| Rust release | 15.0 | 1.8 | 0.08 | 2.0 |

**json**: Limen debug 1.0 / 0.37 / 0.09 / 0.36, Limen release 4.5 / 1.7 /
0.01 / 1.7, Go 3.1 to 4.1 cold and 0.17 otherwise, Rust debug 2.7 / 0.25 /
0.05 / 0.16.

What this shows:

- Limen's front end is a small share of the time: 0.03 s for the small
  programs and 1.0 to 1.3 s for 73,000 lines. Everything else is the C
  compiler.
- Small programs: Limen builds faster than Go or Rust from cold, because
  it compiles only the parts of its standard library a program uses.
  Once Go's standard library is cached, Go is 2 to 3x faster on a clean
  build. Limen compiles `json` and `http` into every program that uses
  them, while Go keeps its compiled packages.
- Large programs: Go is about 5x faster than Limen's debug build on a
  clean build, and 10x faster on an incremental one (0.3 s against 3.1
  s). Rust's debug builds sit between them. A release build costs Limen
  about twice its debug build, which is the price of -O3.
- No-op: Limen's release builds skip the work through the build stamp
  (0.2 s). Its debug builds don't, and run the front end again (2.5 s on
  gen200).

### Before the static-inline fix

The first run found Limen's debug builds slower than its release builds
on large programs. On gen200 a clean debug build took 92 s and an
incremental one 10 s. On gen50 they were 8.3 s and 2.7 s. In a split
build, every piece includes a header with each list and map type's
functions, which were plain `static`. gcc at -O0 compiles every static
function, used or not, so every piece compiled all of them again. One
piece came to 1.7 MB of code, against 0.15 MB with the fix. clang skips
unused functions even at -O0, which is why macOS never showed this. The
fix makes them `static inline`, which gcc drops when unused. Release
builds are unchanged, and binaries grow by about 1%.

## Where Limen's build time goes, and cheap wins

Times in seconds. Each case is a clean build from a cache that already
holds the runtime's object (`cheapwins.py`).

| | json | http | gen200 | selfhost |
|---|---|---|---|---|
| lines of C | 16,467 | 21,999 | 442,358 | 790,110 |
| front end (`--emit-c`) | 0.03 | 0.05 | 1.0 | 2.1 |
| release (gcc -O3, split) | 1.70 | 1.62 | 21.1 | 81.9 |
| dev (gcc -O0 -g, split) | 0.37 | 0.51 | 10.7 | 25.6 |
| dev with clang | 0.39 | 0.47 | 6.4 | 16.4 |
| dev with tcc | 0.12 | 0.20 | 3.6 | 6.1 |
| dev, gcc at -Og instead | 0.53 | 0.74 | 12.6 | 33.7 |
| dev, gcc at -O1 instead | 0.77 | 0.93 | 15.3 | 52.0 |
| dev on 1 core | 0.68 | 1.25 | 32.7 | 87.4 |
| dev, no cache at all | 0.84 | 0.93 | 11.2 | 26.5 |
| one file, gcc -O0 | 1.08 | 1.42 | 14.4 | |
| one file, gcc -O3 | 2.42 | 4.35 | 57.1 | |

(selfhost is `selfhost/limen.lmn`, the compiler written in Limen.)

What each change would give:

- **-O0 for dev builds** is right, now that the fix is in. -Og and -O1
  are slower to compile than -O0. Before the fix, -Og was 7x faster than
  -O0 on gen200, because it drops unused functions.
- **Splitting into pieces and compiling them in parallel** is worth
  about 3x on 4 cores (32.7 s on one core against 10.7 s). The pieces
  cost some time of their own: one file at -O0 takes 14.4 s of CPU,
  against 32.7 s for all the pieces on one core, because each piece
  compiles the shared header again.
- **clang** compiles Limen's dev C about 1.6x faster than gcc. Preferring
  it where it's installed would be a cheap change.
- **tcc** compiles about 3 to 4x faster than gcc -O0 (selfhost: 6.1 s
  against 25.6 s). It needs `tcc/tcc-cc`, a shim for `__atomic_*_n`,
  `__builtin_sub_overflow` and `max_align_t`, and a tcc built from the
  mob branch (Ubuntu's 0.9.27 lacks atomics). Most examples run the
  same, but `http_demo` hangs at exit, and `tour` crashes where gcc's
  build exits with status 3. Panics unwind through tcc's frames, and that
  isn't reliable yet. Its programs run about 1.5x slower than gcc -O0's
  (json: 5.2 s against 3.5 s, with release at 1.2 s).
- **Per-module C caching** is already in: pieces are cut by module and
  cached by their text. With it, an incremental gen200 debug build takes
  3.1 s: 1.3 s of front end and about 1.8 s compiling the changed piece
  and linking. Without the cache it would be 11.2 s.
- **The standard library**: a clean build of a small program is mostly
  compiling `json` and `http` again. Caching their pieces across programs
  would take json and http from about 0.4 to 0.5 s to near the front end
  time.

## Run time

Each program built with its release settings.

**json**: 100 rounds of parsing and writing out a 243 KB document. Best
of 5 runs.

| | seconds | peak MB | binary MB |
|---|---|---|---|
| Limen | 1.16 | 12.6 | 0.37 |
| Go | 0.85 | 9.6 | 2.76 |
| Rust (serde_json) | 0.37 | 6.4 | 0.57 |

The first version parsed one document 100 times, and Limen ran it in
0.04 s, because its CSE pass hoisted the pure `json.parse` out of the
loop. The benchmark alternates between two documents now.

**http**, measured again on 2026-12-23 after the server's rewrite: wrk with
2 threads and 64 connections. The server is on 2 cores and 2 threads, and
wrk is on the other 2. Each number is the median of 5 rounds of 3 s, the
servers taking turns, since this VM's speed changes from minute to minute.
Limen builds with clang here.

| | GET / req/s | p99 | GET /json req/s | p99 | peak MB | binary MB |
|---|---|---|---|---|---|---|
| Limen, `serve_raw` | 363,526 | 0.22 ms | 352,911 | 0.32 ms | 3.4 | 0.39 |
| Limen, `serve_forever` | 302,548 | 0.41 ms | 262,944 | 0.51 ms | 3.8 | 0.39 |
| Limen 0.9.9, `serve_forever` | 97,496 | 1.09 ms | 86,020 | 1.23 ms | | 0.50 |
| Go net/http | 111,604 | 2.90 ms | 100,777 | 3.19 ms | 14.9 | 9.82 |
| Rust axum | 172,726 | 0.64 ms | 153,493 | 0.73 ms | 4.8 | 1.83 |

`GET /` with more connections, and with the headers a browser sends
(5 rounds of 2 s):

| req/s | 256 connections | 1,000 connections | 64, browser's headers |
|---|---|---|---|
| Limen, `serve_raw` | 333,959 | 289,587 | 321,160 |
| Limen, `serve_forever` | 297,932 | 246,622 | 172,925 |
| Rust axum | 168,527 | 187,365 | 134,721 |

Limen's http closes a keep-alive connection after 1,000 requests
(`max_requests`), and wrk reconnects.

**compute** (`bench/compare.py`, best of 5, seconds):

| | C | Rust | Go | Limen |
|---|---|---|---|---|
| fib | 0.140 | 0.282 | 0.430 | 0.141 |
| sieve | 0.744 | 0.835 | 1.549 | 0.781 |
| nbody | 0.670 | 0.493 | 1.101 | 1.869 |
| pipeline | 0.079 | 0.163 | 0.999 | 0.092 |
| mandel (threads) | 1.956 | 2.007 | 1.998 | 1.973 |
| collatz (threads) | 0.301 | 0.240 | 0.360 | 0.309 |
| lines | 0.079 | 0.442 | 0.580 | 0.074 |

nbody is the outlier. Limen with gcc takes 1.8 s, and with clang 0.54 s,
which is faster than the C version under gcc. gcc's output for Limen's
nbody needs a look. The other benchmarks run level with C.

## In short

- At run time Limen is level with C and ahead of Go on compute, ahead
  of Go and axum on HTTP, and behind both on JSON as measured here.
- Builds are where Limen is behind. The front end isn't the problem.
  The C compiler is, along with compiling the standard library again for
  every program. The debug backend in ROADMAP.md ("Faster builds") is
  the long-term answer. Caching the standard library, preferring clang,
  and smaller dev C come first.
