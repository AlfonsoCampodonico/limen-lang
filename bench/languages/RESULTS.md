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

The run that the post uses: the median of 9 rounds of 4 s, with Limen 0.9.21, on
a 4-core Intel Xeon VM at 2.1 GHz. p99 is in ms and memory in MB. It was run
separately from everything else on this page.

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

`blood` and `limen-raw` are 2% apart, which is less than either moves from one
round to the next.

### Another run, with fewer rounds

`python3 bench/languages/run.py web 5 4`: the median of 5 rounds of 4 s, on two
cores, with 64 connections. p99 is in ms and memory in MB.

| | GET /json, req/s | lowest to highest | p99 | GET /, req/s | p99 | memory |
|---|---|---|---|---|---|---|
| limen-raw | 358,931 | 321,104 to 366,529 | 0.21 | 357,999 | 0.20 | 2 |
| limen | 307,704 | 304,176 to 314,604 | 0.29 | 324,745 | 0.29 | 2 |
| rust | 155,853 | 150,089 to 163,903 | 0.69 | 166,429 | 0.64 | 3 |
| go | 95,002 | 91,225 to 100,438 | 2.93 | 104,323 | 2.69 | 14 |
| blood | 362,471 | 356,679 to 373,758 | 0.25 | 357,033 | 0.21 | 2 |
| dotnet | 108,138 | 105,486 to 109,494 | 2.73 | 111,864 | 3.28 | 77 |
| php | 28,884 | 28,698 to 31,434 | 2.74 | 29,250 | 2.75 | 23 |
| ruby | 47,701 | 46,543 to 51,881 | 3.41 | 49,978 | 3.94 | 85 |
| python | 57,053 | 51,186 to 60,318 | 1.96 | 73,238 | 1.58 | 68 |

wrk had its two CPUs full with `limen-raw` and `blood`, so the difference between
them says little. Another program ran for a few seconds during the last round;
the medians are the same to within 1.5% without it.

`python3 bench/languages/run.py web 9 4 limen-raw,blood`, with wrk 4.2.0, gives
the same: 359,838 for `limen-raw` and 363,562 for `blood` on `GET /json`.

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
