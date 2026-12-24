# Results, 2026-12-24

Machine: a 4-core x86-64 cloud VM (Intel Xeon, 2.1 GHz), Linux 6.18.

Limen 0.9.17 (with clang 18.1.3 and gcc 13.3.0), Rust 1.100.1 with axum 0.8.9,
tokio 1.54.2 and serde_json 1.0.157, Go 1.27.5, PHP 8.6.1 and Ruby 4.0.10 with
puma 8.2.1, both with their JIT on, nginx 1.24.0 and wrk 4.2.0. PHP and Ruby
were built from their release tags: PHP with `--disable-all --enable-fpm
--enable-opcache`, Ruby with `--enable-yjit`.

## Web servers

`python3 bench/languages/run.py web 9 4`: the median of 9 rounds of 4 s, on two
cores, with 64 connections. p99 is in ms and memory in MB.

| | GET /json, req/s | lowest to highest | p99 | GET /, req/s | p99 | memory |
|---|---|---|---|---|---|---|
| limen-raw | 364,791 | 349,881 to 401,168 | 0.28 | 335,267 | 0.24 | 5 |
| limen | 296,266 | 257,594 to 313,530 | 0.43 | 339,649 | 0.33 | 6 |
| rust | 181,978 | 157,613 to 197,663 | 0.60 | 189,318 | 0.60 | 3 |
| go | 106,987 | 99,430 to 114,785 | 2.97 | 113,750 | 3.15 | 14 |
| php | 29,894 | 27,657 to 33,386 | 3.17 | 32,067 | 3.01 | 23 |
| ruby | 39,682 | 35,393 to 44,026 | 3.88 | 39,112 | 5.28 | 171 |

Memory is what all the processes of a server use together (PSS), nginx and
php-fpm included.

## Programs

`python3 bench/languages/run.py programs 7`: seconds, the median of 7 runs, or 3
for PHP and Ruby.

| | limen (clang) | limen (gcc) | rust | go | php | ruby | same answer |
|---|---|---|---|---|---|---|---|
| json | 0.15 | 0.17 | 0.30 | 1.25 | 0.29 | 0.29 | yes |
| sieve | 0.10 | 0.10 | 0.09 | 0.16 | 0.86 | 2.54 | yes |
| nbody | 0.09 | 0.26 | 0.09 | 0.18 | 2.60 | 3.71 | yes |
| fib | 0.56 | 0.26 | 0.32 | 0.55 | 1.72 | 1.18 | yes |

The C compiler matters: gcc makes `fib` more than twice as fast as clang does,
and clang makes `nbody` almost three times as fast as gcc does. The post uses
clang for everything except `fib`, which is with gcc.
