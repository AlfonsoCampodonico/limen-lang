# Custom conversions: implementation plan

**Goal:** `@encode fn(T) -> R` and `@decode fn(R) -> Result[T, Str]` make the
compiler-written json, yaml and sql conversions treat `T` as a leaf that
goes through `R`; the `k8s` package's int-or-string fields become a typed
`IntOrString`.

**Spec:** `docs/superpowers/specs/2026-12-03-custom-conversions-design.md`.

## Global constraints

As in `2026-12-03-mut-everywhere.md`: both compilers, identical messages
and C; `dune build --root .`, `dune test --root .`, and `DUNE_ROOT=$PWD sh
selfhost/check.sh` and `selfhost/bootstrap.sh` (dune test runs neither), all
outside Claude's sandbox; no attribution in commits.

## Tasks

1. **Attributes.** `@encode` and `@decode`, no arguments, only on a
   top-level function (not a method, not in a foreign block): E0126
   elsewhere, E0128 with arguments. Both parsers keep them on the function
   declaration (`fn_encode`/`fn_decode` flags, or one `fn_convert` option);
   formatter, astdump/ast_print, GBNF, `doc`.
2. **Checker (E0129).** After signatures are known, for each attributed
   function: `@encode` has exactly one parameter, of a struct or enum `T`
   declared in the same module, and a result `R` that is not `T`;
   `@decode` has one parameter `R` and result `Result[T, Str]`. At most one
   of each per `T`; when both exist their `R` is the same type. Generic `T`:
   the functions are generic in the same parameters
   (`@encode fn f[A](x: Box[A]) -> List[A]`), or E0129 if that is more than
   a few lines: decide, and say which in SPEC. Results go to a table
   `conversions : T name -> (encode fn option, decode fn option, R)` the
   derive pass reads (OCaml: from the checked items; selfhost: `Cx`).
   A function used from the format module must be reachable: in a module,
   `pub` (E0402 at the attribute otherwise).
3. **Derive, both compilers.** In `coders` (json/yaml) and the sql column
   path: a type with a conversion is a leaf with `kids = []`. Encode calls
   the encode function then `R`'s encoder; decode calls `R`'s decoder then
   the decode function, wrapping an `Err(msg)` with the decode path as other
   decode errors are. A missing direction is E0212 with a note naming the
   attribute to add. `R` the format can't convert is E0212 naming `T` and
   `R`. A representation that reaches `T` again through `R` is E0129.
4. **k8s.** `dev/k8s/gen.lmn` emits `IntOrString { Int(Int), Str(Str) }`
   with its two functions (`R = json.Value`), maps `format: int-or-string`
   to it, and keeps `port(n)`/`port_name(s)` returning it; regenerate
   `packages/k8s/k8s.lmn`; update `examples/site_operator.lmn` and the kind
   test if they use `json.Value` for these fields.
5. **Tests and docs.** Run tests in both backends: round trip of a struct
   holding the type (json, yaml, sql with `R = Str`), the k8s port in a
   Service, decode errors with paths, each E0129/E0212 case;
   `selfhost/tests/check`, `ir`, `c` files. SPEC: Attributes table, json,
   yaml, sql sections, error table (E0129). ROADMAP: "Kubernetes, next"
   typed `intOrString` done.
