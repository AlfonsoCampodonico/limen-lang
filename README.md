# Limen

A small compiled language where code can only do what it was handed.

There is no global `print`, `open` or `http.get`. A program starts with one
value, `root`, holding everything it was granted, and passes narrower pieces
of it to the functions that need them. A function's signature tells you
everything it can do, and the compiler checks it.

```limen
fn main(root: Root) -> Result[(), IoError] {
    let notes = root.fs.under("notes").read_only()
    let text = load(notes)?
    report(root.stdout, count_words(text))
    Ok(())
}

// Can read files under notes/, and nothing else.
fn load(fs: Fs) -> Result[Str, IoError] {
    fs.read("today.txt")
}

// Can only compute: no file, network, clock or output.
fn count_words(text: Str) -> Int {
    text.split(" ").filter(|w| w != "").len()
}

// Can print, and nothing else.
fn report(out: Stdout, n: Int) {
    out.print("{n} words")
}
```

```console
$ limen run main.lmn --grant fs=.
8 words
$ limen caps main.lmn
main         Root
load         Fs
count_words  pure
report       Stdout
```

## Install

```bash
curl -fsSL https://limen-lang.org/install | sh
```

macOS on Apple silicon (through Homebrew when you have it) and Linux on x86-64
and arm64 (a `.deb` on Debian 12+ and Ubuntu 22.04+). Limen compiles through
C, so you also need a C compiler. The latest release is 0.9.5; 1.0 is next.

## Learn it

- [The Limen Book](https://book.limen-lang.org) teaches the language a chapter
  at a time, with every example run by the real compiler. Its playground runs
  Limen in your browser.
- [SPEC.md](SPEC.md) is the full reference.
- [`examples/`](examples) has programs to read, from `hello.lmn` to a
  Kubernetes operator (`site_operator.lmn`).

## Why Limen

**Capabilities.** Narrow them before you pass them on
(`fs.under("data").read_only()`, `net.only("api.example.com")`), revoke them,
and see what every function can reach with `limen caps`. Each dependency in
`limen.toml` lists the capabilities it may receive, and the compiler holds it
to that. Programs also run in an operating-system sandbox built from the same
grants, so foreign C code stays inside them too.

**Fast native code.** Single-threaded, Limen runs level with C on the
benchmarks in `bench/`. Small programs build faster than Go or Rust from
cold, because only the parts of the standard library a program uses get
compiled ([bench/suite](bench/suite/RESULTS.md) has the numbers, including
where Go is still ahead).

**Types that catch more.**

- Refined types: `type Port = Int where 1..=65535`,
  `type Label = Str where len 1..=63, matches "[a-z0-9-]+"`, checked at
  compile time for literals and when decoding JSON, YAML and TOML.
- Contracts: `requires` and `ensures` on functions.
- Tagged strings: `sql"... where id = {id}"` makes a parameterized query and
  `html"<p>{name}</p>"` escapes, so injection can't be written by accident.
- `@derive(eq, ord, show, default, shape)`, operators on your own types
  (`a + b` is `a.add(b)`), generators with `yield` and lazy iterators, and
  `Simd[T, N]` vectors.

**Structured concurrency.** Tasks live inside a `group` and never outlive it.
Deadlines cancel what's left, panics come back to the caller, and channels,
atomics and shared values are safe by construction.

**Batteries for services.** HTTP/1 and HTTP/2, gRPC, WebSockets, Postgres,
Redis and SQL, JSON, YAML, TOML and protobuf, logs, metrics and traces over
OTLP, and a `kube` client with watches, work queues and leader election.
`limen gen` writes typed Limen from an OpenAPI description or a Kubernetes
CRD, with an HTTP client if you ask for one.

**Tooling.** One `limen` command builds, runs, tests (including property
tests and examples in doc comments), formats, lints, documents and serves a
language server. `limen check` and `limen test` with no file cover the whole
project.

**Written in itself.** `selfhost/` is a Limen compiler in Limen that builds
itself to the same C as the original compiler, byte for byte.

## Build from source

You need OCaml 5 with dune, a C compiler and OpenSSL.

```bash
dune build
dune exec ./test/test_limen.exe
```

The tests run every program natively under AddressSanitizer (the concurrent
ones under ThreadSanitizer too) and through `limen eval` where they can.
`sh selfhost/check.sh` compares the two compilers at every stage,
`sh selfhost/bootstrap.sh` builds the self-hosted compiler with itself, and
`dev/linux/run.sh` runs the whole suite in a Linux container. Releasing is
described in [dev/release/README.md](dev/release/README.md).

| Path | What's there |
| --- | --- |
| `src/` | the compiler in OCaml: lexer, parser, checker, C backend, runtime, language server |
| `src/std/` | the standard library, written in Limen |
| `selfhost/` | the compiler written in Limen |
| `editors/vscode/` | highlighting and the language server for VS Code |
| `examples/`, `bench/` | programs to read, and the benchmarks |

What's still missing is in [ROADMAP.md](ROADMAP.md).

## License

Limen is licensed under either of the [Apache License, Version 2.0](LICENSE-APACHE)
or the [MIT license](LICENSE-MIT), at your option. That covers the runtime and
standard library too, which end up inside every program Limen builds, so your
programs are yours to license however you like. Unless you say otherwise, any
contribution you submit is licensed the same way, with no additional terms.
