# Limen, Go and Rust: build time and run time

The same programs written in Limen, Go and Rust, and scripts that build and
run them. The point is to find where Limen's build time goes before
deciding how to make it faster. RESULTS.md has the last run's numbers.

## The programs

| | Limen | Go | Rust |
|---|---|---|---|
| `json/` | `json` module | `encoding/json` into `interface{}` | `serde_json::Value` |
| `http/` | `http.serve_forever`, and `http.serve_raw` in `raw/raw.lmn` | `net/http` | axum on tokio |
| `gen.py` | one module per file | one package per module | one crate, one `mod` per file |

- `json` builds two documents of 2,000 and 2,001 records, then parses one
  and writes it back out 100 times, alternating between them. Without
  the alternation Limen's compiler parses only once, because `json.parse`
  is pure and its argument never changes, and the benchmark would measure
  nothing.
- `http` answers `GET /` with text and `GET /json` with a small object.
- `gen.py OUT N F` writes a project of N modules, each with a struct, an
  enum, functions over lists, maps, strings and Results, and F small
  numeric functions. `gen50` and `gen200` are 18,000 and 73,000 lines in
  each language. The three versions print the same checksum.

Every program has one `// edit-here` line. An incremental build changes
the number on it.

The compute benchmarks (fib, sieve, nbody and others) are in `bench/`, run
by `bench/compare.py`.
The same work with PHP and Ruby too is in `bench/languages`.

## The scripts

```
python3 bench/suite/buildtime.py   # build time: cold, clean, no-op, incremental, debug and release
python3 bench/suite/cheapwins.py   # Limen only: where the time goes and what cheap changes save
python3 bench/suite/runtime.py     # json and http run time (needs wrk, taskset, GNU time)
python3 bench/compare.py           # compute benchmarks, with C too
```

They need `sh bootstrap/build.sh` first, plus Go, Rust with Cargo, and a C compiler.
`LIMEN=path` runs them with another `limen`. Results go to
`_build/bench/*.json`.

What buildtime.py measures:

- **cold**: every cache is empty. That is Limen's build cache, GOCACHE (so
  Go compiles its standard library too) and Cargo's target directory.
  Crates are fetched beforehand and the fetch isn't timed.
- **clean**: the toolchain's part is built but the project's isn't. That
  is Limen's runtime object, Go's standard library and Rust's dependencies.
- **noop**: a second build with nothing changed.
- **incr**: one number changed in one function, then a build.

Debug and release mean `limen build --dev` (cc -O0 -g) and `limen build`
(cc -O3), Go with `-gcflags=all=-N -l` and without, and Cargo's dev and
release profiles. For Limen the script also times `--emit-c`, the front
end alone. Everything else in a Limen build is the C compiler.

`tcc/tcc-cc` lets `CC=` run TinyCC (tcc 0.9.28 or its mob branch) on
Limen's C, through a small shim for the GCC builtins tcc lacks.
`cc-opt` runs cc at another optimisation level (`OPT=-O1`).

## Caveats

- The numbers in RESULTS.md come from a 4-core cloud VM (Linux, gcc 13 as
  `cc`). On macOS `cc` is clang, which changes Limen's numbers a lot (see
  RESULTS.md). Run the scripts on your own machine before quoting them.
- The VM's disk and CPU are shared, so take differences under about 10%
  as noise.
- The http load generator runs on the same machine. It's pinned to other
  cores, but it still shares caches and memory bandwidth with the server.
- The generated projects are synthetic. They are lots of small functions,
  without the generics and deep call chains real code has.
