# `mut` parameters everywhere: implementation plan

**Goal:** `mut` parameters in interface methods (`mut self` included, so
bounded and `dyn` values change in place), function types, closures and
foreign functions, in both compilers and both backends.

**Spec:** `docs/superpowers/specs/2026-12-03-mut-everywhere-design.md`.
Builds on `2026-11-23-mut-parameters.md`, whose machinery (`EMut`,
`param_muts`, `check_place`, E0213/E0214/E0215, `arg_cell`, `CallMut`,
`ByPlace`, by-ref C parameters) this reuses.

## Global constraints

- Every change in `src/` and `selfhost/`, both backends; messages identical
  (check.sh compares them); C identical from both compilers.
- Run from the worktree with `--root .`, outside Claude's sandbox:
  `dune build --root . && dune test --root .` (runs test_limen, check.sh and
  the bootstrap fixed point). Limen programs need `--no-sandbox` inside it.
- Nothing that builds today breaks: every new behaviour is reachable only
  from code writing `mut` where E0003 refused it, plus E0215's narrowing.
- Commits: no attribution, no emojis, British spelling, no em dashes.

## Representation (both compilers)

- AST: `TyMut of ty_expr` (`TyMut(TyExpr)`), only as a parameter of `TyFn`
  and as the type of a closure parameter (`|mut a: Acc|`; a `mut` closure
  parameter must have its type, E0003 otherwise). Interface declarations
  gain `if_mut_self : string list` (`mut_self: List[Str]`), the methods
  declared `fn m(mut self, ...)`; a `mut` non-self parameter uses `prm_mut`.
- Types: `TMut of ty` (`TMut(Ty)`), only inside a `TFn`'s parameters.
  `show` writes `mut T`; `children` is `[t]`; unify `TMut a, TMut b`
  unifies `a b`; a `TVar` never binds to a `TMut` and `TMut` against
  anything else is `Mismatch`. A function's type carries `TMut` for each
  `mut` parameter (so `bump: fn(mut Int)`); for a method, the receiver's
  flag stays in `param_muts` and is not in the value type.
- Interface method types `(ps, r)` carry `TMut` for `mut` parameters; a
  table `iface_mut_self` keyed `"I::m"` says which take `mut self`.

## Tasks

1. **Syntax.** Parsers drop the E0003 refusals for interface methods
   (`mut self` and parameters), foreign functions, function types and
   closures (keeping tests'); formatter, astdump/ast_print, GBNF. Tests:
   round trips; `|mut a| a` is E0003 "a `mut` closure parameter needs its
   type".
2. **Types and checker.** `TMut`; `fn_type` of a declaration puts `TMut` on
   `mut` parameters; E0215 only for `mut self` method values (and `push`,
   `remove`); calls of a callee whose type is a `TFn` (closure, function
   value, bound or `dyn` method) check each argument against its parameter:
   `TMut t` takes `EMut place` (place rules as for known calls, E0201 exact
   type), a plain parameter takes a plain argument (E0213 with the same
   messages and fixes, naming the callee as written); E0214 overlap over all
   `mut` places of such calls. `satisfies` compares `TMut` by unification
   and `mut self` through `iface_mut_self` (E0111 note: "its `m` takes
   `mut self`, but `I` declares `self`" and the reverse). A `mut self`
   interface method called on a bounded or `dyn` receiver: `check_place` on
   the receiver and the `EMut` rewrite, as for user methods. Closure
   parameters typed `TyMut t` bind as `mut` variables of type `t`, and the
   closure's type has `TMut t`. Foreign: a `mut` parameter of `Int`,
   `Int32`, `Float`, `Bool`, `Handle` or a foreign struct (E0330
   otherwise); a callback or `Kept` type with a `mut` parameter is E0330.
   Purity unchanged.
3. **Interpreter.** Closure calls, `dyn` and bound method calls and foreign
   calls take `arg_cell`s for `EMut` arguments, with write-backs under
   `Fun.protect`. A foreign `mut` argument is passed by address to a
   temporary and written back after the call (not after a cancelled
   blocking call).
4. **IR and C.** `CallClo` and `CallDyn` take `arg list` (`ByValue` /
   `ByPlace`); `CallC` takes its `mut` arguments as `ByPlace`. A lifted
   closure, a top-level function used as a value and a `dyn` method entry
   take `T*` for a `mut` parameter (by-ref vars, as `fn` items do). A `dyn`
   box gets a unique-making entry in its table (copy the box if shared) used
   before a `mut self` call, which passes `&box->value`. A foreign `mut`
   argument: C temporary of the C type, range check for `Int32`, call with
   its address, write back. Own/Pure/Hoist treat the new place arguments as
   `CallMut`'s. irdump/ir_print print them as `CallMut` does. Selfhost
   `eval` (IR interpreter) handles or refuses the new forms as it does
   `CallMut`.
5. **Tools and docs.** LSP hover/signatures, `limen doc`, GBNF and its
   check, TextMate test; SPEC sections 4, 5, 9, 11, 15, 16, 20; ROADMAP's
   `mut` section; `selfhost/tests` for every new form (parse, check, ir, c).
