# Limen, Rust, Go, Blood, .NET, PHP, Ruby and Python

The same work in eight languages. [RESULTS.md](RESULTS.md) has the last run's
numbers, and under them the ones behind [How fast and how safe is
Limen?](https://alfonsocampodonico.com/posts/how-fast-and-how-safe-is-limen),
which came first and had five languages.

| | What it does | Where the programs are |
|---|---|---|
| web | `GET /json` with a small object and `GET /` with text | `http/` for PHP, Ruby and Python, `blood/http` and `dotnet/web`; [`../suite/http`](../suite/http) for Limen (`http.serve_forever`, and `http.serve_raw` in `raw/`), Rust (axum) and Go (`net/http`) |
| json | reads a list of 2,000 records and writes it back, 100 times | here, `blood/json`, `dotnet/json` and `json-go` (with `encoding/json/v2`); [`../suite/json`](../suite/json) for Limen and Rust |
| sieve | counts the primes up to 20 million | here, `blood/sieve` and `dotnet/sieve` |
| nbody | moves five planets two million steps | here, `blood/nbody` and `dotnet/nbody` |
| fib | the recursive `fib(40)` | here for PHP, Ruby and Python, `blood/fib` and `dotnet/fib`; [`..`](..) for the rest |

`sieve` and `nbody` are the ones in `bench/` with less work to do, so that PHP,
Ruby and Python finish in a few seconds. Limen's `nbody` is the one with an
`Array[Body, 5]`.

## Running it

It needs Linux with 4 cores or more, `limen`, clang, gcc, Rust, Go, PHP with
php-fpm, Ruby with YJIT, the `puma` and `rack` gems, Python with its JIT and
`uvicorn`, `uvloop` and `httptools`, the .NET 11 SDK, Blood, nginx, `taskset` and
[wrk](https://github.com/wg/wrk).

```
python3 bench/languages/run.py              # everything, about 20 minutes
python3 bench/languages/run.py programs 7   # the four programs, 7 runs (3 for PHP, Ruby and Python)
python3 bench/languages/run.py web 9 4      # the servers, 9 rounds of 4 seconds
```

If a tool isn't in PATH, or you want another version, set `LIMEN`, `BLOOD`,
`DOTNET`, `PHP`, `PHP_FPM`, `RUBY`, `PUMA`, `PYTHON`, `UVICORN`, `NGINX` or `WRK`:

```
LIMEN=~/limen/bin/limen PHP_FPM=/usr/sbin/php-fpm8.4 python3 bench/languages/run.py web
```

These are the commands `run.py` uses:

| | Build | Run |
|---|---|---|
| Limen | `CC=clang limen build X.lmn`, and again with `CC=gcc` for the programs | the web servers with `LIMEN_THREADS=1` |
| Rust | `rustc --edition 2021 -C opt-level=3 X.rs`, or `cargo build --release --locked` | the web server with `TOKIO_WORKER_THREADS=1` |
| Go | `go build` | the web server with `GOMAXPROCS=1` |
| Blood | `blood build --release` | the web server is one process, which answers on one thread |
| .NET | `dotnet publish -c Release -r linux-x64 --self-contained` | Kestrel with a minimal API |
| PHP | | `php -d opcache.enable_cli=1 -d opcache.jit=tracing -d opcache.jit_buffer_size=128M X.php`; php-fpm with 8 processes behind nginx with 1 |
| Ruby | | `ruby --yjit X.rb`; `puma -w 1 -t 5:5` with `RUBYOPT=--yjit` |
| Python | | `python3 X.py` with `PYTHON_JIT=0` and `PYTHON_JIT=1`; `uvicorn --workers 1 --loop uvloop --http httptools` |

Every server runs under `taskset -c 0`, and the load comes from `taskset -c 1-3
wrk -t3 -c64 -d4s --latency`. They take turns, a different one starts each
round, and each one answers for 8 seconds before anything counts, so that a
JIT has settled. `run.py`
stops if a server's answer isn't the same as the others'.

## What to keep in mind

- wrk sends the next request as soon as it has an answer, so the servers are
  always full, and p99 is the latency of a full server. It isn't what you'd
  see at a fixed rate of requests.
- wrk gets three cores and a server one, and `run.py` shows how busy each side
  was. With two for each, wrk is full before the fastest servers are, and the
  numbers say how cheap their answers are for wrk to read.
- It's one core on one machine, over loopback. It says nothing about how a
  server does with 64 cores, or with a real network.
- Every language builds with its usual release build and no flags for this
  machine. Blood's asks for a CPU with AVX2 (`x86-64-v3`), and the rest build for
  any x86-64.
- Limen, Blood, Ruby and Python never let a whole number wrap around, and Rust
  (in a release build), Go and .NET do. PHP turns it into a decimal.
- `fib` counts calls, and compilers that turn the second call into a loop make
  half of them. Limen does since 0.9.21, and so do gcc and LLVM where a sum can
  wrap, as in Rust.
- The programs are small, and `json` measures the library more than the
  language.
