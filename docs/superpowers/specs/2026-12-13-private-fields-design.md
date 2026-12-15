# Private fields and types that may grow, design note

Status: Proposed, waiting for approval. No code yet.

## Intent

Every field of a `pub struct` and every variant of a `pub enum` is visible
to other modules (SPEC 18). Two things follow, and 1.0 would freeze both:

1. A library cannot protect what must hold between its fields.
   `json.decode` builds a `collections.Deque` from
   `{"items": [], "head": 9, "n": 2}` today, and `pop_front` then panics
   inside the standard library.
2. A library type cannot grow. A new field breaks every literal and every
   pattern without `..`; a new variant breaks every exhaustive match. Two
   designs written this same week add fields to `http.Server`.

These are separate needs. Privacy answers the first. It answers the second
only for types that have something to hide: `http.Request` has nothing
private and still has to be able to grow.

### Goals

- A module says which fields others may name.
- A module says that a type may gain fields or variants.
- What a program computes does not change: both are checks on source, and
  the generated C is the same.

### Not goals

- Fields that others may read but not set. Values are copied, so a caller
  that changes its copy changes nobody else's; hide the field and write a
  method.
- Visibility for a whole package (`pub(package)`). Only a package's entry
  module can be named from outside it.
- Private variants. Put the enum in a private field.
- Literals that leave fields out (`Request { path, .. }`).

## What was measured

A throwaway build of the checker printed every use of a field from another
file than its struct's, over the 1,077 `.lmn` files of this
repository, the book and limen-k8s. It does not see the programs written
inside `test/test_limen.ml`.

- Outside a standard library module, the fields used are those of plain
  data: `http.Request`, `Response`, `Header` and `Server`, `json.Field`,
  `url.Url`, `time.DateTime`, `regex.Match`, `shape.*`, `grpc.Status`,
  `kube.Watch`, `sql.Row`, `flags.Parsed.help` and http2's messages.
- No file uses a field of `Heap`, `Deque`, `Set`, `BigInt`, `Decimal`,
  `Regex`, `Hasher`, `hpack.Table`, `log.Logger`, `metrics.*`, or of the
  `sql`, `postgres`, `redis`, `kube`, `http2` and `grpc` clients.
  Exceptions: two fuzz programs, which build an `http.Server` by literal
  and read `uuid.Uuid.bytes`, and one test that reads `time.Zone.name`.
- `pub struct`s and their fields: standard library 61 and 208, the
  self-hosted compiler 104 and 512, the book 17 and 29, the k8s package
  464 structs, all generated.

## Approaches: which fields are private

### A. Private unless marked `pub` (picked)

```
pub struct Server {
    clock: Clock,
    pub head_ms: Int,
    pub body_ms: Int,
}
```

- Breaks: every `pub struct` whose fields another module names. Fixed
  mechanically (Migration).
- For: `pub` already means "other modules may use this" on every item, and
  nothing means it by default. Forgetting it is safe: a field can become
  `pub` in any 1.x, and can never stop being `pub`.
- Against: plain data says `pub` on each field.

### B. Public unless marked private

```
pub struct Server {
    private clock: Clock,
    head_ms: Int,
}
```

- Breaks nothing, and plain data stays short.
- Against: forgetting it is permanent. An author who does not think about
  it has promised the field for all of 1.x, which is the situation this
  note is about. It is also the opposite of the rule for items, and a new
  keyword.

### C. The struct is opaque, as a whole

```
pub opaque struct Deque[T] { items: List[T], head: Int, n: Int }
```

- Breaks nothing, and is the smallest change: one word.
- Against: all or nothing. `http.Server` (a clock to hide, timeouts to
  set), `flags.Parsed` (`help`), `regex.Match` and `grpc.ServerCall` are
  mixed, and would need a getter and a `with_...` method per field. It has
  the same wrong default as B.

**Pick: A.** It costs one mechanical change now, while there is no promise
to keep. B costs nothing now and something at every type anyone forgets.

## The design

### Syntax

`pub` before a field's name, after any attributes written there. An
embedded struct takes it too. A list of fields or variants may end with
`..`: the type may gain more.

```
pub struct Admin {
    pub auth.User,
    pub level: Int @key("lvl"),
    token: Str,
}

pub struct Request {
    pub method: Str,
    pub path: Str,
    ..
}

pub enum Level { Debug, Info, Warn, Error, .. }
```

`..` is what the caller then writes, or the pattern that stands for it, so
there is no new word. It comes last, once (E0003). It is allowed on any
struct or enum and means nothing inside the declaring module.

Considered for growth: an attribute, `@grows`. Attributes carry metadata,
and this decides whether another module's program is accepted.

```
struct  = "struct" IDENT [ bgenerics ] "{" [ field { sep field } [ sep ".." ] [ "," ] | ".." [ "," ] ] "}" ;
field   = { attr } [ "pub" ] IDENT ":" type { attr }
        | [ "pub" ] [ IDENT "." ] UPPER [ "[" typearg { "," typearg } "]" ] ;
enum    = "enum" IDENT [ bgenerics ] "{" [ variant { sep variant } [ sep ".." ] [ "," ] ] "}" ;
```

A C struct in a `foreign` block takes `pub` on its fields and not `..`: C
fixes its layout. The prelude's structs have `pub` fields.

### Private fields

A field without `pub` can be named only in the file that declares the
struct, as with every private item. `pub` on a field of a struct that is
not `pub` is allowed and has no effect until the struct is.

From another module:

| Use | All fields `pub` | A private field | Ends with `..` |
| --- | --- | --- | --- |
| Read or assign a `pub` field, pass it as `mut` | yes | yes | yes |
| Read or assign a private field | | E0402 | |
| Literal | yes | E0402 | E0406 |
| `{ x with f: v }` | yes | yes, naming `pub` fields | yes |
| Pattern | yes | must end with `..` (E0206) | must end with `..` (E0206) |
| `"{x}"`, `==`, `<`, `sort`, map key | as today | as today | as today |
| Copy, capture, send, generics, `dyn` | as today | as today | as today |

One rule gives the last two rows: **privacy is about what a file may
write, never about what a value is.**

- **Printing shows private fields**, as in Rust's `Debug` and Go's `%v`.
  A value prints the same wherever it is printed, including inside generic
  code and `dyn`, and a failing `assert_eq` stays readable. The text of a
  private field is not part of the 1.0 promise. Printing is therefore not
  a way to keep a secret: `"{client}"` shows a `kube.Client`'s token today
  and still will.
- **`==`, `<` and map keys keep working**, by all the fields. Whether a
  type has them is part of what its module promises: a private field that
  is a function or a capability takes them away, and `@derive(eq, hash)`
  makes that an error in the library instead of in its users' code.

**Lookup.** In another module a private field is passed over, as if it were
not there, when `a.x` is looked up, and E0402 is reported only if nothing
else is found. So:

- `q.size` is the method value when `size` is a private field and a `pub`
  method, the usual accessor;
- a private field added to an embedded struct can neither hide a deeper
  name nor make one ambiguous (E0120).

### Conversions and `@derive`

One rule: **the compiler writes for a file only what that file could
write.**

- **json, yaml, toml, sql and protobuf.** A conversion is refused (E0212)
  when it reaches a struct with a field private to another module than the
  one with the call. Encoding would read the field, and decoding would
  build the struct around its module's checks. A type with `@encode` and
  `@decode` is converted through them, as today; `Decimal` and `BigInt`
  already are. A module converts its own types freely, so a program in one
  file never writes `pub`.
- **`..` does not stop a conversion.** Data that grows is what it is for:
  the k8s types gain fields at every Kubernetes release.
- **`@derive(shape)`** follows the same rule, at `shape.of()` (E0133), or
  at the `@derive` when a field's type has a private field of another
  module (E0132). A `pub` type with a private field can derive it; only
  its own module can then ask for the shape.
- **`@derive(default)`** is a constructor the author chose to give, so
  `default()` works everywhere, private fields or not. With `with`, it is
  also how to build a type that ends with `..`.
- **`eq`, `ord`, `hash`, `show`** are unchanged.

### Embedding

- An embedded struct's `pub` fields are promoted to another module when
  the embedded field is `pub` too. Without it, `User` is an implementation
  detail: `a.User`, `a.name` and `a.greet()` are E0402 there.
- Promoted methods of a private embedded struct then do not count toward
  an interface in another module either.
- Inside the declaring module nothing changes.

### `limen caps` and `dyn`

- `limen caps` and E0320 keep naming private fields:
  `Net (via Client.net)`. Authority is never hidden, and neither is where
  it is held. Giving a type a new capability in a private field changes
  what its users' functions take, and stays a breaking change.
- `dyn` needs nothing: only an interface's methods can be called on it.

### Enums that may grow

In another module, a `match` on an enum that ends with `..` must have an
arm for variants that do not exist yet: `_`, or a name. Without one it is
E0204, and the fix adds `_`. It counts at any depth (`Some(Level)`, a tuple
of two), as if the enum had one more variant without a name, so W0002 never
calls that `_` unreachable. Inside the declaring module the match is
checked as today, so the author is still told about every place to update.

The default stays closed: exhaustive matching is why enums are worth
having, and most should keep it.

### Messages

```
error[E0402]: field `head` of `collections.Deque` is private
  = note: only code in <std>/collections.lmn can use it

error[E0402]: `collections.Deque` cannot be built here: its fields `items`, `head` and `n` are private
  = note: `collections.deque()` makes one

error[E0406]: `http.Request` may gain fields, so another module cannot build it with a literal
  = note: call a function that makes one, such as `http.new_request`, or change a copy: `{ r with path: "/" }`

error[E0206]: the pattern for `Deque` must end with `..`: it has private fields
  = help: add `..`

error[E0204]: `log.Level` may gain variants, so this `match` needs an arm for the others
  = help: add `_`
```

The note that names a constructor lists up to three `pub` functions of the
module that return the type; without any it is left out. E0402 on a field
has a fix, "mark `head` `pub`", when the struct is in the program's own
files, not in a dependency's or the standard library's. E0406 is new;
E0134 to E0138, E0325 and E0326 are reserved by other work in progress.

### What counts as breaking, for the 1.0 text

| Change to a `pub` type | Breaking? |
| --- | --- |
| A field becomes `pub`; `..` is removed | no |
| A new field, in a struct with a private field or `..` | no |
| ... private, in a struct that had none, when others convert it | yes: give it `@encode` and `@decode` |
| ... that takes away `==`, an order or use as a key, or holds a capability | yes |
| A new field in any other struct | yes |
| A new variant, in an enum with `..` | no |
| A new variant in any other enum; `..` added | yes |
| A field stops being `pub` | yes |

## Tools

- `limen fmt`: `pub` after the attributes written before the name; `..` on
  a line of its own when the fields are.
- `limen doc`: leaves private fields out and ends the type with
  `// private fields`; shows `..`. `--all` shows everything.
- The language server: completion and "fill in the fields" offer only what
  the file can use; hover shows a declaration as `limen doc` does; the
  fixes are quick fixes, across files for `pub`.
- The MCP server: the same documentation, errors and fixes.
- `grammar/limen.gbnf`: `pub` and `..`.

## Migration

`pub struct P { x: Int }` is valid before and after and means something
else, so no tool can tell old code from new. Two ways over, both automatic:

1. `limen fmt --pub-fields --write FILE...` puts `pub` on every field of
   every `pub struct`. Nothing changes meaning. For libraries, whose author
   then removes the ones that should not be there.
2. `limen check` reports each use as E0402 with its fix, so an editor or
   an agent marks only the fields other files use. For programs.

`--pub-fields` is for this change and goes away in 1.0.

- This repository, the book and `packages/k8s` (through its generator) are
  migrated with it. The standard library is then narrowed by hand.
- A dependency at an older tag stops building when its fields are used, so
  limen-k8s needs a release with this change, and its README the Limen
  version it needs.
- Nothing changes for a program in one file.

## The standard library

**Private, every field:** `bigint.BigInt`, `decimal.Decimal`,
`collections.Heap`, `Deque` and `Set`, `flags.Spec`, `hash.Hasher`,
`hpack.Table`, `http.Params`, `log.Logger` and `LevelVar`, everything in
`metrics`, `regex.Regex`, `uuid.Uuid` (gains `to_bytes`), `sql.Db`,
`postgres.Db`, `redis.Client`, `websocket.Socket`, `kube.Client` and
`ExecClient`, `http2.Client` and `Exchange`, `grpc.Client`, `Stream` and
`Method`.

**Some private:**

| Type | `pub` |
| --- | --- |
| `http.Server`, `http2.Server` | all but `clock` |
| `http2.Call` | `request` |
| `grpc.ServerCall` | `path`, `metadata` |
| `flags.Parsed` | `help` |
| `regex.Match` | `text`, `start`, `end` |
| `time.Zone` | `name` |

`flags.Flag`, `flags.Arg` and `log.Sink` are reached only through private
fields, and stop being `pub`.

**All `pub`, ending with `..`:** `http.Request` and `Response`,
`http2.Request` and `Response`, `kube.Watch`, `grpc.Status`, `FileInfo`.
Programs build requests and responses by literal (seven places in the book
and the examples, more in the tests), so `http` gains `new_request(method,
path, headers = [], body = "")` and `respond(status, headers, body)`, which
http2 already has. `grpc.Status` already has functions that make one;
where a type has none, it gains one or `@derive(default)`.

**All `pub`, closed:** `http.Header`, `json.Field`, `yaml.Pair`,
`toml.Pair`, `Date`, `Time` and `Datetime`, `time.DateTime` (building one
is how `from_parts` is called), `path.Entry`, `url.Url`, `sql.Row`,
`postgres.Row`, `shape.Of`, `Field` and `Case`, `HttpResponse` and
`ProcessOutput` (tests build fakes of them), `Handle`.

**Enums that may grow:** `log.Level` and `Format`, `hash.Algo`,
`decimal.Rounding`, `postgres.Value`, `redis.Reply`, `shape.Type` and
`Value`.

**Enums that stay closed:** `json.Value`, `yaml.Node`, `toml.Value`,
`sql.Value`, `websocket.Message`, `time.Local`, `grpc.Code`: a
specification fixes their cases. `IoError` too: `Denied` against `Failed`
is the distinction the language makes, and every program that matches both
would need a third arm.

## Left to the builder

- Checks by file, with the span of what is being checked, as method
  privacy does today. Code the compiler writes (conversions, derived
  functions, promoted methods) is exempt; its use is checked instead.
- The exhaustiveness checker gets an extra constructor for a growing enum
  when the match's file is not the enum's.
- Order: syntax in both compilers with `fmt` and the grammar, then the
  migration, then the checks, then conversions and `shape`, then growth,
  then the standard library, then `doc`, the language server and SPEC.
  Each step passes the four checks of ROADMAP.md.

## Found on the way, not part of this

- A private method counts toward interfaces in other modules: with
  `interface Poker { fn poke(self) -> Str }`, a bounded function calls
  `lib.User`'s private `poke`. And a private method of an embedded struct
  of another module can make a name ambiguous (E0120), so adding one
  breaks programs. Both should change before 1.0, as a fix of their own.
