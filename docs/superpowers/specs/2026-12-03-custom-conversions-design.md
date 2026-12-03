# Custom conversions for json, yaml and sql: design note

Status: Accepted (2026-12-03), with every open question settled as proposed;
built. A type with type parameters is E0129 for now ("a type with type
parameters cannot have `@encode` yet"), and in sql the representation is a
column type (or an `Option` of a type whose representation is one).

## Intent

The compiler writes `json.encode`, `json.decode`, `to_value`, `from_value`,
`yaml.encode`, `yaml.decode`, `sql.decode`, `sql.values` and `db.all`/`one`
for every struct and enum made of types the format knows. A type whose
encoded form is not its shape has no way in. The case that forces it:
Kubernetes' `intOrString` (a port, `80` or `"http"`; a surge, `1` or
`"25%"`) is a `json.Value` in the `k8s` package, so nine fields in seven
structs take anything, and `k8s.port(80)` is a function returning a
`json.Value`. Others waiting: a time stored as text, a UUID as a string, a
`Quantity` (`"500m"`), an enum stored as its name in a SQL column.

No hook exists today: derive treats only `Int`, `Float`, `Str`, `Bool` and the
format's own value as leaves, and recurses into everything else.

## The rule

A type names a **representation**: a type the format already converts.
Encoding converts the value to it, decoding converts back from it, and the
compiler-written conversion treats the type as a leaf that goes through the
two functions.

```
pub enum IntOrString {
    Int(Int),
    Str(Str),
}

@encode
pub fn int_or_string_value(x: IntOrString) -> json.Value {
    match x {
        Int(n) => json.Int(n),
        Str(s) => json.Str(s),
    }
}

@decode
pub fn int_or_string_from(v: json.Value) -> Result[IntOrString, Str] {
    match v {
        json.Int(n) => Ok(Int(n)),
        json.Str(s) => Ok(Str(s)),
        _ => Err("expected an integer or a string"),
    }
}
```

- `@encode` goes on a function `fn(T) -> R`; `@decode` on a function
  `fn(R) -> Result[T, Str]`. `T` is a struct or enum declared in the same
  module as both functions, and has at most one of each (E0129).
- `R` is any type the format converts: `Int`, `Str`, `Bytes`, `json.Value`,
  a struct, a list, another type with its own `@encode`. One pair serves every
  format whose leaves include `R`: a `Str` representation works in json, yaml
  and sql; a `json.Value` one in json and yaml (yaml already converts
  `json.Value`), and is E0212 in sql, naming the type and `R`.
- Encoding needs only `@encode`, decoding only `@decode`: a type with one is
  encoded (or decoded) through it and is E0212 the other way, with a note
  naming the missing attribute.
- The decode error is the function's `Str`, with the path where it happened
  added as for any decode error (`spec.ports[0].targetPort: expected an
  integer or a string`).
- The functions are ordinary: callable by name, checked as usual, `pub` when
  the type is used from another module (the conversion is written in the
  format's module, so it calls them as any module would; E0402 otherwise,
  pointing at the attribute).
- A representation that leads back to `T` (`@encode fn(T) -> List[T]`) is
  E0129: the conversion would never end.

## The k8s package

`dev/k8s/gen.lmn` writes `IntOrString` and its two functions into the
package, maps the `int-or-string` format to it, and keeps `k8s.port(80)` and
`k8s.port_name("http")` as constructors returning `IntOrString`
(`k8s.Int(80)` also works). Breaking for the package only: a field that took
`k8s.port(80)` still does; one that took `json.Int(80)` now takes
`k8s.Int(80)`. `examples/site_operator.lmn` keeps compiling.

## Considered

- **Methods** (`fn to_json(self) -> json.Value`): fine for encoding, but
  decoding has no value to call a method on, and Limen has no functions
  attached to a type. Methods per format would also triple the code for a
  type used in json and yaml.
- **An attribute naming the functions** (`@convert("to", "from")`): names as
  strings, which the attribute rules exclude (literal arguments only, never
  paths).
- **An untagged enum** (`@untagged` on `IntOrString`, decoding by trying
  each variant): covers intOrString and nothing else on the list (time,
  UUID, quantities need code).
- **Per-format hooks** (`@json_encode`, `@sql_encode`): more attributes for
  the same thing; a representation type already says which formats work.

## Cost

- Attributes: `@encode` and `@decode` on functions, no arguments, in both
  parsers; E0129 for the rules above.
- Checker: after checking, a table from `T` to its two functions, with the
  signature and module checks.
- Derive (both compilers): `coders` and sql's column path treat a type with
  a representation as a leaf that calls the function and then `R`'s coder (or
  the reverse), never cyclic.
- Formatter, GBNF, `doc` (shows the attribute), SPEC (Attributes, json,
  yaml, sql), ROADMAP; `k8s` regenerated.

## Open questions

1. Function attributes and a representation type (above), against methods
   or `@untagged` (proposed: the representation).
2. The decode error type: `Str` only (proposed), or also `dyn Error`.
3. Names: `@encode`/`@decode` (proposed), or `@to`/`@from`.
