# `if let`, `while let` and `let else`: design

Status: Accepted (2026-12-13), as proposed.

## Intent

A pattern that can fail can only be written in a `match`, so "do this when
it is a `Some((_, dep))`" takes a second arm, `_ => {}`, and two more levels
of indentation, and "take this out or leave" names everything twice.
`??`, `?` and `?.` already say the simple `Option` and `Result` cases. The
gap is enum variants, patterns inside patterns, list patterns, two patterns
where the second looks into the first, and loops that run while a pattern
matches.

## What the code says

Counted on the parsed trees of `src/std`, `selfhost`, `examples` and
`packages` at `33b9d0a`: 2,647 `match`es, 511 `while`s. "The other arm"
binds nothing and has no guard.

| What is written today | Count | Would be |
| --- | --- | --- |
| other arm is `()` or `{}` | 366 (std 60, selfhost 303, examples 3) | `if let` |
| ... of them, on a pattern other than `Some(x)` or `Ok(x)` | 143 | |
| ... of them, with a guard, or whose body is only an `if` | 76 | `if let P = e && cond` |
| other arm is `_ => value` | 419 | `if let ... else`, or `match` as now |
| other arm is an `if` or another two-armed `match` | 54 | `else if`, `else if let` |
| a `match` directly inside a `match`, both with the same other arm, or both with none | 58 | `if let P = a && let Q = b` |
| an `if` whose body is only such a `match` | 13 | `if cond && let P = e` |
| `let names = match e { P => names, _ => { leave } }` | 24 | `let P = e else { leave }` |
| the same on `Some(x)` or `Ok(x)` alone | 59 | `e ?? { leave }`, which exists (used 24 times) |
| `match e { P => { ... }, _ => { leave } }` as a statement | 32 (and 33 on `Some(x)` or `Ok(x)`) | often `let else` |
| a `while` that ends when a pattern fails | 8 | `while let` |

Most of this is compiler code, which matches on trees all day. The examples
have 3 of the 366, so for a small service the gain is real but modest.

## The forms

```
if let Some((_, dep)) = module_pkg.find(|x| x.0 == module) {
    libs.push(dep)
}

let kind = if let TList(el) = t && let PInt(k) = p.desc && k > 0 {
    Sized(el, k)
} else if let TMap(_, v) = t {
    Keyed(v)
} else {
    Other
}

while let Some(v) = jobs.recv() {
    sum = sum + v
}

let TFn(params, ret) = f.ty else { panic("not a function") }
let [name, url, rev] = line.split(" ") else {
    return Err("expected NAME URL REV")
}
```

### All three?

- **`if let`**: yes, by far the most used.
- **`let else`**: yes. 24 places say exactly this, and 32 more nest the rest
  of a function inside an arm to avoid it. `??` stays the way to say it for
  `Some(x)` and `Ok(x)` alone, and SPEC.md says so.
- **`while let`**: yes, on weaker numbers: 8 of 511. It is the loop SPEC.md
  itself shows for a channel (section 10, with a `more` flag today), and the
  one for `stdin.read_line()`, a stream's `read()?` and `pop()`. It is also
  almost free: the same conditions as `if let`. The alternative is to leave
  it out until programs ask.

### Conditions

A condition is one or more parts joined by `&&`. A part is an expression or
`let PATTERN = EXPR`.

- Parts run left to right and stop at the first that fails. A name a pattern
  binds is visible in the parts after it and in the body, not in `else`.
- `&& cond` is the guard. There is no `if let P = e if cond`.
- `EXPR` is what binds tighter than `&&`: `let x = a == b && c` is
  `(let x = a == b) && c`. `??`, `?` and arithmetic need no parentheses.
- `||` and `|>` beside a `let` at the condition's top are E0003, saying to
  parenthesise: `(a || b) && let P = e`, `let P = (a || b)`,
  `let P = (x |> f)`. With `||` the names would not always be bound.
- `let` is not an expression. `(let P = e)`, `!let`, `f(let P = e)` and a
  `let` in a `match` arm's guard are E0003.

Chains are the one part with a real alternative. One `let` first, then plain
conditions, is a `match` with a guard and needs nothing new; it covers 76 of
the 147 places that want `&&`. The other 71 want a second `let` or a
condition before it, and there the `else` is written twice today. Allowing
any mix is also the simpler rule to learn.

### `if let` is an expression

As `if` is: with an `else` both sides have one type; without, the body is
`()` (E0203). `else if let` and `else if` mix freely, and a ladder is a chain
for the nesting limit, as now.

### The `else` of a `let`

It is a block and it must leave: its end cannot be reached. The checker asks
this of the block as written. A block leaves when one of its statements, or
its last expression, is

- `return`, `break` or `continue`;
- a call of `panic`;
- an `if` with an `else`, an `if let` with an `else`, or a `match`, all of
  whose branches leave; or a block that leaves.

Otherwise it is an error of its own, at the block's closing brace: "the
`else` of a `let` must leave the block", with the note "end it with `return`,
`break`, `continue` or `panic(...)`". `break` outside a loop, `return` in a
group or a `defer` body keep their own errors (E0208, E0311, E0115). A
function that always panics does not count, since its type does not say so;
nor does `while true`.

The alternative is to ask the type checker, which gives a block that leaves
a type still unknown. That would also accept a generic call whose result is
not known, and a block giving a value of the right type, so it is not safe.

`else` may start a new line, as after `if`. The names are visible from the
next statement on, and not in the `else`. They are immutable, as every
pattern's are: `let mut P = e else` is E0003.

### Patterns

Every pattern of section 7, in all three forms, checked as a `match` arm is:
or-patterns, `as`, literals, nested, qualified.

**One that always matches** (`if let x = f()`, or a one-variant enum) is
allowed, with warning W0002: "this pattern always matches", and then "the
`else` never runs", "write `let`" or "this loop never ends by itself". It is
a warning because an unreachable arm is one. It catches the usual slip,
`if let none = x`. The alternative, an error, would break a program when an
enum loses a variant.

**`let` without `else`** takes any pattern too, if it covers its type.
`let Wrap(x) = w` works when `Wrap` is the only variant; `let Some(x) = o` is
E0204, "`let` does not cover `None`", with a fix that adds
`else { panic("unhandled") }`, as a `match`'s fix does. Today these are
"expected `=`, found `(`", and a list pattern has an E0003 of its own. The
alternative is to keep `let` to names, tuples and structs, and make the rest
E0003 pointing at `else`; then a one-variant enum has no form without a
warning. `for` and table tests do not change.

`let NAME = e` stays a plain variable whatever its case. With an `else`,
`let None = o else { ... }` reads `None` as the variant, as a pattern does.
A type annotation with an `else` is E0003.

## Parsing

- **In a condition**, `EXPR` is read as a condition is today: `{` starts the
  body, so a struct literal or a trailing closure needs parentheses, and the
  existing error says so. The pattern comes before `=`, so `Point { x, .. }`
  in it is never in doubt: `if let Point { x: 0, y } = p {` is fine.
- **In a `let else`**, nothing is restricted, because `else` ends the
  expression: `let Some(u) = users.find { |u| u.id == id } else { ... }`.
- `let P = if c { a } else { b }` gives that `else` to the `if`, as always.
  A `let` with an `else` of its own adds a second one. When the `let` then
  does not cover its type, E0204's note says the `else` belongs to the `if`.

Grammar:

```
cond  = cpart { "&&" cpart } ;          (* with no `let`, an expr_ns as before *)
cpart = "let" pattern "=" expr_ns | expr_ns ;   (* tighter than `&&` *)
"if" cond block [ "else" ( block | if ) ]
"while" cond block
"let" pattern "=" expr [ "else" block ]
```

## How it is built

**Approach picked.** The parser makes nodes of their own, so `fmt`, hover,
rename and coverage see what was written. They become `match` where
`let (a, b) = e` already becomes plain statements (`src/modules.ml`,
`selfhost/rename.lmn`). The type checker, capabilities, both code
generators and `eval` then see constructs they already have:

- `if let P = e && c { A } else { B }`: `match e { P if c => A, _ => B }`.
- Several `let`s without `else`: `match`es inside each other, `_ => ()`.
- Several with `else`: the same giving `Some(A)` or `None`, with one `match`
  around it that runs `B`. `B` is written once, whatever the length. Tried by
  hand in today's Limen, with `return` inside `A`: right results.
- `while let`: `while true { match e { P => body, _ => break } }`.
- `let P = e else { D }`: `let (a, b) = match e { P => (a, b), _ => D }`.

The made-up arms carry a mark, so W0002, E0203 and E0204 speak of the `let`
or the `if` and never of an arm nobody wrote.

**The alternatives.** Rewriting in the parser is less code, but `fmt` and the
language server would lose the source. A node kept to the IR avoids the
`Some(A)` step, but needs the checker, ownership, `hoist`, `free`, `caps` and
lowering taught twice, once per compiler. If the `Some(A)` step shows in a
benchmark, this is where to go, and nothing in the language changes.

## Lint

A new `limen lint` warning (L0006, if free): a two-armed `match` whose other
arm is `()` or `{}` and binds nothing, where the pattern binds something or
is not `_`: "this `match` is what `if let` says". Its fix writes
`if let P = e { ... }`, with a guard as `&& cond`, and parentheses where the
condition needs them. Likewise `let x = match e { P(x) => x, _ => { leave } }`
becomes `let else`, except on `Some(x)` or `Ok(x)` alone, where `let else`
would be the wrong advice next to `??`. As with L0004, a comment that would
be lost means no fix. `_ => value` is not reported: there a `match` reads as
well. `while let` is not either, at 8 places.

The alternative is no lint: nobody is wrong to write a `match`. For it: it
is how existing code, and models trained on it, learn the new form.

It would report about 390 places in this repository. They are not rewritten
in this PR, which would touch most files the other open branches touch;
`limen lint --fix` does it later, on its own.

## Codes

| Code | New meaning |
| --- | --- |
| next free E02xx (E0216 now) | the `else` of a `let` can reach its end |
| E0204 | also a `let` whose pattern does not cover its type |
| E0203 | also `if let` without `else` |
| W0002 | also a pattern in a condition or a `let else` that always matches |
| L0006 | a `match` that `if let` or `let else` would say |

Other branches are choosing codes too, so the numbers are settled against
`origin/main` when the code is written.

## Not in this

- A pattern as a `Bool`. 72 places say `match e { P => true, _ => false }`;
  `if let` does not help them. An `e is P` would, and would fit beside this.
- `let` in a `match` arm's guard.
- `for P in xs` skipping the items that do not match.
- Mutable bindings in patterns.

## Done when

Both compilers agree on the tree, formatting, checks, C and output; `eval`,
coverage, the language server (hover, definition, rename on the bound
names), MCP and `grammar/limen.gbnf` know the forms; each error above has a
test in both; SPEC.md (5, 6, 7, 10's channel loop, 15, 16, 17), `limen
explain` and ROADMAP.md are updated; and `dune build`, `test_limen.exe`,
`selfhost/check.sh` and `selfhost/bootstrap.sh` pass.
