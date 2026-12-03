# `mut` parameters everywhere a parameter is: design note

Status: Accepted (2026-12-03), with every open question settled as proposed. Follows `mut` parameters (0.8, plan
`2026-11-23-mut-parameters.md`), which left out interface methods (and so
`dyn` values), foreign functions, function types and closures (SPEC.md
section 20, E0003).

## Intent

A `mut` parameter lets one call change one place its caller names, with no
stored reference. Today only `fn` items and methods have them, so three
things that are ordinary elsewhere can't be said:

- An interface whose methods change their receiver or an argument: a
  `Writer` with `fn write(mut self, b: Bytes)`, a cache with
  `fn put(mut self, k: Str, v: Str)`. `kube.Client`'s request methods are
  `mut self` since 0.8.5, so no interface (and no fake in a test) can stand
  for a client.
- A callback that changes the caller's state: `fn each(xs, f: fn(mut Acc,
  Int))`, and so a function with a `mut` parameter used as a value (E0215).
- A C function that reads and writes a value the caller holds (`T *` in and
  out): only `Out[T]` exists, which C writes and Limen returns.

## The rule

One sentence covers all of it: **wherever a parameter is declared, it can be
`mut`, and wherever a call passes it, the argument is `mut place`.** Every
rule of 0.8 still holds at each call (root `mut`, E0205; exact type, E0201;
marker matches, E0213; no overlap, E0214; no default, E0123; not on `main`
or tests). What is new is only which callees can have one.

### Interface methods, bounds and `dyn`

```
interface Sink {
    fn write(mut self, s: Str)
    fn count(self, mut n: Int)
}
```

- A method satisfies an interface method only if its `mut` markers are the
  same, `self` included (E0111, with a note naming the parameter). Today a
  `mut self` method never satisfies one; after this it satisfies exactly the
  methods declared `mut self`.
- A bounded value, `fn f[T: Sink](mut t: T)`, calls `t.write("x")` as any
  `mut self` method: `t` must be a `mut` place. Code is generated per type,
  so this is the 0.8 call.
- A `dyn Sink` value calls `d.write("x")` the same way, `d` a `mut` place.
  Natively the box is made unique first (copied if another value shares
  it, as a list is before `push`), then the method gets a pointer to the
  value inside, so a `dyn` held once is changed in place. The interpreter
  passes a cell and writes it back, as for a field today.
- Built-in methods that change their receiver (`push`, `remove`) do not
  satisfy interface methods; built-in types still satisfy interfaces through
  their other methods.

### Function types and closures

```
fn each(xs: List[Int], mut acc: Acc, f: fn(mut Acc, Int)) {
    for x in xs {
        f(mut acc, x)
    }
}

each(xs, mut total, |mut a: Acc, x: Int| a.sum = a.sum + x)
```

- A function type's parameter can be `mut`: `fn(mut Acc, Int)`. It is a
  different type from `fn(Acc, Int)`; neither converts to the other.
- A closure parameter can be `mut`, written with its type (`|mut a: Acc|`).
  Inside, it is a `mut` variable for the call, as in a function; captured
  variables still cannot be assigned (E0205).
- A function with `mut` parameters is a value of that type: `let g = bump`
  has type `fn(mut Int)`, so E0215 goes away for functions and for methods
  whose `mut` parameters are other than `self`. It stays for a `mut self`
  method used as a value (`b.add`), which would change a copy, and for
  `push` and `remove`.
- A type parameter is never `mut`: `mut` marks a parameter, not a type, so
  `xs.map(bump)` is E0201 (`fn(mut Int)` is not `fn(T) -> U`).
- Purity: a parameter `f: fn(mut T)` is a callback like any other; calling
  it changes only the place the call marks, so "pure if f is" is unchanged.

### Foreign functions

```
foreign "c" {
    fn frexp(x: Float, mut exp: Int32) -> Float
}

let mut e = 0
let m = frexp(f, 8.0, mut e)     // m = 0.5, e = 4
```

- A `mut` parameter of `Int`, `Int32`, `Float`, `Bool`, `Handle` or a C
  struct is `T *` in C: C reads the current value and may write a new one.
  `Out[T]` stays for values C only writes (it needs no place).
- Both backends copy the place into a C temporary, pass its address, and
  write it back when the call returns (an `Int32` is range-checked going in,
  as an argument is). A blocking call that is cancelled never writes back:
  its temporary is freed after C returns, as an `Out` is.
- Not `Str` or `Bytes`: a C function that fills a buffer gets the mutable
  byte buffer of the fifth change in this series (it crosses as `void *`
  that C may write), not `mut Bytes`.
- Callbacks (`fn(...)` and `Kept[fn(...)]` parameters of foreign functions)
  do not take `mut` parameters (E0330): C would have to pass a pointer into
  memory it owns.

## Cost

- Types: a function type's parameters carry a `mut` flag in both compilers
  (`TFn` gains it; `show` writes `fn(mut Int)`), and unification compares
  flags.
- Parser: drop four E0003 refusals (interface methods, foreign functions,
  function types, closures); keep tests'.
- Checker: interface satisfaction compares flags; method calls through
  bounds and `dyn` get the 0.8 place checks; closure and function-value calls
  check markers against the callee's type instead of refusing every `mut`
  (E0213's "this callee has none" stays for built-ins and variants); E0215
  narrows to `mut self` method values.
- Interpreter: closure, `dyn` and foreign calls take cells as known calls do.
- IR: `CallClo` and `CallDyn` take `arg`s (value or place); `CallC` takes
  places for `mut` parameters. C: a closure's lifted function and a `dyn`
  method's entry take `T *` for a `mut` parameter; a `dyn` box gets a
  "make unique" entry for `mut self`.
- Own, Pure, Hoist: the new call forms are treated as `CallMut` is.
- Formatter, language server, GBNF, `doc`, SPEC (sections 4, 9, 11, 15, 16,
  20), ROADMAP.

## Not changing

- Limen still never stores a reference: a `mut` parameter of a closure lives
  for one call; a closure cannot capture a caller's place.
- `|>` still cannot pass `mut`.
- Tests still take no `mut` parameters.

## Open questions

1. `mut self` in interfaces, so `dyn` values change in place (proposed: yes;
   without it the motivating `Writer` and kube-client cases stay out).
2. A method without `mut` satisfying an interface method with one, or a
   `fn(Int)` passed where `fn(mut Int)` is expected (proposed: no, markers
   match exactly, as types do; it can be relaxed later without breaking
   anything).
3. Foreign `mut` parameters in this change, or left until the byte buffer
   (proposed: now, for scalars and C structs; buffers with the fifth change).
