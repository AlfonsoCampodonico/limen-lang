# Attributes: a closed set, design note

Status: proposal, not decided. ROADMAP puts this under 1.0: "Attributes:
decide before 1.0, once three needs exist". This note says what the needs
are, what the smallest system that covers them looks like, and when to
decide.

## Intent

Each piece of metadata so far got its own grammar: `as "key"` on a field,
`blocking` on a foreign function, W0001 for one renamed built-in method.
That is cheap once and expensive every time after: a new keyword or
position, in the OCaml compiler, the self-hosted compiler, the formatter,
the GBNF grammar, the language server and `doc`. A single form that carries
compiler-known metadata pays that cost once.

The 1.0 promise has to say how deprecations work (ROADMAP, 1.0), and that
is the need that forces the decision.

## The needs

Real today:

1. **Field keys.** `resource_version: Str as "resourceVersion"`, used by
   json, yaml and sql (2026-11-28-field-keys-design.md). Hundreds of uses in
   the generated `k8s` package.

Coming, with a date attached:

2. **Deprecation.** Library authors, including the standard library, need
   to rename and retire things across 1.x without breaking builds. Today
   only built-ins can, through a hard-coded table (W0001, `map_err`). User
   code has no way to say it.
3. **Protobuf field numbers.** gRPC is on "Kubernetes, next". Every field of
   a message needs a stable number, a second piece of per-field metadata
   beside the key.

Likely, no date:

4. **Conversion options per field.** Leave a field out of `encode`, a
   default for `decode` instead of an `Option`. The field-keys design listed
   both as non-goals; the k8s generator is the first code that would use them.

Not needs (stay as they are):

- `blocking` changes how a call runs, not what it is called; it stays a
  keyword, like `pub` and `mut`.
- `test` and `bench` are items with bodies, not metadata.
- Derived conversions are automatic per use (E0212 explains failures), so
  there is nothing to opt into.
- Inlining, layout, warnings off: no case yet, and each one is a knob that
  1.x would then have to keep.

So: one real need, two dated ones. Three exist once deprecation is designed.

## Rules

- **Closed set.** Every attribute is defined by the compiler and documented
  in SPEC. There are no user-defined attributes and no macros; an unknown
  name is an error, not ignored, so a typo never silently drops meaning.
- **Literal arguments only.** Strings without interpolation, integers,
  `true`/`false`. No expressions, no paths, no types. Both compilers can read
  them without the checker.
- **Each attribute says where it may go** (a function, a type, a field, a
  variant, a method). Elsewhere is an error.
- **At most once per item**, unless the attribute says otherwise.
- **Never changes what a program computes**, except through the
  conversions it is defined for (json, yaml, sql, protobuf). Deprecation
  only adds warnings.

## Syntax

```
@deprecated("use load_all")
pub fn load(path: Str) -> Result[Config, Str] { ... }

pub struct ObjectMeta {
    @key("resourceVersion") resource_version: Option[Str],
    @key("generateName") @deprecated("set name") generate_name: Option[Str],
}

pub struct Ping {
    @field(1) id: Int,
    @field(2) note: Option[Str],
}
```

- `@` IDENT, with an optional `( args )`. Neither `@` nor `#` is used by
  the lexer today.
- Before what it applies to, on the same line or the lines above. On a
  field, the same line keeps generated structs one line per field.
- Grammar: `attr = "@" IDENT [ "(" literal { "," literal } ")" ]`, and
  `{ attr }` before `fn`, `struct`, `enum`, `interface`, `alias`, a field, a
  variant and an interface method.

Considered:

- `#[name(args)]` (Rust): more punctuation, and reads as "anything goes" to
  anyone who knows Rust's attribute macros. `@` reads as a tag.
- More trailing keywords (`as "key"`, `number 3`, `deprecated "..."`): what
  we do now. Each one is new grammar in six places, and they stack badly on
  one field line.
- Doc-comment tags (`/// @deprecated`): comments that change diagnostics,
  and the formatter and `doc` would have to parse them.

## The first set

| Attribute | On | Meaning |
|---|---|---|
| `@key("k")` | struct field | the field's key in json, yaml and sql (today's `as "k"`) |
| `@deprecated("msg")` | fn, type, alias, field, variant, interface method | each use outside the item's own module is W0003, with the message; `limen check --json` carries it |
| `@field(n)` | struct field | protobuf field number, 1 to 536870911 and not 19000 to 19999; arrives with gRPC, not before |

`@skip` and `@default(...)` wait for a real use (need 4).

Errors, all new codes beside E0124:

- an unknown attribute, naming the closest known one;
- an attribute where it may not go;
- an attribute twice on one item;
- an argument of the wrong kind or count.

E0124 (two fields with one key) keeps its code and counts `@key` as it
counts `as` today.

## `as "key"` after this

Two ways to write a key is the thing this design exists to avoid, so `as`
goes:

1. The release that adds attributes accepts both. `as "k"` gets a warning
   with a fix to `@key("k")`; `limen fmt` applies it.
2. `dev/k8s/gen.lmn` writes `@key`; regenerate `packages/k8s`.
3. 1.0 removes `as "k"`; it becomes E0003 with the same fix.

Code inside Limen is unchanged: the field is still called by its name
everywhere but the conversions.

## Cost

- Lexer and parser in both compilers; the AST gets an attribute list on
  items, fields, variants and interface methods.
- Checker: the table of known attributes, placement, arguments, and
  deprecation warnings at uses (resolution already knows the defining
  module).
- `derive` in both compilers reads `@key` where it reads the `as` key now.
- Formatter, GBNF grammar and `gbnf_check.py`, language server hover,
  `limen doc` (show `@deprecated` with the item), `limen explain` for the new
  codes.
- SPEC: a new section listing the set, and the struct, json, yaml and sql
  sections.
- The self-hosted compiler stays at the bootstrap fixed point, so it
  learns `@` before it uses it.

Roughly the size of field keys plus the warning plumbing. The migration is
mechanical.

## When to decide

When deprecation is designed for 1.0, or when gRPC starts, whichever comes
first. Until then nothing here gets built, and `as "key"` stays.

Open questions for that moment:

- Does `@deprecated` take a version (`since = "0.9"`)? That needs named
  arguments, which the rules above leave out.
- Is a deprecated item's use inside its own package a warning too? (Proposed:
  not inside its own module, yes elsewhere.)
- Should the W0001 table for built-ins become `@deprecated` on the
  built-in declarations (one-definition-of-builtins makes that possible)?
