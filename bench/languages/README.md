# Limen, Rust, Go, PHP and Ruby

The programs behind [How fast and how safe is
Limen?](https://alfonsocampodonico.com/posts/how-fast-and-how-safe-is-limen),
which do the same work in five languages. [RESULTS.md](RESULTS.md) has the last
run's numbers.

| | What it does | Where the programs are |
|---|---|---|
| web | `GET /json` with a small object and `GET /` with text | `http/` for PHP and Ruby; [`../suite/http`](../suite/http) for Limen (`http.serve_forever`, and `http.serve_raw` in `raw/`), Rust (axum) and Go (`net/http`) |
| json | reads a list of 2,000 records and writes it back, 100 times | here for PHP and Ruby; [`../suite/json`](../suite/json) for the rest |
| sieve | counts the primes up to 20 million | here |
| nbody | moves five planets two million steps | here |
| fib | the recursive `fib(40)` | here for PHP and Ruby; [`..`](..) for the rest |

`sieve` and `nbody` are the ones in `bench/` with less work to do, so that PHP
and Ruby finish in a few seconds. Limen's `nbody` is the one with an
`Array[Body, 5]`.

## Running it

It needs Linux with 4 cores or more, `limen`, clang, gcc, Rust, Go, PHP with
php-fpm, Ruby with YJIT, the `puma` and `rack` gems, nginx, `taskset` and
[wrk](https://github.com/wg/wrk).

```
python3 bench/languages/run.py              # everything, about 10 minutes
python3 bench/languages/run.py programs 7   # the four programs, 7 runs (3 for PHP and Ruby)
python3 bench/languages/run.py web 9 4      # the servers, 9 rounds of 4 seconds
```

If a tool isn't in PATH, or you want another version, set `LIMEN`, `PHP`,
`PHP_FPM`, `RUBY`, `PUMA`, `NGINX` or `WRK`:

```
LIMEN=~/limen/bin/limen PHP_FPM=/usr/sbin/php-fpm8.4 python3 bench/languages/run.py web
```

These are the commands `run.py` uses:

| | Build | Run |
|---|---|---|
| Limen | `CC=clang limen build X.lmn`, and again with `CC=gcc` for the programs | the web servers with `LIMEN_THREADS=2` |
| Rust | `rustc --edition 2021 -C opt-level=3 X.rs`, or `cargo build --release --locked` | the web server with `TOKIO_WORKER_THREADS=2` |
| Go | `go build` | the web server with `GOMAXPROCS=2` |
| PHP | | `php -d opcache.enable_cli=1 -d opcache.jit=tracing -d opcache.jit_buffer_size=128M X.php`; php-fpm with 8 processes behind nginx with 2 |
| Ruby | | `ruby --yjit X.rb`; `puma -w 2 -t 5:5` with `RUBYOPT=--yjit` |

Every server runs under `taskset -c 0,1`, and the load comes from `taskset -c
2,3 wrk -t2 -c64 -d4s --latency`. They take turns, a different one starts each
round, and each one answers for 2 seconds before anything counts. `run.py`
stops if a server's answer isn't the same as the others'.

## What to keep in mind

- wrk sends the next request as soon as it has an answer, so the servers are
  always full, and p99 is the latency of a full server. It isn't what you'd
  see at a fixed rate of requests.
- It's two cores on one machine, over loopback. It says nothing about how a
  server does with 64 cores, or with a real network.
- The programs are small, and `json` measures the library more than the
  language.
