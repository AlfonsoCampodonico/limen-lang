# Limen

**Code an AI writes can only do what you hand it.**

[![CI](https://github.com/AlfonsoCampodonico/limen-lang/actions/workflows/ci.yml/badge.svg)](https://github.com/AlfonsoCampodonico/limen-lang/actions/workflows/ci.yml)
[![License: MIT or Apache-2.0](https://img.shields.io/badge/license-MIT%20%2F%20Apache--2.0-blue)](#license)
[![The Limen Book](https://img.shields.io/badge/docs-the%20Limen%20Book-orange)](https://book.limen-lang.org)

Limen is a compiled language with no global `print`, `open` or `http.get`.
A function can only touch the files, network, clock or output it was passed,
so its signature is the full list of what it can do, and the compiler holds
it to that. That goes for your code, for every dependency, and for the code
an agent wrote while you weren't looking.

<p align="center"><img src="docs/demo/demo.svg" alt="limen run prints 8 words; limen caps lists what each function can reach; limen check refuses a dependency that takes the network without being granted it" width="820"></p>

## Try it

```bash
curl -fsSL https://limen-lang.org/install | sh
limen new hello && limen run hello/main.lmn
```

macOS on Apple silicon (through Homebrew when you have it) and Linux on x86-64
and arm64 (a `.deb` on Debian 12+ and Ubuntu 22.04+). `limen run`, `limen test`
and `limen build --dev` need nothing else. An optimised `limen build` goes
through C and needs a C compiler.
Or skip installing and use the [playground](https://book.limen-lang.org/play),
which runs the compiler in your browser.

`limen repl` runs code as you type it. It has the files, variables, programs
and hosts you grant it, and nothing else:

```console
$ limen repl --grant fs=.
> let text = root.fs.read("notes/today.txt")?
text: Str = "water the plants"
> let words = text.split(" ")
words: List[Str] = ["water", "the", "plants"]
> fn long(w: Str) -> Bool { w.len() > 3 }
> words.filter(long)
it: List[Str] = ["water", "plants"]
```

## How it works

A program starts with one value, `root`, holding everything it was granted,
and passes narrower pieces of it to the functions that need them.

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

Three things follow from that:

- **A function can't reach what it wasn't given.** `count_words` above has no
  way to open a socket: there is no `root` in scope and no global to call.
  For it to phone home, its signature has to change to take a `Net`, and
  every caller has to hand one over. That shows up in review, and
  `limen caps --diff main` says it in words:

  ```console
  $ limen caps --diff main
  This change lets `main.lmn` connect to the network.
    + network: root.net.only("api.example.com:443")  (main.lmn:4)
    + function count_words: Net, was pure  (main.lmn:15)
  ```

  [An action](actions/caps/README.md) puts that on every pull request.
- **Dependencies declare what they may receive.** Each one in `limen.toml`
  lists its capabilities, and a package that takes more doesn't build:

  ```console
  $ limen check main.lmn
  error[E0320]: dependency `summarize` uses capability `Net`, which limen.toml does not grant it
    --> ./limen.toml:5:1
     |
   5 | summarize = { path = "../summarize", caps = [] }
     | ^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^
    = note: `summarize.summarize` takes `Net` (./../summarize/summarize.lmn:1)
    = note: to allow it, add "net" to its caps
  ```

  Your own modules can have limits too, checked the same way:

  ```toml
  [modules]
  pricing = []              # only computes
  store = ["fs"]
  "*" = []                  # any other module, new ones too
  ```

- **Grants narrow and stack.** `fs.under("data").read_only()`,
  `net.only("api.example.com")`, revocable handles, and an operating-system
  sandbox built from the same grants, so C code called through the foreign
  function interface stays inside them too.

A command-line tool can have its grants built in, so that it starts like any
other: `limen build tool.lmn --grant fs=args:ro` makes one that can read the
files named on its command line and nothing else, and `limen caps tool` shows
that. The promise is about code you build: a program somebody else built has
the grants they gave it.

## Learn it

- [The Limen Book](https://book.limen-lang.org) teaches the language a chapter
  at a time, with every example run by the real compiler.
- [SPEC.md](SPEC.md) is the full reference, written so that a person or a
  model can learn the whole language from it.
- [`examples/`](examples) has programs to read, from `hello.lmn` to a
  Kubernetes operator with leader election (`site_operator.lmn`), and one
  that keeps Postgres databases ([`database_operator`](examples/database_operator)),
  one that runs MySQL split over shards with Vitess
  ([`vitess_operator`](examples/vitess_operator)), a collector of a cluster's
  logs and metrics ([`node_collector`](examples/node_collector)), and an API
  gateway that passes the Gateway API's conformance tests for HTTP and gRPC
  ([`gateway`](examples/gateway)).

## What else is in it

**Fast native code.** Single-threaded, Limen runs level with C on the
benchmarks in `bench/`. Small programs build faster than Go or Rust from
cold, because only the parts of the standard library a program uses get
compiled ([bench/suite](bench/suite/RESULTS.md) has the numbers, including
where Go is still ahead).

**Types that catch more.**

- Refined types: `type Port = Int where 1..=65535`,
  `type Label = Str where len 1..=63, matches "[a-z0-9-]+"`, checked at
  compile time for literals and when decoding JSON, YAML and TOML.
- Distinct types: with `type UserId = distinct Int` and
  `type OrderId = distinct Int`, passing one where the other belongs does not
  compile.
- Structs made from another: `type NewTodo = Todo without id`,
  `type TodoPatch = optional Todo`. `Todo { id: 7, ..new }` fills in the rest,
  and `{ todo with ..patch }` changes only the fields a PATCH sent, a null
  apart from one left out.
- Units of measure: `Int[ms]`, `5s`, `unit cpu = 1000 mcpu`. Adding
  milliseconds to bytes does not compile, and units cost nothing at run
  time.
- Error sets: `Result[Config, IoError | ParseError]` says which errors a
  function returns, and a `match` has to handle each.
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
MySQL, Redis and SQL, JSON, YAML, TOML and protobuf, logs, metrics and traces over
OTLP, and a `kube` client with watches, work queues and leader election.
`limen gen` writes typed Limen from an OpenAPI description or a Kubernetes
CRD, with an HTTP client if you ask for one, a CRD from Limen types, and the declarations to call a C
library from its header.

**From grants to a cluster.** `limen deploy` makes a program's image and the
Kubernetes YAML that runs it, with a network policy that opens what its grants
name and, for an operator, the role that its calls need. `--helm` makes a Helm
chart of it, too.

**Images without a build stage.** `limen build --target linux-arm64 app.lmn`
makes a static Linux binary from a Mac or any Linux machine, ready to copy into
an empty image (it needs [Zig](https://ziglang.org), which carries each
target's C library).

**Tooling.** One `limen` command builds, runs, tests (including property
tests, fuzz tests and examples in doc comments), formats, lints, documents
and serves a language server. `limen check` and `limen test` with no file
cover the whole project.

**Written in itself.** The compiler is written in Limen (`selfhost/`), and
builds from a C seed with nothing but a C compiler.

## Build from source

You need a C compiler, and OpenSSL and SQLite for the programs that use
them.

```bash
sh bootstrap/build.sh                                  # _build/limen
python3 test/run.py --limen _build/limen --asan --tsan
```

`bootstrap/build.sh` builds the compiler from its C seed (see
[bootstrap/README.md](bootstrap/README.md)). `test/run.py` runs every
program test natively under AddressSanitizer (the concurrent ones under
ThreadSanitizer too) and through `limen eval` where it can; CI also runs
the language server, MCP, sandbox, package and grammar checks
(`.github/workflows/platform.yml`). `sh selfhost/check.sh` holds `lint`, `gen`
and `eval` to what is written down, and `dev/linux/run.sh` runs the tests
in a Linux container. Releasing is
described in [dev/release/README.md](dev/release/README.md).

| Path | What's there |
| --- | --- |
| `selfhost/` | the compiler, written in Limen |
| `src/std/`, `src/runtime/` | the standard library, written in Limen, and the C runtime |
| `bootstrap/` | the C seed the compiler is built from |
| `editors/vscode/` | highlighting, the language server and debugging for VS Code |
| `actions/` | GitHub actions for your own repository: [install Limen](actions/setup), and [show what a pull request may newly reach](actions/caps) |
| `examples/`, `bench/` | programs to read, and the benchmarks |

What's still missing is in [ROADMAP.md](ROADMAP.md). Issues and pull requests
are welcome, and if the idea is interesting to you, a star helps other people
find it.

## License

Limen is licensed under either of the [Apache License, Version 2.0](LICENSE-APACHE)
or the [MIT license](LICENSE-MIT), at your option. That covers the runtime and
standard library too, which end up inside every program Limen builds, so your
programs are yours to license however you like. Unless you say otherwise, any
contribution you submit is licensed the same way, with no additional terms.
