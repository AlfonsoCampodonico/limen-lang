# Packages with dependencies of their own, design

Status: waiting for approval. Nothing here is built.

## Intent

A package that builds on another one is painful to use today. Its own
limen.toml is never read, so the program lists every dependency of its
dependencies, at versions it has to guess. Nothing says what happens when two
packages want different versions of a third, and updating is editing a tag by
hand. This has to be decided before 1.0 promises that limen.toml keeps
meaning what it means.

## Goals

- A program uses a package that has dependencies without listing them.
- Versions that disagree are resolved by a rule a person can do by hand, or
  refused with an error that names who asked for what.
- No capability, and no C, reaches a package unless the program's own
  limen.toml says so, packages the program never listed included.
- Both compilers choose the same versions and say the same things. The
  language server and the MCP server never fetch.
- Programs that build today keep building, but for the few cases under
  "What can change for a program that builds today".

## Non-goals

- Version ranges and a solver, several versions of a package in one program,
  a service that hosts packages, yanked versions.
- Dependencies only a package's own tests need. They can be added later as a
  new table without breaking anything (see "Reading a dependency's
  limen.toml").
- A minimum Limen version in limen.toml.

## What is there today

- `Package.resolve` (src/package.ml) and `gitdeps.resolve`
  (selfhost/gitdeps.lmn) turn the program's `[dependencies]` into a flat list
  of name and directory. A dependency's limen.toml is opened only to refuse
  an `[embed]` table.
- `use NAME` in any file looks beside the file, then in that flat list, then
  in the standard library.
- **A bug that has to be fixed first.** A module is known by its bare name in
  the whole program, and the first one found wins. With two packages that
  each have a private `util.lmn`, 0.9.1 runs the first one's code for both,
  without a word: package `b` calling `util.name()` gets "util of a". The
  more packages a program has that nobody listed, the likelier this is.

## Approaches

### Declaring a dependency and the versions accepted

1. **The same `[dependencies]` line as now, where `tag` means "this version or
   a later compatible one".** (pick) No new syntax, and for a program whose
   packages have no dependencies it means exactly what it means today.
2. Ranges (`version = ">=1.2, <2"`). Familiar from Cargo and npm, but they
   need the list of every version there is, so a search, and they accept
   versions nobody has tried.
3. Exact tags only. Simple, but two packages that name v1.2.0 and v1.2.1 of a
   third can never be used together.

### Choosing versions

1. **One version of each package, the highest anyone in the program asks for
   (minimal version selection, as Go does).** (pick) It is always a version
   some author wrote down and built with. A new release never changes a
   build. It needs no solver, so two compilers agree easily. The cost: a fix
   in a package reaches you when somebody asks for it, or you run
   `limen update`.
2. One version, the newest that fits (Cargo within a major version). Fixes
   arrive sooner, but the answer depends on the day, needs the network to
   find, and needs a solver written twice.
3. Several versions side by side (npm, Cargo across major versions). Never a
   conflict, but `color.Color` from v1 is not `color.Color` from v2, so
   values stop crossing between packages, and a capability granted to
   `socket` would mean two different packages. It can be added later if
   conflicts across major versions turn out to hurt.

### Capabilities of a package the program never listed

1. **The program names it: `[caps] socket = ["net"]` in its limen.toml. A
   package that takes none needs no line.** (pick) An update of `fetch` that
   starts handing your network to a package you have never heard of does not
   build until you say so. The cost is a line per such package, which
   `limen add` writes, and a package that splits its network code into a
   second package makes its users add one.
2. What you granted flows down: `fetch` may use `net`, so whatever `fetch`
   says may use `net` may too. No lines to write, and sound, since `fetch`
   can only pass on what it was given. But the program's limen.toml no longer
   says who holds its network, and a new package gets it with nobody told.
3. The second, with limen.lock recording who got what and stopping the build
   on a change. Nothing to write by hand, but the approval lives in a file
   people do not read.

## Design

### A dependency's line

```
[dependencies]
color = { git = "https://example.com/color.git", tag = "v1.2.0" }     # v1.2.0, or later and compatible
yaml2 = { git = "https://example.com/yaml2.git", commit = "3f9c2e1" } # exactly this commit
mine  = { path = "../mine" }                                          # this directory
```

The same lines, with the same meaning, in a program and in a package.

- A version is a tag `v1.2.3` (the `v` is optional, and so are the last
  numbers), with an optional pre-release `-rc.1`, which comes before the
  version without it. A later version is **compatible** while the first
  number is the same, or, while that is 0, the second: v1.2.0 accepts v1.9.0
  and not v2.0.0; v0.3.0 accepts v0.3.4 and not v0.4.0.
- A tag that is not a version (`stable`) is accepted only as itself.
- A package is known by its name, the `NAME` of its `NAME.lmn`, since that is
  what `use` says. Two packages of one name from different repositories do
  not fit together. URLs are compared without the scheme, user, `.git` and
  final `/`, so `git@host:me/x.git` and `https://host/me/x` are one
  repository.

### Choosing

Each package gets **the highest version asked for by the program and by the
packages in it**. The compiler starts from the program's lines, reads the
limen.toml of each package at the version chosen so far, and repeats until
nothing changes. What the result depends on is only the limen.toml files it
read.

- The program has the last word. If its own line for a package has `commit`
  or `path`, that is what everyone gets, whatever they ask. This is the way
  out of every conflict, and how to try a local copy or a fork.
- A package that asks by `commit` agrees only with the same commit.
- A package's `path` dependency must be inside its own repository, links
  followed, when the package came from git (E0321 otherwise): it would name
  somebody else's disk. For the same reason a package fetched from another
  host cannot ask for a `file://` URL.
- Packages cannot depend on each other in a circle (E0326, naming it). If
  the choice has not settled after 100 rounds it is E0326 too.

When nothing fits, E0325 names every chain:

```
limen.toml:6:1: error[E0325]: two versions of `color` are needed, and they are not compatible
  note: fetch v1.3.0 asks for color v1.4.0
  note: table v2.0.0 (brought by report v0.8.0) asks for color v2.1.0
  note: a program has one version of each package. Try versions of `fetch` and `report` that agree,
        or choose one for everybody: color = { git = "https://example.com/color.git", commit = "77ab01..." }
```

The span is the program's line that brings the first chain in.

### `use` inside a package, and module names

- `use NAME` looks beside the file, then in the `[dependencies]` of the
  package the file belongs to, then in the standard library. The program
  cannot `use` a package it does not list: E0401, with a note that `fetch`
  brings it and the line to add. Values of its types still cross freely, as
  there is one version of it.
- A module belongs to its package, so two packages' private `util.lmn` are
  two modules. When names meet, the program's own file keeps the plain name,
  then the package of that name; the others are shown as `fetch/util`, as a
  standard library module already becomes `std/NAME`. A name that does not
  clash is shown as today.
- **Packages written for today's rule.** A package may use one it does not
  declare, counting on the program to list it. That still works, after
  everything above fails, with warning W0005 saying which line is missing
  from which package's limen.toml. It goes away in 1.0, when it becomes E0401.
- Breaking: a program's dependency named like a standard library module no
  longer replaces that module inside *other* packages.

### Capabilities

Only the program's limen.toml grants. The `caps` a package writes in its own
limen.toml are what it allows when it is built and tested alone, and count
for nothing in a program that uses it. The same goes for its `[trust]` and
`[grants]`.

```
[dependencies]
fetch = { git = "https://example.com/fetch.git", tag = "v1.3.0", caps = ["net"] }

[caps]                       # packages that others bring
socket = ["net"]

[trust]
foreign = ["zlib"]           # may name those too
```

- `[caps]` is `NAME = [...]`, with the same words as `caps`, `"foreign=LIB"`
  included for a package in `[trust]`. `foreign` alone is refused there too.
- A package with no line may take no capability. The check is the one there
  is, E0320 over the signatures of all its functions, with a message for a
  package the program never listed:

  ```
  limen.toml:2:1: error[E0320]: package `socket`, which `fetch` brings, uses capability `Net`, which limen.toml does not grant it
    note: `socket.dial` takes `Net` (.../socket.lmn:12)
    note: to allow it, add to limen.toml: [caps] socket = ["net"]
  ```

- A name in `[caps]` that the program lists in `[dependencies]` is E0321 (its
  caps go on its line), and so is a name in `[caps]` or `[trust]` that no
  package brings any more: a permission nobody holds would go to the next
  package of that name.
- For the same reason a package the program did not list cannot change
  repository quietly. If limen.lock has it from another URL, the build stops
  (E0323) until the line is deleted from limen.lock.
- C: `[trust] foreign` may name any package in the program, listed or not,
  and nothing else lets one call C. limen.lock's `foreign NAME LIB,LIB` lines
  and E0324 work for them as they do now. No command ever writes `[trust]`.

This keeps the rule the language has: what reaches `main` is in `[grants]`,
and which packages it may reach is in the same file, by name, all of them.

### Reading a dependency's limen.toml

Of a dependency's limen.toml, only `[package] name` and `[dependencies]` are
read. `[embed]` is E0321, as now. Other tables and keys are skipped, so a
package that uses a later version's new table still works with an older
Limen. A file that is not TOML, or a malformed dependency line, is E0321 at
its place in that file. A dependency with no limen.toml has no dependencies.
In the program's own limen.toml an unknown table is still an error.

### limen.lock

The same file and the same line, now for every git package in the program,
listed or not:

```
color https://example.com/color.git tag:v1.4.0 8d022128... blake2b:5fea136b...
```

- A build first takes the versions limen.lock has. If they are still what the
  rule above gives, read from those packages' own limen.toml files, it uses
  them and clones nothing else. If not (a line of limen.toml changed, or a
  path dependency's did), it chooses again, keeping the commit of every tag
  the lock already has.
- Old lock files keep working. If no dependency has dependencies of its own,
  the file does not change by a byte; otherwise the next build adds the
  missing lines. An older Limen ignores lines it does not know the name of.
- Who writes it is unchanged: `build`, `run`, `test`, `add`, and now `update`
  and `remove`. `check` and `caps` fetch what they need and write nothing.
  `limen lsp` and `limen mcp` work from the lock and the cache, and report
  E0322 for a package that is not there.

### Commands

- `limen add NAME[@VERSION]` also resolves what NAME brings, at the versions
  this program will get. It writes NAME's line, a `[caps]` line for each
  package it brings that takes a capability, and the lock lines, and prints
  all of it:

  ```
  added fetch v1.3.0 (https://example.com/fetch.git) to limen.toml
  fetch may use: net
  it brings 2 packages:
    color v1.4.0   no capabilities
    socket v0.2.1  net, written to [caps]
  these are what you grant; each gets one only when your code, or a package you gave it to, passes it in
  ```

  A package that calls C is named, with the `[trust]` line to add by hand.
- `limen update` takes every listed package with a `tag` to its newest
  compatible version, `limen update NAME` one, and `limen update NAME@VERSION`
  to that version, compatible or not. Versions come from
  `git ls-remote --tags`, so a package need not be in an index; pre-releases
  are taken only by name. For a package that was not listed, it adds a line,
  moving its `[caps]` there. It prints each version that changed, each
  package that came or went, and any newer version it passed over.
  **It never grants.** If a new version takes more, it says which line to
  add, and the program does not build until you add it.
- `limen remove NAME` removes the line, its name from `[trust]`, and the
  `[caps]`, `[trust]` and lock lines of packages nothing brings any more. If
  another package still brings NAME it says so, and NAME keeps no capability.
- `limen deps` prints the packages as a tree, with versions and what each may
  use. `limen deps NAME` says why it is there: every chain that leads to it,
  and the version each asks for.
- `limen caps` ends with one line per package, after the grants:
  `package socket v0.2.1 (from fetch): net`. `--json` has a `"packages"` list
  with name, version, who brings it, caps and C libraries.

`update`, `remove` and `deps` are written in Limen only, as `lint` and `eval`
are: the OCaml program a release ships is the language server. Choosing
versions, the checks, `add` and `caps` go into both compilers.

### The package index

An entry does not change, and its `caps` stay what the package's own functions
take. Limen 0.9.1 and earlier refuse the whole index when an entry has a field
they do not know, so adding one would break `search` and `add` for everyone
who has not upgraded. What a package brings is read from the package. Two
changes in the code around it:

- An unknown field in an index is ignored from now on, so a field can be added
  after 1.0.
- `limen index entry` reads the package's dependencies by the rules above and
  refuses a package that could not be used from git: a `path` outside the
  repository, or one that relies on W0005.

### What can change for a program that builds today

A program whose packages have no `[dependencies]` in their own limen.toml
keeps its versions and its limen.lock. Otherwise:

- A package it lists by `tag` can move to a later compatible version, when
  another package in it asks for one. A `commit` never moves.
- A package whose limen.toml is malformed, or asks for versions that do not
  fit, is now an error; until now nobody read it.
- A dependency named like a standard library module stops replacing that
  module inside other packages.

### Error codes

E0325 (versions or sources that do not fit), E0326 (a circle of packages) and
W0005 (an undeclared dependency found through the program) are new. E0320 to
E0324 keep their meaning.

## Pull requests

1. **A module belongs to its package.** Fixes the bug above in both compilers
   and the language server. Useful alone, needs no decision here.
2. **Dependencies of dependencies.** Reading their limen.toml, choosing
   versions, limen.lock, `[caps]` and `[trust]`, the errors, `limen caps`,
   `limen add`, `limen index entry`, the front-end stamp's inputs, SPEC.md
   sections 9, 15, 17 and 18, ROADMAP.md.
3. **`limen update`, `remove` and `deps`.**

The book's chapter 7 and appendix B follow in limen-book, with the release.

## Tests

None needs the network: packages are git repositories the tests make under a
temporary directory and reach through `file://`, as the ones there now. Both
suites (`test/test_limen.ml` and `selfhost/check.sh`, which compares the two
compilers' output and limen.lock) cover: a package three levels down, the
higher of two versions, a lower version dropping a package, each conflict and
its override by `commit` and by `path`, a circle, two private modules of one
name, every capability and C reaching an unlisted package with and without its
line, a stale `[caps]` line, a package that changed repository, an old
limen.lock, W0005, a malformed limen.toml in a dependency, a `path` that
leaves a repository, and the two servers with an empty cache making no git
call.

## Left to whoever builds it

How the text of limen.toml is edited (comments and layout are kept, as `add`
keeps them now), the exact columns of `limen deps`, and the wording of notes,
as long as both compilers say the same.
