# Results, 2026-12-25: eight languages

Machine: a 4-core x86-64 cloud VM (Intel Xeon, 2.1 GHz), Linux 6.18.

Limen 0.9.21 (with clang 18.1.3 and gcc 13.3.0), Rust 1.101.0 with the crates in
Cargo.lock, Go 1.27.5, Blood 0.0.23, .NET 11.0.1, PHP 8.6.1, Ruby 4.1.0 with puma
8.2.1 and rack 3.2.9, Python 3.15.3 with uvicorn 0.58.0, uvloop 0.24.0 and
httptools 0.9.0, nginx 1.24.0 and wrk 4.1.0. PHP and Ruby were built from their
release tags: PHP with `--disable-all --enable-fpm --enable-opcache`, Ruby with
`--enable-yjit --enable-zjit`. Python is the optimised x86-64 build of
python-build-standalone 20261215, which `uv` installs. The .NET programs were
compiled with SDK 10.0.116 against 11.0.1's reference assemblies and run on
11.0.1, because the 11 SDK couldn't be downloaded on this machine.

## Web servers

`python3 bench/languages/run.py web 9 3`, on 2026-12-26: the median of 9 rounds of
3 s, with one core for the server, three for wrk and 64 connections. p99 is in ms
and memory in MB. The last two columns are how many cores each side used on
`GET /json`.

| | GET /json, req/s | lowest to highest | p99 | GET /, req/s | p99 | memory | server cores | wrk cores |
|---|---|---|---|---|---|---|---|---|
| limen-raw | 120,585 | 118,446 to 132,031 | 0.73 | 124,786 | 0.72 | 2 | 1.00 | 0.99 |
| limen | 113,884 | 105,987 to 118,859 | 0.83 | 115,792 | 0.79 | 2 | 1.00 | 0.87 |
| blood | 111,551 | 102,512 to 120,083 | 0.93 | 113,741 | 0.93 | 2 | 1.00 | 0.93 |
| rust | 87,130 | 77,077 to 94,782 | 1.07 | 90,359 | 1.07 | 3 | 1.00 | 0.76 |
| go | 49,980 | 44,051 to 67,491 | 2.90 | 57,860 | 2.58 | 13 | 1.00 | 0.54 |
| dotnet | 26,283 | 23,110 to 28,078 | 4.75 | 26,109 | 4.63 | 195 | 1.00 | 0.36 |
| ruby | 24,193 | 21,330 to 27,172 | 5.22 | 25,530 | 4.90 | 55 | 1.00 | 0.31 |
| python | 24,149 | 22,912 to 26,612 | 4.64 | 28,941 | 4.17 | 28 | 1.00 | 0.35 |
| php | 14,835 | 14,049 to 18,235 | 5.42 | 14,763 | 5.31 | 23 | 1.00 | 0.25 |

Every server filled its core, and wrk used a third of its three or less, so the
servers were the limit. `limen-raw` had more requests per second than `blood` in
all 9 rounds of `GET /json` and in 8 of 9 of `GET /`.

The .NET server was compiled as `net10.0` and ran on 11.0.1.

### Two cores for each side

The run that the post uses, from 2026-12-25: the median of 9 rounds of 4 s, with
two cores for the server and two for wrk.

| | GET /json, req/s | lowest to highest | p99 | GET /, req/s | p99 | memory |
|---|---|---|---|---|---|---|
| blood | 368,893 | 285,874 to 400,463 | 0.26 | 381,845 | 0.21 | 2 |
| limen-raw | 362,185 | 299,134 to 388,612 | 0.21 | 366,081 | 0.21 | 2 |
| limen | 319,088 | 236,730 to 353,619 | 0.33 | 357,800 | 0.25 | 2 |
| rust | 170,204 | 161,525 to 179,938 | 0.62 | 178,977 | 0.60 | 3 |
| dotnet | 106,996 | 99,745 to 121,216 | 4.06 | 113,705 | 4.27 | 80 |
| go | 103,432 | 93,015 to 108,708 | 3.02 | 111,633 | 3.06 | 14 |
| python | 52,946 | 49,731 to 56,124 | 2.13 | 68,122 | 1.72 | 66 |
| ruby | 47,738 | 42,300 to 48,731 | 3.49 | 48,513 | 4.56 | 83 |
| php | 31,170 | 30,230 to 31,757 | 2.88 | 31,323 | 2.77 | 23 |

wrk had its two cores full with the fast ones, so this table can't rank them. In
the same setup a C server that parses nothing and always sends the same answer gets
245,000 requests per second with 1.3 of its two cores busy, when `limen-raw` and
`blood` both get 322,000. wrk seems to need less time for answers that
arrive in groups, and a server with time to spare sends them one by one.

## Programs

`python3 bench/languages/run.py programs 7`: seconds, the median of 7 runs, or 3
for PHP, Ruby and Python.

| | limen (clang) | limen (gcc) | rust | go | blood | dotnet | php | ruby | python | python (jit) | same answer |
|---|---|---|---|---|---|---|---|---|---|---|---|
| json | 0.18 | 0.17 | 0.30 | 0.58 | 0.16 | 0.90 | 0.29 | 0.23 | 0.42 | 0.44 | yes |
| sieve | 0.10 | 0.11 | 0.12 | 0.18 | 0.11 | 0.22 | 0.86 | 2.47 | 2.58 | 1.85 | yes |
| nbody | 0.08 | 0.24 | 0.09 | 0.16 | 0.07 | 0.28 | 2.21 | 2.84 | 6.70 | 4.96 | yes |
| fib | 0.29 | 0.18 | 0.28 | 0.49 | 0.39 | 0.44 | 1.62 | 1.13 | 7.82 | 6.66 | yes |

Go's `json` is with `encoding/json/v2`. With `encoding/json` it takes 0.97.

# Results, 2026-12-24: five languages

Machine: a 4-core x86-64 cloud VM (Intel Xeon, 2.1 GHz), Linux 6.18.

Limen 0.9.17 (with clang 18.1.3 and gcc 13.3.0), Rust 1.100.1 with axum 0.8.9,
tokio 1.54.2 and serde_json 1.0.157, Go 1.27.5, PHP 8.6.1 and Ruby 4.0.10 with
puma 8.2.1, both with their JIT on, nginx 1.24.0 and wrk 4.2.0. PHP and Ruby
were built from their release tags: PHP with `--disable-all --enable-fpm
--enable-opcache`, Ruby with `--enable-yjit`.

### Web servers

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

### Programs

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
