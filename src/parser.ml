(* Recursive-descent parser with Pratt-style binary expressions.

   Newline rule: a newline ends an expression unless the next line starts
   with `.` (method chains). So `f\n(x)` is two statements, not a call. *)
open Ast
open Lexer

type st = { toks : tokens; mutable pos : int; file : string; mutable depth : int; src : string (* the file's text, for a field's key *) }

(* How deep expressions, types and patterns may nest. [depth] counts the
   operands, types and patterns being parsed inside one another (brackets,
   blocks, unary operators, interpolations): past [max_depth] the program
   is refused (E0010) rather than overflow the stack or take quadratic time
   in this parser and the passes after it. A chain (`a + b + c`,
   `x.f().g()`, `else if`) is not nesting: its operands are parsed at the
   chain's own depth. *)
let max_depth = 256

(* How long a chain may be: the links of one chain of operators, of calls,
   fields and indexes, or of `else if`s. A chain is parsed with a loop, but
   the passes after it (the self-hosted compiler's checker on a pipeline,
   which becomes calls inside calls) still recurse once per link, so past
   [max_chain] the program is refused (E0011). *)
let max_chain = 50000

(* The token at [st.pos], its kind and whether a newline came before it,
   read without building a token. *)
let cur st = st.toks.toks.(st.pos)
let cur_nl st = nl_before st.toks st.pos
let tok_at st i = st.toks.toks.(min i (st.toks.count - 1))
let next st = tok_at st (st.pos + 1)
let peek st = token st.toks st.pos
let cur_span st = span st.toks st.pos
let skip st = match cur st with EOF -> () | _ -> st.pos <- st.pos + 1

let advance st =
  let t = peek st in
  skip st;
  t

let enter st =
  st.depth <- st.depth + 1;
  if st.depth > max_depth then
    raise
      (Diag.Fatal
         (Diag.make "E0010" (span st.toks st.pos)
            ~notes:[ "name a part with `let` and use the name, or split it into functions" ]
            (Printf.sprintf "nested more than %d deep" max_depth)))

let leave st n = st.depth <- st.depth - n

(* One more link of a chain that already has [links], at the token being
   looked at. *)
let link st links =
  if links >= max_chain then
    raise
      (Diag.Fatal
         (Diag.make "E0011" (span st.toks st.pos)
            ~notes:[ "name a part with `let` and use the name, or split it into functions" ]
            (Printf.sprintf "a chain of more than %d links" max_chain)));
  links + 1

let fail (t : token) expected =
  raise
    (Diag.Fatal
       (Diag.make "E0003" t.span (Printf.sprintf "expected %s, found %s" expected (describe t.tok))))

let sym_is tok s = match tok with SYM t -> String.equal t s | _ -> false
let is_sym st s = match cur st with SYM t -> String.equal t s | _ -> false
let is_kw st s = match cur st with KW t -> String.equal t s | _ -> false
let accept_sym st s = if is_sym st s then (skip st; true) else false
let expect_sym st s = if is_sym st s then advance st else fail (peek st) (Printf.sprintf "`%s`" s)
let expect_kw st s = if is_kw st s then advance st else fail (peek st) (Printf.sprintf "`%s`" s)

(* [expect_sym] and [expect_kw] for when the token itself is not needed *)
let need_sym st s = if is_sym st s then skip st else ignore (fail (peek st) (Printf.sprintf "`%s`" s))
let need_kw st s = if is_kw st s then skip st else ignore (fail (peek st) (Printf.sprintf "`%s`" s))

let expect_ident st =
  match cur st with
  | IDENT s ->
    let sp = span st.toks st.pos in
    skip st;
    (s, sp)
  | KW k ->
    raise
      (Diag.Fatal
         (Diag.make ~notes:[ "keywords cannot be used as names; pick another name, for example `" ^ k ^ "s` or `my_" ^ k ^ "`" ]
            "E0003" (peek st).span
            (Printf.sprintf "expected a name, found keyword `%s`" k)))
  | _ -> fail (peek st) "a name"

let last_span st = span st.toks (max 0 (st.pos - 1))
let merge = Span.merge
let is_upper s = s <> "" && s.[0] >= 'A' && s.[0] <= 'Z'
let mk d sp = { edesc = d; espan = sp; ety = Types.TErr; einst = []; ecallee = None }

(* Where a parameter cannot be `mut`: report a `mut` ahead with [msg]. *)
let refuse_mut st msg = if is_kw st "mut" then raise (Diag.Fatal (Diag.make "E0003" (peek st).span msg))

(* Comma-separated list up to [close]; a newline also separates items. *)

(* names for the value inside an Option in `a?.b`; reset per file so a
   formatted file parses to the same tree *)
let safe_count = ref 0

(* What `let` and `for` can take apart: names and `_`, in tuples and struct
   patterns, as deep as they like. *)
let rec irrefutable_tuple (p : pat) =
  match p.pdesc with
  | PBind _ | PWild -> true
  | PTuple ps -> List.for_all irrefutable_tuple ps
  | PStruct (_, _, fs, _) -> List.for_all (fun (_, _, q) -> irrefutable_tuple q) fs
  | _ -> false

(* Whether a struct pattern starts [k] tokens after the current one:
   `Point {` or `geo.Point {`. *)
let struct_pat_ahead ?(k = 0) st =
  let at i = tok_at st (st.pos + k + i) in
  match (at 0, at 1) with
  | IDENT v, SYM "{" -> is_upper v
  | IDENT _, SYM "." -> ( match (at 2, at 3) with IDENT v, SYM "{" -> is_upper v | _ -> false)
  | _ -> false

(* Whether what follows `let` is a pattern, not just a name: `(a, b)`,
   `Point { x, .. }`, `Some(x)`, `Shape.Dot`, `[a, b]`, `0`, `A | B`,
   `x as y`. *)
let pattern_ahead st =
  struct_pat_ahead st
  ||
  match cur st with
  | SYM ("(" | "[" | "-") | INT _ | STR _ | KW ("true" | "false") -> true
  | IDENT n -> (
    match (next st, tok_at st (st.pos + 2)) with
    | SYM "(", _ -> is_upper n
    | SYM ".", IDENT v -> is_upper v
    | SYM "|", _ | IDENT "as", _ -> true
    | _ -> false)
  | _ -> false

let comma_list st close f =
  let rec go acc =
    if accept_sym st close then List.rev acc
    else begin
      let x = f st in
      if accept_sym st "," then go (x :: acc)
      else if accept_sym st close then List.rev (x :: acc)
      else if cur_nl st then go (x :: acc)
      else fail (peek st) (Printf.sprintf "`,` or `%s`" close)
    end
  in
  go []

let rec parse_type st : ty_expr =
  enter st;
  let ty = parse_type1 st in
  leave st 1;
  ty

and parse_type1 st : ty_expr =
  let t = peek st in
  match t.tok with
  | KW "dyn" ->
    (* `dyn Shape` is written in the AST as `dyn[Shape]`, `dyn Container[Int]` as `dyn[Container[Int]]` *)
    skip st;
    let a, asp = expect_ident st in
    let name, nsp =
      if is_sym st "." then begin
        skip st;
        let b, bsp = expect_ident st in
        (a ^ "." ^ b, merge asp bsp)
      end
      else (a, asp)
    in
    let args, nsp =
      if is_sym st "[" && not (cur_nl st) then begin
        skip st;
        let args = comma_list st "]" parse_type in
        (args, merge nsp (last_span st))
      end
      else ([], nsp)
    in
    { tdesc = TyName ("dyn", [ { tdesc = TyName (name, args); tspan = nsp } ]); tspan = merge t.span nsp }
  | SYM "(" ->
    skip st;
    if is_sym st ")" then
      let r = advance st in
      { tdesc = TyUnit; tspan = merge t.span r.span }
    else begin
      (* `(A, B)` is a tuple type; `(A)` is just A *)
      let ts = comma_list st ")" parse_type in
      let sp = merge t.span (last_span st) in
      match ts with
      | [ one ] -> { one with tspan = sp }
      | _ -> { tdesc = TyName (tuple_name (List.length ts), ts); tspan = sp }
    end
  | KW "fn" ->
    skip st;
    need_sym st "(";
    let ps =
      comma_list st ")" (fun st ->
          if is_kw st "mut" then begin
            let m = advance st in
            let t = parse_type st in
            { tdesc = TyMut t; tspan = merge m.span t.tspan }
          end
          else parse_type st)
    in
    (* `fn(A)` returns nothing, as a function declared without `->` does:
       its result is `()`, with an empty span after the `)` so the
       formatter writes it back the way it was written *)
    if accept_sym st "->" then
      let r = parse_type st in
      { tdesc = TyFn (ps, r); tspan = merge t.span r.tspan }
    else
      let close = last_span st in
      { tdesc = TyFn (ps, { tdesc = TyUnit; tspan = { close with lo = close.hi } }); tspan = merge t.span close }
  | INT n ->
    skip st;
    { tdesc = TyInt (if n > Int64.of_int max_int then max_int else Int64.to_int n); tspan = t.span }
  | IDENT n0 ->
    skip st;
    (* a type from another module: `json.Value` *)
    let n =
      if is_sym st "." then begin
        skip st;
        let m, _ = expect_ident st in
        n0 ^ "." ^ m
      end
      else n0
    in
    if is_sym st "[" && not (cur_nl st) then begin
      skip st;
      let args = comma_list st "]" parse_type in
      { tdesc = TyName (n, args); tspan = merge t.span (last_span st) }
    end
    else { tdesc = TyName (n, []); tspan = merge t.span (last_span st) }
  | _ -> fail t "a type"

(* Precedence levels are doubled so a range fits between comparison and
   arithmetic: `0..<n + 1` is `0..<(n + 1)`. *)
let binop_of = function
  | SYM "||" -> Some (2, Or)
  | SYM "&&" -> Some (4, And)
  | SYM "==" -> Some (6, Eq)
  | SYM "!=" -> Some (6, Ne)
  | SYM "<" -> Some (8, Lt)
  | SYM "<=" -> Some (8, Le)
  | SYM ">" -> Some (8, Gt)
  | SYM ">=" -> Some (8, Ge)
  | SYM "..<" -> Some (9, Range)
  | SYM "+" -> Some (10, Add)
  | SYM "-" -> Some (10, Sub)
  | SYM "*" -> Some (12, Mul)
  | SYM "/" -> Some (12, Div)
  | SYM "%" -> Some (12, Mod)
  (* as in Go: `|` and `^` with `+`, `&` and the shifts with `*`, so
     `x & mask == 0` is `(x & mask) == 0` *)
  | SYM "|" -> Some (10, BitOr)
  | SYM "^" -> Some (10, BitXor)
  | SYM "&" -> Some (12, BitAnd)
  | SYM "<<" -> Some (12, Shl)
  | SYM ">>" -> Some (12, Shr)
  (* tighter than arithmetic: `m.get(k) ?? 0 + 1` is `(m.get(k) ?? 0) + 1` *)
  | SYM "??" -> Some (14, Else)
  | _ -> None

(* [ns] = "no struct literal": set in `if`/`while`/`for`/`match` heads so that
   `if x == y {` does not parse `y { ... }` as a struct literal. *)
let rec parse_expr st = parse_bin st false 0
and parse_expr_ns st = parse_bin st true 0

(* `|>` is the loosest binary operator (level 1, left-associative) and may
   start a line, so a pipeline can be written one step per line. *)
and parse_bin st ns minp =
  let lhs = ref (parse_unary st ns) in
  let go = ref true and links = ref 0 in
  while !go do
    let tok = cur st in
    match if sym_is tok "|>" then None else if cur_nl st then None else binop_of tok with
    | _ when sym_is tok "|>" && minp < 1 ->
      links := link st !links;
      skip st;
      let rhs = parse_bin st ns 1 in
      if pipe_call !lhs rhs = None then
        raise
          (Diag.Fatal
             (Diag.make "E0003" rhs.espan
                ~notes:[ "`x |> f(a)` means `f(x, a)`: the value goes in as the first argument" ]
                "the right side of `|>` must be a function or a call, as in `x |> f`, `x |> f(a)` or `x |> list.map(g)`"));
      lhs := mk (EPipe (!lhs, rhs)) (merge (!lhs).espan rhs.espan)
    (* `a && let P = e`: the condition goes on (parse_cond) *)
    | Some (_, And) when ns && next st = KW "let" -> go := false
    | Some (p, op) when p > minp ->
      links := link st !links;
      skip st;
      let rhs = parse_bin st ns p in
      lhs := mk (EBin (op, !lhs, rhs)) (merge (!lhs).espan rhs.espan)
    | _ -> go := false
  done;
  !lhs

and parse_unary st ns =
  enter st;
  let e = parse_unary1 st ns in
  leave st 1;
  e

and parse_unary1 st ns =
  match cur st with
  | SYM "-" ->
    let sp = cur_span st in
    skip st;
    let e = parse_unary st ns in
    mk (EUn (Neg, e)) (merge sp e.espan)
  | SYM "!" ->
    let sp = cur_span st in
    skip st;
    let e = parse_unary st ns in
    mk (EUn (Not, e)) (merge sp e.espan)
  | SYM "~" ->
    let sp = cur_span st in
    skip st;
    let e = parse_unary st ns in
    mk (EUn (BitNot, e)) (merge sp e.espan)
  | _ -> parse_postfix st ns (parse_primary st ns)

(* [in_safe]: parsing the rest of a `?.` chain, which takes every postfix
   operation up to a `?` (that one applies to the whole chain). *)
and parse_postfix ?(in_safe = false) ?(links = 0) st ns e =
  let nl = cur_nl st in
  match cur st with
  | SYM "(" when not nl ->
    let links = link st links in
    skip st;
    let args = call_args st ns in
    parse_postfix ~in_safe ~links st ns (mk (ECall (e, args)) (merge e.espan (last_span st)))
  | SYM "{" when (not nl) && (match e.edesc with EVar n -> not (is_upper n) | _ -> false) && starts_trailing st ns ->
    let links = link st links in
    (* `catch { ... }`: a trailing closure and no parentheses *)
    let args = trailing_closure st ns in
    parse_postfix ~in_safe ~links st ns (mk (ECall (e, args)) (merge e.espan (last_span st)))
  | SYM "[" when not nl ->
    let links = link st links in
    skip st;
    let i = parse_expr st in
    let r = expect_sym st "]" in
    parse_postfix ~in_safe ~links st ns (mk (EIndex (e, i)) (merge e.espan r.span))
  | SYM "." ->
    let links = link st links in
    skip st;
    parse_postfix ~in_safe ~links st ns (parse_member st ns e)
  | SYM "?." ->
    let links = link st links in
    (* safe navigation: the rest of the chain runs on the value inside the
       Option, and None short-circuits all of it *)
    let sp = cur_span st in
    skip st;
    incr safe_count;
    let x = Printf.sprintf "safe$%d" !safe_count in
    let hole = mk (EVar x) sp in
    let rest = parse_postfix ~in_safe:true st ns (parse_member st ns hole) in
    let node = mk (ESafe (e, x, rest, false)) (merge e.espan rest.espan) in
    if in_safe then node else parse_postfix ~in_safe ~links st ns node
  | SYM "?" when (not nl) && not in_safe -> (
    let links = link st links in
    let sp = cur_span st in
    skip st;
    (* `x? "reading config"`: a string on the same line adds context to the error *)
    match cur st with
    | STR _ when not (cur_nl st) ->
      let c = parse_primary st ns in
      parse_postfix ~in_safe ~links st ns (mk (ETry (e, Some c)) (merge e.espan c.espan))
    | _ -> parse_postfix ~in_safe ~links st ns (mk (ETry (e, None)) (merge e.espan sp)))
  | _ -> e

(* `.name`, `.name(args)` or `.0` after the dot *)
and parse_member st ns e =
  match cur st with
  | INT k ->
    let it = advance st in
    mk (EField (e, Int64.to_string k, it.span)) (merge e.espan it.span)
  | _ ->
    let name, nsp = expect_ident st in
    if is_sym st "(" && not (cur_nl st) then begin
      skip st;
      let args = call_args st ns in
      mk (EMethod (e, name, nsp, args)) (merge e.espan (last_span st))
    end
    else if is_sym st "{" && (not (cur_nl st)) && starts_trailing st ns then begin
      (* `items.each { |x| ... }` *)
      let args = trailing_closure st ns in
      mk (EMethod (e, name, nsp, args)) (merge e.espan (last_span st))
    end
    else mk (EField (e, name, nsp)) (merge e.espan nsp)

(* The arguments of a call whose `(` has been read, with a trailing closure
   after the `)` if there is one. *)
and call_args st ns =
  let args = comma_list st ")" parse_arg in
  match trailing_closure st ns with [] -> args | closure -> args @ closure

(* A call argument: an expression, or `name: expression` naming the
   parameter it is for; either may be `mut place`, for a `mut` parameter. *)
and parse_arg st =
  match (cur st, next st) with
  | IDENT n, SYM ":" ->
    let t = advance st in
    skip st;
    let v = parse_mut_arg st in
    mk (ENamed (n, t.span, v)) (merge t.span v.espan)
  | _ -> parse_mut_arg st

and parse_mut_arg st =
  if is_kw st "mut" then begin
    let m = advance st in
    let place = parse_expr st in
    mk (EMut place) (merge m.span place.espan)
  end
  else parse_expr st

(* Is the `{` ahead the start of a trailing closure? Not in the head of an
   `if`, `while`, `for`, `match` or group deadline, where `{` opens the body;
   there a closure goes inside the parentheses. A body that starts with
   closure parameters is reported, since that is a trailing closure written
   where it cannot go. *)
and starts_trailing st ns =
  if not ns then true
  else begin
    (match next st with
     | SYM "|" | SYM "||" ->
       raise
         (Diag.Fatal
            (Diag.make "E0003" (peek st).span
               ~notes:[ "in the head of `if`, `while`, `for` and `match`, `{` starts the body; pass the closure in parentheses, as in `xs.filter(|x| x > 0)`, or wrap the whole condition in parentheses" ]
               "a trailing closure cannot be used in a condition"))
     | _ -> ());
    false
  end

(* A closure parameter: `x`, `x: T`, or `mut x: T`, whose type is then
   `TyMut T` (a `mut` one must say its type). *)
and closure_param st =
  let m = if is_kw st "mut" then Some (advance st) else None in
  let n, sp = expect_ident st in
  match m with
  | Some mt ->
    if not (is_sym st ":") then raise (Diag.Fatal (Diag.make "E0003" (merge mt.span sp) "a `mut` closure parameter needs its type"));
    skip st;
    let t = parse_type st in
    (n, Some { tdesc = TyMut t; tspan = merge mt.span t.tspan }, sp)
  | None ->
    let ty = if accept_sym st ":" then Some (parse_type st) else None in
    (n, ty, sp)

(* `f(a) { |x| ... }`: a closure written after the call's parentheses, passed
   as its last argument. [] when there is none. *)
and trailing_closure st ns =
  if is_sym st "{" && (not (cur_nl st)) && starts_trailing st ns then begin
    let lb = advance st in
    let params =
      match cur st with
      | SYM "||" -> skip st; []
      | SYM "|" ->
        skip st;
        comma_list st "|" closure_param
      | _ -> []
    in
    let b = parse_block_body st lb in
    [ mk (EClosure (params, mk (EBlock b) b.bspan)) b.bspan ]
  end
  else []

and parse_primary st ns =
  let sp = cur_span st in
  match cur st with
  | INT n -> skip st; mk (EInt n) sp
  | FLOAT f -> skip st; mk (EFloat f) sp
  | KW "true" -> skip st; mk (EBool true) sp
  | KW "false" -> skip st; mk (EBool false) sp
  | STR parts ->
    skip st;
    mk (EStr (List.map (str_part st) parts)) sp
  | IDENT name when (match next st with STR _ -> (span st.toks (st.pos + 1)).lo = sp.hi | _ -> false) ->
    (* a tagged string, `sql"... {id}"`: a call of the tag with the text
       and the values, as `sql(lit.template$())`; the checker makes the
       argument a `Template` (check.ml, fill_template), and the loader
       calls a module's `tag` when the name is a module's *)
    skip st;
    let ssp = cur_span st in
    let parts = match cur st with STR p -> p | _ -> [] in
    skip st;
    let lit = mk (EStr (List.map (str_part st) parts)) ssp in
    mk (ECall (mk (EVar name) sp, [ mk (EMethod (lit, "template$", ssp, [])) ssp ])) (merge sp ssp)
  | IDENT name ->
    skip st;
    if (not ns) && is_upper name && is_sym st "{" then parse_struct_lit st name sp
    else if (not ns) && is_sym st "." && (match next st with IDENT b -> is_upper b | _ -> false) && sym_is (tok_at st (st.pos + 2)) "{"
            && not (nl_before st.toks (min (st.pos + 1) (st.toks.count - 1))) then begin
      (* a struct from another module: `json.Field { ... }` *)
      skip st;
      let b, bsp = expect_ident st in
      parse_struct_lit st (name ^ "." ^ b) (merge sp bsp)
    end
    else mk (EVar name) sp
  | SYM "(" ->
    skip st;
    if is_sym st ")" then
      let r = advance st in
      mk EUnit (merge sp r.span)
    else
      let e = parse_expr st in
      if is_sym st "," then begin
        (* a tuple: `(a, b)` *)
        skip st;
        let rest = comma_list st ")" parse_expr in
        let es = e :: rest in
        let whole = merge sp (last_span st) in
        mk (EStruct (tuple_name (List.length es), sp, List.mapi (fun i x -> (string_of_int i, x.espan, x)) es)) whole
      end
      else
        let r = expect_sym st ")" in
        { e with espan = merge sp r.span }
  | SYM "[" ->
    skip st;
    let es = comma_list st "]" parse_expr in
    mk (EList es) (merge sp (last_span st))
  | SYM "{" when is_with_lit st -> parse_with st
  | SYM "{" ->
    let b = parse_block st in
    mk (EBlock b) b.bspan
  | KW "if" -> parse_if st
  | KW "match" -> parse_match st
  | KW "select" -> parse_select st
  | SYM "|" ->
    skip st;
    let params =
      comma_list st "|" closure_param
    in
    let body = parse_expr st in
    mk (EClosure (params, body)) (merge sp body.espan)
  | SYM "||" ->
    skip st;
    let body = parse_expr st in
    mk (EClosure ([], body)) (merge sp body.espan)
  | KW "group" ->
    skip st;
    let name, _ = expect_ident st in
    let interleaved = match cur st with IDENT "interleaved" -> skip st; true | _ -> false in
    let until =
      match cur st with
      | IDENT "until" -> (
        skip st;
        let d = parse_expr_ns st in
        match d.edesc with
        | EMethod (clk, "after", _, [ ms ]) -> Some (UAfter (clk, ms))
        | EMethod (ch, "recv", _, []) -> Some (URecv ch)
        | _ -> raise (Diag.Fatal (Diag.make "E0003" d.espan "a group stops at a deadline, `group g until clock.after(ms) { ... }`, or when a channel closes or gives a value, `group g until stop.recv() { ... }`")))
      | _ -> None
    in
    let b = parse_block st in
    mk (EGroup (name, interleaved, until, b)) (merge sp b.bspan)
  | KW "let" ->
    raise
      (Diag.Fatal
         (Diag.make "E0003" sp "expected an expression, found keyword `let`"
            ~notes:[ "`let PATTERN = EXPR` goes at the top of the condition of an `if` or a `while`, joined to the rest by `&&`" ]))
  | _ -> fail (peek st) "an expression"

and str_part st = function
  | Lit s -> SPLit s
  | Interp (src, off) -> (
    (* `{total:.2}`: the code, then a format spec (src/fmtspec.ml) *)
    let code, spec = match Fmtspec.split src with Some (c, s) -> (c, Some s) | None -> (src, None) in
    if spec <> None && String.trim code = "" then
      raise (Diag.Fatal (Diag.make "E0007" { Span.file = st.file; lo = off; hi = off + String.length code } "empty interpolation before the format spec"));
    let toks = Lexer.lex ~base:off st.file code in
    let sub = { toks; pos = 0; file = st.file; depth = st.depth; src = st.src } in
    let e = parse_expr sub in
    if cur sub <> EOF then fail (peek sub) (if spec = None then "`}` to close the interpolation" else "`:` and a format spec, or `}`");
    match spec with
    | None -> SPExpr e
    | Some (text, at) ->
      let ssp = { Span.file = st.file; lo = off + at; hi = off + at + String.length text } in
      (match Fmtspec.parse text with
       | Ok _ -> ()
       | Error msg -> raise (Diag.Fatal (Diag.make "E0150" ssp msg ~notes:[ Fmtspec.forms ])));
      SPExpr (mk (EMethod (e, "fmt$", ssp, [ mk (EStr [ SPLit text ]) ssp ])) (Span.merge e.espan ssp)))

(* At a `{`: is this `{ base with field: ... }` rather than a block? It is
   when `with` follows the base on the first line, outside any brackets, and
   is followed by a field: `with x:`, `with x,` or `with x }`. *)
and is_with_lit st =
  let n = st.toks.count in
  let rec scan i depth =
    if i >= n then false
    else
      if depth = 0 && nl_before st.toks i && i > st.pos + 1 then false
      else
        match st.toks.toks.(i) with
        | EOF -> false
        | SYM ("(" | "[" | "{") -> scan (i + 1) (depth + 1)
        | SYM (")" | "]" | "}") -> if depth = 0 then false else scan (i + 1) (depth - 1)
        | SYM ";" when depth = 0 -> false
        | IDENT "with" when depth = 0 && i > st.pos + 1 && i + 2 < n -> (
          match (st.toks.toks.(i + 1), st.toks.toks.(i + 2)) with
          | IDENT _, SYM (":" | "," | "}") -> true
          | _ -> scan (i + 1) depth)
        | _ -> scan (i + 1) depth
  in
  scan (st.pos + 1) 0

and parse_with st =
  let lb = expect_sym st "{" in
  let base = parse_expr st in
  (match cur st with IDENT "with" -> skip st | _ -> fail (peek st) "`with`");
  let fields =
    comma_list st "}" (fun st ->
        let f, fsp = expect_ident st in
        if accept_sym st ":" then (f, fsp, parse_expr st) else (f, fsp, mk (EVar f) fsp))
  in
  mk (EWith (base, fields)) (merge lb.span (last_span st))

and parse_struct_lit st name nsp =
  need_sym st "{";
  let fields =
    comma_list st "}" (fun st ->
        let f, fsp = expect_ident st in
        if accept_sym st ":" then (f, fsp, parse_expr st) else (f, fsp, mk (EVar f) fsp))
  in
  mk (EStruct (name, nsp, fields)) (merge nsp (last_span st))

(* The condition of an `if` or a `while`: expressions and `let P = e`s joined
   by `&&`. Without a `let` it is one expression. Each part binds tighter
   than `&&`; plain parts next to each other are one. *)
and parse_cond st : (expr, cond list) Either.t =
  let first = if is_kw st "let" then None else Some (parse_expr_ns st) in
  if first <> None && not (is_sym st "&&" && not (cur_nl st)) then Either.Left (Option.get first)
  else begin
    let loose sp op =
      raise
        (Diag.Fatal
           (Diag.make "E0003" sp
              (Printf.sprintf "`%s` beside a `let` in a condition needs parentheses" op)
              ~notes:
                [ (if op = "||" then "a condition with a `let` is joined by `&&`, so that the names are bound when the body runs: write `(a || b) && let P = e`, or `let P = (a || b)`"
                   else "write `let P = (x |> f)`") ]))
    in
    (* a looser operator at the top of [e]: in parentheses its span starts
       before its left side's *)
    let check_tight e =
      match e.edesc with
      | EBin (Or, a, _) when a.espan.lo = e.espan.lo -> loose e.espan "||"
      | EPipe (a, _) when a.espan.lo = e.espan.lo -> loose e.espan "|>"
      | _ -> ()
    in
    let tight () =
      let e = parse_bin st true 4 in
      if is_sym st "|>" then loose (peek st).span "|>";
      if is_sym st "||" && not (cur_nl st) then loose (peek st).span "||";
      e
    in
    let part () =
      if is_kw st "let" then begin
        let l = advance st in
        refuse_mut st "the names of a pattern cannot be `mut`; copy one with `let mut x = x`";
        let p = parse_pat st in
        need_sym st "=";
        CLet (l.span, p, tight ())
      end
      else CExpr (tight ())
    in
    Option.iter check_tight first;
    let parts = ref (match first with Some e -> [ CExpr e ] | None -> [ part () ]) in
    let links = ref 0 in
    while is_sym st "&&" && not (cur_nl st) do
      links := link st !links;
      skip st;
      match (part (), !parts) with
      | CExpr b, CExpr a :: rest -> parts := CExpr (mk (EBin (And, a, b)) (merge a.espan b.espan)) :: rest
      | p, rest -> parts := p :: rest
    done;
    Either.Right (List.rev !parts)
  end

and parse_if ?(links = 0) st =
  let t = expect_kw st "if" in
  let c = parse_cond st in
  let b = parse_block st in
  let node els = match c with Either.Left c -> EIf (c, b, els) | Either.Right cs -> EIfLet (cs, b, els) in
  if is_kw st "else" then begin
    skip st;
    let e =
      if is_kw st "if" then
        let links = link st links in
        parse_if ~links st
      else
        let b2 = parse_block st in
        mk (EBlock b2) b2.bspan
    in
    mk (node (Some e)) (merge t.span e.espan)
  end
  else mk (node None) (merge t.span b.bspan)

and parse_match st =
  let t = expect_kw st "match" in
  let s = parse_expr_ns st in
  need_sym st "{";
  let arms = ref [] in
  while not (accept_sym st "}") do
    let p = parse_pat st in
    let guard = if is_kw st "if" then (skip st; Some (parse_expr st)) else None in
    need_sym st "=>";
    let body = parse_expr st in
    arms := { apat = p; aguard = guard; abody = body } :: !arms;
    if (not (accept_sym st ",")) && (not (is_sym st "}")) && not (cur_nl st) then
      fail (peek st) "`,` or a new line between match arms"
  done;
  mk (EMatch (s, List.rev !arms)) (merge t.span (last_span st))

and parse_select st =
  let t = expect_kw st "select" in
  need_sym st "{";
  let arms = ref [] in
  while not (accept_sym st "}") do
    let a = peek st in
    let op =
      match (a.tok, next st) with
      | IDENT "_", SYM "=>" -> skip st; SelDefault
      | IDENT n, SYM "=" ->
        (* `v = ch.recv()` *)
        skip st;
        skip st;
        let e = parse_expr st in
        (match e.edesc with
         | EMethod (ch, "recv", _, []) -> SelRecv ((if n = "_" then None else Some (n, a.span)), ch)
         | _ -> raise (Diag.Fatal (Diag.make "E0003" e.espan "a `select` arm receives with `name = ch.recv()`")))
      | _ -> (
        let e = parse_expr st in
        match e.edesc with
        | EMethod (ch, "recv", _, []) -> SelRecv (None, ch)
        | EMethod (ch, "send", _, [ v ]) -> SelSend (ch, v)
        | EMethod (clk, "after", _, [ ms ]) -> SelAfter (clk, ms)
        | _ ->
          raise
            (Diag.Fatal
               (Diag.make "E0003" e.espan
                  "a `select` arm is `name = ch.recv()`, `ch.send(value)`, `clock.after(ms)` (a timeout) or `_` (when nothing is ready)")))
    in
    let guard = if is_kw st "if" then (skip st; Some (parse_expr st)) else None in
    need_sym st "=>";
    let body = parse_expr st in
    arms := { sop = op; sguard = guard; sbody = body; sspan_ = merge a.span body.espan } :: !arms;
    if (not (accept_sym st ",")) && (not (is_sym st "}")) && not (cur_nl st) then
      fail (peek st) "`,` or a new line between select arms"
  done;
  mk (ESelect (List.rev !arms)) (merge t.span (last_span st))

(* A pattern, with alternatives: `A | B`, and a name for the whole: `p as
   name`, which takes in every alternative before it (`A | B as x` is
   `(A | B) as x`). Alternatives inside alternatives, `(A | B) | C`, are
   flattened into one list. *)
and parse_pat st =
  enter st;
  let p = parse_pat0 st in
  leave st 1;
  p

and parse_pat0 st =
  let first = parse_pat1 st in
  let p =
    if not (is_sym st "|") then first
    else begin
      let alts = ref (List.rev (alternatives first)) in
      while accept_sym st "|" do
        alts := List.rev_append (alternatives (parse_pat1 st)) !alts
      done;
      { pdesc = POr (List.rev !alts); pspan = merge first.pspan (last_span st) }
    end
  in
  match cur st with
  | IDENT "as" ->
    skip st;
    let n, nsp = expect_ident st in
    if n = "_" then raise (Diag.Fatal (Diag.make "E0003" nsp "`as` needs a name for the value; `as _` names nothing, so leave it out"));
    { pdesc = PAs (p, n, nsp); pspan = merge p.pspan nsp }
  | _ -> p

(* The fields of a struct pattern after its `{`: `x`, `x: pattern`, and a
   last `..` for the fields not named. *)
and struct_pat_fields st =
  let rest = ref false in
  let fields =
    comma_list st "}" (fun st ->
        if !rest then raise (Diag.Fatal (Diag.make "E0003" (peek st).span "`..` comes last in a struct pattern"));
        if is_sym st ".." then (skip st; rest := true; None)
        else
          let f, fsp = expect_ident st in
          if accept_sym st ":" then Some (f, fsp, parse_pat st) else Some (f, fsp, { pdesc = PBind f; pspan = fsp }))
  in
  (List.filter_map Fun.id fields, !rest)

(* The items of a tuple, variant or list pattern up to [close]: patterns,
   and at most one `..` for the rest, which a list pattern can name:
   `[first, ..rest]`. *)
and pat_items st close ~list =
  let seen = ref false in
  comma_list st close (fun st ->
      if is_sym st ".." then begin
        let t = advance st in
        if !seen then raise (Diag.Fatal (Diag.make "E0003" t.span "a pattern can have only one `..`"));
        seen := true;
        match cur st with
        | IDENT n when n <> "_" && not (cur_nl st) ->
          let nt = advance st in
          if not list then
            raise
              (Diag.Fatal
                 (Diag.make "E0003" (merge t.span nt.span)
                    ~notes:[ "here `..` alone stands for the remaining parts" ]
                    "only a list pattern can name the rest, as in `[first, ..rest]`"));
          { pdesc = PRest (Some n); pspan = merge t.span nt.span }
        | _ -> { pdesc = PRest None; pspan = t.span }
      end
      else parse_pat st)

and parse_pat1 st =
  let t = peek st in
  let mkp d sp = { pdesc = d; pspan = sp } in
  match t.tok with
  | IDENT "_" -> skip st; mkp PWild t.span
  | INT n -> skip st; mkp (PInt n) t.span
  | SYM "-" -> (
    skip st;
    match cur st with
    | INT n ->
      let t2 = advance st in
      mkp (PInt (Int64.neg n)) (merge t.span t2.span)
    | _ -> fail (peek st) "a number")
  | STR [] -> skip st; mkp (PStr "") t.span
  | STR [ Lit s ] -> skip st; mkp (PStr s) t.span
  | STR _ -> fail t "a plain string (no interpolation) in a pattern"
  | KW "true" -> skip st; mkp (PBool true) t.span
  | KW "false" -> skip st; mkp (PBool false) t.span
  | IDENT a ->
    skip st;
    let q, v, vsp =
      if is_sym st "." then begin
        skip st;
        let v, vsp = expect_ident st in
        (Some a, v, vsp)
      end
      else (None, a, t.span)
    in
    if is_sym st "(" then begin
      skip st;
      let args = pat_items st ")" ~list:false in
      mkp (PVariant (q, v, args)) (merge t.span (last_span st))
    end
    else if is_sym st "{" && is_upper v then begin
      (* a struct pattern: `Point { x, y: 0, .. }`, `geo.Point { .. }` *)
      skip st;
      let fields, rest = struct_pat_fields st in
      let name = match q with Some m -> m ^ "." ^ v | None -> v in
      mkp (PStruct (name, merge t.span vsp, fields, rest)) (merge t.span (last_span st))
    end
    else if q <> None || is_upper v then mkp (PVariant (q, v, [])) (merge t.span vsp)
    else mkp (PBind v) t.span
  | SYM "(" ->
    skip st;
    let ps = pat_items st ")" ~list:false in
    let sp = merge t.span (last_span st) in
    (match ps with
     | [ { pdesc = PRest _; _ } ] -> mkp (PTuple ps) sp
     | [ one ] -> { one with pspan = sp }
     | _ -> mkp (PTuple ps) sp)
  | SYM "[" ->
    skip st;
    let ps = pat_items st "]" ~list:true in
    mkp (PList ps) (merge t.span (last_span st))
  | _ -> fail t "a pattern"

and parse_block st =
  let lb = expect_sym st "{" in
  parse_block_body st lb

(* The statements of a block whose `{` ([lb]) has been read. *)
and parse_block_body st (lb : token) =
  let stmts = ref [] and tail = ref None in
  let rec loop () =
    if not (is_sym st "}") then begin
      let s = parse_stmt st in
      let semi = accept_sym st ";" in
      if is_sym st "}" then begin
        match s.sdesc with
        | SExpr e when not semi -> tail := Some e
        | _ -> stmts := s :: !stmts
      end
      else begin
        if (not semi) && not (cur_nl st) then
          raise
            (Diag.Fatal
               (Diag.make "E0004" (peek st).span
                  (Printf.sprintf "expected a new line or `;` before %s" (describe (cur st)))));
        stmts := s :: !stmts;
        loop ()
      end
    end
  in
  loop ();
  let rb = expect_sym st "}" in
  { stmts = List.rev !stmts; tail = !tail; bspan = merge lb.span rb.span }

and parse_stmt st =
  let sp = cur_span st in
  let mks d sp = { sdesc = d; sspan = sp } in
  match cur st with
  | KW "let" ->
    skip st;
    let m = if is_kw st "mut" then (skip st; true) else false in
    let no_mut (p : pat) =
      if m then
        raise
          (Diag.Fatal
             (Diag.make "E0003" p.pspan "the names of a pattern cannot be `mut`"
                ~notes:[ "copy the one that changes into a variable of its own: `let mut x = x`" ]))
    in
    (* `else { ... }` after `let P = e` *)
    let let_else p e =
      no_mut p;
      need_kw st "else";
      let b = parse_block st in
      mks (SLetElse (p, e, Some b)) (merge sp b.bspan)
    in
    if pattern_ahead st then begin
      (* `let (a, b) = e`, `let Point { x, y } = p`, `let Some(x) = o else { ... }` *)
      let p = parse_pat st in
      need_sym st "=";
      let e = parse_expr st in
      if is_kw st "else" then let_else p e
      else if irrefutable_tuple p then mks (SLetPat (p, e)) (merge sp e.espan)
      else (no_mut p; mks (SLetElse (p, e, None)) (merge sp e.espan))
    end
    else
    let n, nsp = expect_ident st in
    let ann = if accept_sym st ":" then Some (parse_type st) else None in
    need_sym st "=";
    let e = parse_expr st in
    if is_kw st "else" then begin
      (* `let None = o else { ... }`: with an `else`, the name is a pattern *)
      Option.iter
        (fun t ->
          raise
            (Diag.Fatal
               (Diag.make "E0003" t.tspan "a `let` with an `else` takes a pattern, which has no type of its own"
                  ~notes:[ "leave the type out; the value's type is the pattern's" ])))
        ann;
      let_else { pdesc = (if is_upper n then PVariant (None, n, []) else if n = "_" then PWild else PBind n); pspan = nsp } e
    end
    else mks (SLet (m, n, nsp, ann, e)) (merge sp e.espan)
  | KW "return" ->
    skip st;
    let nt = peek st in
    if nt.nl || sym_is nt.tok "}" || sym_is nt.tok ";" then mks (SReturn None) sp
    else
      let e = parse_expr st in
      mks (SReturn (Some e)) (merge sp e.espan)
  | KW "while" ->
    skip st;
    let c = parse_cond st in
    let b = parse_block st in
    mks (match c with Either.Left c -> SWhile (c, b) | Either.Right cs -> SWhileLet (cs, b)) (merge sp b.bspan)
  | KW "for" when (match next st with SYM "(" -> true | _ -> false) || struct_pat_ahead ~k:1 st ->
    skip st;
    let p = parse_pat st in
    if not (irrefutable_tuple p) then
      raise
        (Diag.Fatal
           (Diag.make "E0003" p.pspan
              "`for` can only take apart tuples and structs into names and `_`, as in `for (k, v) in m.entries()` or `for Todo { id, .. } in todos`"));
    need_kw st "in";
    let e = parse_expr_ns st in
    let b = parse_block st in
    mks (SForPat (p, e, b)) (merge sp b.bspan)
  | KW "for" ->
    skip st;
    let n, nsp = expect_ident st in
    need_kw st "in";
    let e = parse_expr_ns st in
    let b = parse_block st in
    mks (SFor (n, nsp, e, b)) (merge sp b.bspan)
  | IDENT l when sym_is (next st) ":" && (match tok_at st (st.pos + 2) with KW ("while" | "for") -> true | _ -> false) ->
    (* `outer: for x in xs { ... }`: a label names the loop for `break outer` *)
    skip st;
    skip st;
    let s = parse_stmt st in
    mks (SLabelled (l, sp, s)) (merge sp s.sspan)
  | KW ("break" | "continue" as w) ->
    skip st;
    let nt = peek st in
    (match nt.tok with
     | IDENT l when not nt.nl ->
       skip st;
       mks (if w = "break" then SBreakTo (l, nt.span) else SContinueTo (l, nt.span)) (merge sp nt.span)
     | _ -> mks (if w = "break" then SBreak else SContinue) sp)
  | KW "yield" ->
    skip st;
    let e = parse_expr st in
    mks (SYield e) (merge sp e.espan)
  | KW "defer" ->
    skip st;
    if is_sym st "{" then
      let b = parse_block st in
      mks (SDefer b) (merge sp b.bspan)
    else
      (* one expression or assignment: `defer f.close()`, `defer n = n + 1` *)
      let s = parse_stmt st in
      (match s.sdesc with
       | SExpr e -> mks (SDefer { stmts = []; tail = Some e; bspan = e.espan }) (merge sp e.espan)
       | SLet _ | SLetPat _ | SLetElse _ ->
         raise
           (Diag.Fatal
              (Diag.make "E0003" s.sspan "a `let` after `defer` would bind a name nothing can use"
                 ~notes:[ "wrap statements in braces: `defer { ... }`" ]))
       | _ -> mks (SDefer { stmts = [ s ]; tail = None; bspan = s.sspan }) (merge sp s.sspan))
  | _ ->
    let e = parse_expr st in
    if is_sym st "=" then begin
      skip st;
      let r = parse_expr st in
      mks (SAssign (e, r)) (merge e.espan r.espan)
    end
    else mks (SExpr e) e.espan

(* `[A, B: Shape + Show]`: names, and the interfaces each must satisfy,
   written as types: `Shape`, `geo.Area`, `Container[Int]`. *)
let parse_bounded_generics st =
  if is_sym st "[" then begin
    skip st;
    comma_list st "]" (fun st ->
        let g, _ = expect_ident st in
        let bounds =
          if accept_sym st ":" then begin
            let one () =
              let t = peek st in
              let b = parse_type st in
              match b.tdesc with
              | TyName (n, _) when n <> "dyn" && not (is_tuple_name n) -> b
              | _ -> raise (Diag.Fatal (Diag.make "E0003" t.span "a bound is an interface, as in `Shape` or `Container[Int]`"))
            in
            let first = one () in
            let rest = ref [] in
            while accept_sym st "+" do rest := one () :: !rest done;
            first :: List.rev !rest
          end
          else []
        in
        (g, bounds))
  end
  else []

(* Type parameters with their bounds, the ones without bounds left out. *)
let split_generics gs = (List.map fst gs, List.filter (fun (_, b) -> b <> []) gs)

(* The type parameters of an interface or an alias, which take no bounds. *)
let parse_generics st =
  let t = peek st in
  let gs = parse_bounded_generics st in
  if List.exists (fun (_, b) -> b <> []) gs then
    raise (Diag.Fatal (Diag.make "E0003" t.span "bounds go on the type parameters of a function, struct or enum"));
  List.map fst gs

let test_count = ref 0

(* Whether [e] can be a parameter's default: a constant, the same at every
   call. *)
let rec is_constant (e : expr) =
  match e.edesc with
  | EInt _ | EFloat _ | EBool _ | EUnit -> true
  | EStr ([] | [ SPLit _ ]) -> true
  | EUn (Neg, ({ edesc = EInt _ | EFloat _; _ } as _n)) -> true
  | EVar "None" -> true
  | EList [] -> true
  | _ -> false

(* A parameter: `name: Type`, and in a function's own parameters (not a
   foreign function's) a default, `name: Type = constant`, and with
   [mut_ok] `mut name: Type`. *)
let parse_param ?(defaults = false) ~mut_ok st =
  let m = mut_ok && is_kw st "mut" in
  if m then skip st;
  let pn, psp = expect_ident st in
  if not (is_sym st ":") then
    raise (Diag.Fatal (Diag.make "E0008" psp (Printf.sprintf "parameter `%s` needs a type, for example `%s: Int`" pn pn)));
  skip st;
  let ty = parse_type st in
  let default =
    if defaults && is_sym st "=" then begin
      skip st;
      let e = parse_expr st in
      if m then
        raise
          (Diag.Fatal
             (Diag.make "E0123" e.espan
                (Printf.sprintf "`%s` is `mut`, so it cannot have a default: the caller always passes the place" pn)));
      if not (is_constant e) then
        raise
          (Diag.Fatal
             (Diag.make "E0123" e.espan
                ~notes:[ "a default is the same at every call: a number, a plain string, `true`, `false`, `None` or `[]`" ]
                (Printf.sprintf "the default for `%s` must be a constant" pn)));
      Some e
    end
    else None
  in
  { prm_name = pn; prm_span = psp; prm_ty = ty; prm_default = default; prm_mut = m }

(* Attributes: `@name("arg", ...)` before an item, a struct field, an enum
   variant or an interface method, on the same line or the lines above. The
   set is closed (SPEC 4): each attribute says where it may go and what it
   takes, and its meaning lands in the declaration's own slots, so there is
   no attribute list in the tree. *)
type attr = { a_name : string; a_span : span; a_args : (tok * span) list }

let known_attrs = [ "deprecated"; "key"; "field"; "tag"; "encode"; "decode"; "derive" ]

let attr_usage = function
  | "key" -> "`@key` takes one string: `@key(\"name\")`"
  | "field" -> "`@field` takes an integer, and may say how protobuf writes a number: `@field(1)`, `@field(1, sint)`"
  | ("encode" | "decode") as n -> Printf.sprintf "`@%s` takes no arguments" n
  | "derive" -> "`@derive` takes the names of what the compiler writes for the type: `@derive(eq, show)`"
  | "tag" -> "`@tag` takes one or more strings, a library's own words for the field: `@tag(\"table.skip\")`"
  | _ -> "`@deprecated` takes one string: `@deprecated(\"message\")`"

(* `@encode` and `@decode` mark the functions that convert a type to and
   from its representation (SPEC 19, json): no arguments *)
let is_convert n = n = "encode" || n = "decode"

let edit_distance a b =
  let la = String.length a and lb = String.length b in
  let d = Array.make_matrix (la + 1) (lb + 1) 0 in
  for i = 0 to la do d.(i).(0) <- i done;
  for j = 0 to lb do d.(0).(j) <- j done;
  for i = 1 to la do
    for j = 1 to lb do
      let c = if a.[i - 1] = b.[j - 1] then 0 else 1 in
      d.(i).(j) <- min (min (d.(i - 1).(j) + 1) (d.(i).(j - 1) + 1)) (d.(i - 1).(j - 1) + c)
    done
  done;
  d.(la).(lb)

let attr_fatal ?(notes = []) ?fix code sp msg = raise (Diag.Fatal (Diag.make ~notes ?fix code sp msg))

(* a multi-line string literal *)
let is_multiline st (sp : span) = sp.lo + 3 <= String.length st.src && String.sub st.src sp.lo 3 = "\"\"\""

(* The one string an attribute takes, and where it is written. *)
let attr_string st a =
  let what = if a.a_name = "key" then "a field's key" else "`@" ^ a.a_name ^ "`'s message" in
  match a.a_args with
  | [ (STR _, sp) ] when is_multiline st sp -> attr_fatal "E0128" sp (what ^ " is written on one line")
  | [ (STR [ Lit s ], sp) ] when s <> "" -> (s, sp)
  | [ (STR [], sp) ] -> attr_fatal "E0128" sp (what ^ " cannot be empty")
  | [ (STR _, sp) ] -> attr_fatal "E0128" sp (what ^ " must be a plain string, without interpolation")
  | _ -> attr_fatal "E0128" a.a_span (attr_usage a.a_name)

(* The strings `@tag` takes, each a library's own word for the field (SPEC
   4), with the attribute's span: at least one, each on one line, plain,
   not empty, and none twice. *)
let attr_tags st a =
  if a.a_args = [] then attr_fatal "E0128" a.a_span (attr_usage "tag");
  let tags =
    List.fold_left
      (fun acc (t, sp) ->
        match t with
        | STR _ when is_multiline st sp -> attr_fatal "E0128" sp "a tag is written on one line"
        | STR [ Lit s ] when s <> "" ->
          if List.mem s acc then attr_fatal "E0128" sp (Printf.sprintf "`@tag` gives `%s` twice" s) else acc @ [ s ]
        | STR [] -> attr_fatal "E0128" sp "a tag cannot be empty"
        | STR _ -> attr_fatal "E0128" sp "a tag must be a plain string, without interpolation"
        | _ -> attr_fatal "E0128" a.a_span (attr_usage "tag"))
      [] a.a_args
  in
  (tags, a.a_span)

(* The integer `@field` takes, and where it is written; and the kind after
   it, if there is one. *)
let field_kinds = [ "sint"; "fixed"; "sfixed"; "float" ]

let attr_int a =
  match a.a_args with
  | [ (INT n, sp) ] -> (n, sp, None)
  | [ (INT n, sp); (IDENT k, ksp) ] ->
    if List.mem k field_kinds then (n, sp, Some (k, ksp))
    else
      attr_fatal "E0128" ksp ~notes:[ "the kinds are `sint`, `fixed`, `sfixed` and `float`" ]
        (Printf.sprintf "`%s` is not a way protobuf writes a number" k)
  | _ -> attr_fatal "E0128" a.a_span (attr_usage a.a_name)

(* What `@derive` can name (SPEC 4), each once: unknown is E0131. *)
let derive_names = [ "eq"; "ord"; "hash"; "show"; "default"; "shape" ]

let attr_derive a =
  if a.a_args = [] then attr_fatal "E0128" a.a_span (attr_usage "derive");
  List.fold_left
    (fun acc (t, sp) ->
      match t with
      | IDENT n when List.mem_assoc n acc -> attr_fatal "E0128" sp (Printf.sprintf "`@derive` names `%s` twice" n)
      | IDENT n when List.mem n derive_names -> acc @ [ (n, sp) ]
      | IDENT n ->
        let near = List.filter (fun k -> edit_distance n k <= 2) derive_names in
        let notes = match near with k :: _ -> [ Printf.sprintf "did you mean `%s`?" k ] | [] -> [] in
        attr_fatal "E0131" sp
          ~notes:(notes @ [ "`@derive` takes `eq`, `ord`, `hash`, `show`, `default` and `shape`" ])
          (Printf.sprintf "`@derive` has nothing named `%s`" n)
      | _ -> attr_fatal "E0128" sp (attr_usage "derive"))
    [] a.a_args

(* The attributes at the current token, if any: each a known name, given
   once, with the arguments it takes. After a field or a variant they are
   [given] those before it, and end with the line: an attribute on the next
   one is the next field's. *)
let parse_attrs ?given st =
  let rec go acc =
    if not (is_sym st "@" && (given = None || not (cur_nl st))) then List.rev acc
    else begin
      let at = advance st in
      let nt = peek st in
      let name =
        match nt.tok with
        | (IDENT n | KW n) when nt.span.lo = at.span.hi -> n
        | (IDENT _ | KW _) when not nt.nl ->
          attr_fatal "E0003" (merge at.span nt.span) "an attribute is `@` and its name, with no space between, as in `@deprecated(\"message\")`"
        | _ -> attr_fatal "E0003" at.span "an attribute is `@` and its name, as in `@deprecated(\"message\")`"
      in
      skip st;
      if not (List.mem name known_attrs) then begin
        let near = List.filter (fun k -> edit_distance name k <= 2) known_attrs in
        let notes = match near with k :: _ -> [ Printf.sprintf "did you mean `%s`?" k ] | [] -> [] in
        attr_fatal "E0125" (merge at.span nt.span)
          ~notes:(notes @ [ "the attributes are `@deprecated(\"message\")`, `@key(\"name\")`, `@field(n)`, `@tag(\"word\")`, `@encode`, `@decode` and `@derive(...)`" ])
          (Printf.sprintf "unknown attribute `@%s`" name)
      end;
      let args, hi =
        if is_sym st "(" && not (cur_nl st) then begin
          skip st;
          let args =
            comma_list st ")" (fun st ->
                let t = advance st in
                match t.tok with
                | STR _ | INT _ | KW ("true" | "false") -> (t.tok, t.span)
                | IDENT _ when name = "field" || name = "derive" -> (t.tok, t.span)
                | _ ->
                  attr_fatal "E0128" t.span (attr_usage name)
                    ~notes:[ "an attribute's arguments are literals: a plain string, an integer, `true` or `false`" ])
          in
          (args, (span st.toks (st.pos - 1)).hi)
        end
        else ([], nt.span.hi)
      in
      let a = { a_name = name; a_span = { at.span with hi }; a_args = args } in
      if is_convert name then (if args <> [] then attr_fatal "E0128" a.a_span (attr_usage name))
      else if name = "field" then ignore (attr_int a)
      else if name = "derive" then ignore (attr_derive a)
      else if name = "tag" then ignore (attr_tags st a)
      else ignore (attr_string st a);
      if List.exists (fun b -> b.a_name = name) acc then
        attr_fatal "E0127" a.a_span ~notes:[ "an attribute is given at most once on one declaration" ]
          (Printf.sprintf "`@%s` is given twice" name);
      go (a :: acc)
    end
  in
  go (List.rev (Option.value ~default:[] given))

(* What attributes are on, for checking where each may go. *)
type attr_place = PFn | PMethod | PForeignFn | PTest | PStruct | PEnum | PIface | PAlias | PField | PEmbed of string | PVariant | PIfaceMethod

(* `@encode` or `@decode` [a] on [place]: a plain function, one of them. *)
let convert_attr place conv a =
  let here = Printf.sprintf "`@%s` goes on a function" a.a_name in
  match place with
  | PFn -> (
    match conv with
    | Some _ -> attr_fatal "E0126" a.a_span "a function cannot be both `@encode` and `@decode`"
    | None -> Some (a.a_name, a.a_span))
  | PMethod ->
    attr_fatal "E0126" a.a_span
      ~notes:[ Printf.sprintf "declare a plain function, as in `@%s %s`" a.a_name (if a.a_name = "encode" then "fn id_text(x: Id) -> Str" else "fn id_from(s: Str) -> Result[Id, Str]") ]
      (here ^ ", not a method")
  | PForeignFn -> attr_fatal "E0126" a.a_span (here ^ ", not a foreign one")
  | PTest -> attr_fatal "E0126" a.a_span ~notes:[ "a test or bench is never called" ] here
  | _ -> attr_fatal "E0126" a.a_span here

(* An item of a struct's or an enum's list, or the `..` that ends it and
   says the type may gain more; [grows] is where. *)
let growing st grows f =
  if !grows <> None then raise (Diag.Fatal (Diag.make "E0003" (peek st).span "`..` comes last: it says the type may gain more"));
  if is_sym st ".." then (grows := Some (advance st).span; None) else Some (f st)

(* The meaning of [attrs] on [place]: the `@deprecated` message and
   attribute span, the `@key` key, its string's span and the attribute's
   span, and `@encode` or `@decode` with its span. *)
let apply_attrs st place attrs =
  let not_here = "`@deprecated` goes on a function, a type, a field or a variant" in
  List.fold_left
    (fun (dep, key, conv) a ->
      if is_convert a.a_name then (dep, key, convert_attr place conv a)
      else if a.a_name = "derive" then begin
        (* its names are [derive_of]'s *)
        (match place with
         | PStruct | PEnum -> ()
         | _ -> attr_fatal "E0126" a.a_span "`@derive` goes on a struct or an enum");
        (dep, key, conv)
      end
      else if a.a_name = "tag" then begin
        (* its strings are [tags_of]'s *)
        (match place with
         | PField -> ()
         | PEmbed ty ->
           attr_fatal "E0126" a.a_span
             ~notes:[ Printf.sprintf "give it a field name to tag it, as in `%s: %s @tag(\"word\")`" (String.lowercase_ascii ty) ty ]
             "`@tag` goes on a struct field"
         | _ -> attr_fatal "E0126" a.a_span "`@tag` goes on a struct field");
        (dep, key, conv)
      end
      else if a.a_name = "field" then begin
        (* its number is [num_of]'s *)
        (match place with
         | PField | PVariant -> ()
         | PEmbed ty ->
           attr_fatal "E0126" a.a_span
             ~notes:[ Printf.sprintf "give it a field name to number it, as in `%s: %s @field(1)`" (String.lowercase_ascii ty) ty ]
             "`@field` goes on a struct field or an enum variant"
         | _ -> attr_fatal "E0126" a.a_span "`@field` goes on a struct field or an enum variant");
        (dep, key, conv)
      end
      else begin
        let s, sp = attr_string st a in
        let dep, key =
        match (a.a_name, place) with
        | "key", PField -> (dep, Some (s, sp, a.a_span))
        | "key", PEmbed ty ->
          attr_fatal "E0126" a.a_span
            ~notes:[ Printf.sprintf "give it a field name to key it, as in `%s: %s @key(\"key\")`" (String.lowercase_ascii ty) ty ]
            "`@key` goes on a struct field"
        | "key", _ -> attr_fatal "E0126" a.a_span "`@key` goes on a struct field"
        | _, (PFn | PMethod | PForeignFn | PStruct | PEnum | PIface | PAlias | PField | PVariant) -> (Some (s, a.a_span), key)
        | _, PTest -> attr_fatal "E0126" a.a_span ~notes:[ "a test or bench is never called, so there is nothing to warn about" ] not_here
        | _, PEmbed _ ->
          attr_fatal "E0126" a.a_span ~notes:[ "an embedded struct is its type; deprecate the type, or give the field a name" ] not_here
        | _, PIfaceMethod ->
          attr_fatal "E0126" a.a_span ~notes:[ "an interface method cannot be deprecated yet: deprecate the interface, or the methods of the types that have it" ] not_here
        in
        (dep, key, conv)
      end)
    (None, None, None) attrs

let dep_of (d, _, _) = d

(* The number `@field(n)` gives a struct field or an enum variant (SPEC 19,
   protobuf), and the attribute's span. The checker sees that the number is
   in range and the numbers differ. *)
let num_of attrs =
  match List.find_opt (fun a -> a.a_name = "field") attrs with
  | None -> None
  | Some a -> let n, _, _ = attr_int a in Some (Int64.to_int n, a.a_span)

(* How `@field(n, kind)` says protobuf writes the number, and where. *)
let kind_of attrs =
  Option.bind (List.find_opt (fun a -> a.a_name = "field") attrs) (fun a -> let _, _, k = attr_int a in k)

(* The strings of `@tag(...)` on a field, and the attribute's span. *)
let tags_of st attrs = Option.map (attr_tags st) (List.find_opt (fun a -> a.a_name = "tag") attrs)

(* What `@derive(...)` names, each with where it is written. *)
let derive_of attrs = Option.map (fun a -> (attr_derive a, a.a_span)) (List.find_opt (fun a -> a.a_name = "derive") attrs)

(* [item] with the meaning of the attributes written before it. *)
let attach st attrs item =
  if attrs = [] then item
  else
    match item with
    | IFn d ->
      let place =
        if d.fn_test <> None then PTest
        else if d.fn_foreign <> None then PForeignFn
        else match d.fn_params with p :: _ when p.prm_name = "self" -> PMethod | _ -> PFn
      in
      let dep, _, conv = apply_attrs st place attrs in
      IFn { d with fn_deprecated = dep; fn_convert = conv }
    | IStruct s ->
      (match (s.st_foreign, List.find_opt (fun a -> a.a_name = "derive") attrs) with
       | Some _, Some a -> attr_fatal "E0126" a.a_span "`@derive` goes on a struct or an enum, not a C struct"
       | _ -> ());
      IStruct { s with st_deprecated = dep_of (apply_attrs st PStruct attrs); st_derive = derive_of attrs }
    | IEnum e -> IEnum { e with en_deprecated = dep_of (apply_attrs st PEnum attrs); en_derive = derive_of attrs }
    | IIface i -> IIface { i with if_deprecated = dep_of (apply_attrs st PIface attrs) }
    | IType a -> IType { a with ty_deprecated = dep_of (apply_attrs st PAlias attrs) }

(* A function's contracts, between its signature and its body: `requires
   c` and `ensures c`, each a condition, any number, in any order. The two
   words are names everywhere else. *)
let parse_contracts st =
  let rec go acc =
    match cur st with
    | IDENT (("requires" | "ensures") as w) ->
      skip st;
      let c = parse_expr_ns st in
      go ((w = "ensures", c) :: acc)
    | _ -> List.rev acc
  in
  go []

(* A refinement after `where`: `1..=65535`, `0..`, `..<10`, `-5..=5`, or
   `len` and such a range. The ends are integer literals; at least one is
   written. *)
let rec parse_refine st =
  let start = cur_span st in
  match cur st with
  | IDENT "matches" ->
    let pat = refine_pattern st in
    let last = span st.toks (st.pos - 1) in
    { rf_len = false; rf_lo = None; rf_hi = None; rf_incl = true; rf_pat = Some pat; rf_span = merge start last }
  | _ -> refine_range st start

(* `matches "..."`: a pattern on one line, without interpolation, in
   double quotes or raw *)
and refine_pattern st =
  skip st;
  let t = peek st in
  match t.tok with
  | STR _ when is_multiline st t.span -> raise (Diag.Fatal (Diag.make "E0003" t.span "a refinement's pattern is written on one line"))
  | STR [] -> skip st; ("", st.src.[t.span.lo] = '`')
  | STR [ Lit p ] -> skip st; (p, st.src.[t.span.lo] = '`')
  | STR _ -> raise (Diag.Fatal (Diag.make "E0003" t.span "a refinement's pattern is a plain string, without interpolation"))
  | _ -> fail t "a pattern, a string after `matches`"

and refine_range st start =
  let len = match cur st with IDENT "len" -> skip st; true | _ -> false in
  let bound () =
    let neg = accept_sym st "-" in
    match cur st with
    | INT n -> skip st; Some (if neg then Int64.neg n else n)
    | _ when neg -> fail (peek st) "an integer"
    | _ -> None
  in
  let lo = bound () in
  let hi, incl =
    if is_sym st "..<" then (skip st; match bound () with Some h -> (Some (Int64.sub h 1L), false) | None -> fail (peek st) "the end of the range after `..<`")
    else if is_sym st ".." then begin
      let dots = cur_span st in
      skip st;
      if is_sym st "=" && (cur_span st).lo = dots.hi then begin
        skip st;
        match bound () with Some h -> (Some h, true) | None -> fail (peek st) "the end of the range after `..=`"
      end
      else (None, true)
    end
    else fail (peek st) "a range, `1..=65535`, `0..` or `..<10`"
  in
  let last = span st.toks (st.pos - 1) in
  if lo = None && hi = None then raise (Diag.Fatal (Diag.make "E0003" (merge start last) "a refinement's range needs at least one end: `0..` or `..=100`"));
  (* `, matches "..."` after a range *)
  let pat = if is_sym st "," && (match next st with IDENT "matches" -> true | _ -> false) then (skip st; Some (refine_pattern st)) else None in
  let last = span st.toks (st.pos - 1) in
  { rf_len = len; rf_lo = lo; rf_hi = hi; rf_incl = incl; rf_pat = pat; rf_span = merge start last }

let parse_item st =
  let t = peek st in
  match t.tok with
  | IDENT (("test" | "bench") as kind) when (match next st with STR _ -> true | _ -> false) ->
    skip st;
    let s = advance st in
    let name =
      match s.tok with
      | STR [] -> ""
      | STR [ Lit n ] -> n
      | _ -> raise (Diag.Fatal (Diag.make "E0003" s.span (Printf.sprintf "a %s name must be a plain string, without interpolation" kind)))
    in
    (* optional capabilities the runner hands the test: `(fs: Fs, clock: Clock)`;
       `clock: virtual Clock` asks for a clock on virtual time *)
    let virtual_clock = ref false in
    let test_param st =
      refuse_mut st "a test's parameters cannot be `mut`";
      let pn, psp = expect_ident st in
      if not (is_sym st ":") then
        raise (Diag.Fatal (Diag.make "E0008" psp (Printf.sprintf "parameter `%s` needs a type, for example `%s: Int`" pn pn)));
      skip st;
      (match (cur st, next st) with
       | IDENT "virtual", IDENT "Clock" -> skip st; virtual_clock := true
       | IDENT "virtual", _ ->
         raise (Diag.Fatal (Diag.make "E0003" (cur_span st) "only a test's clock can be virtual: `clock: virtual Clock`"))
       | _ -> ());
      { prm_name = pn; prm_span = psp; prm_ty = parse_type st; prm_default = None; prm_mut = false }
    in
    let params = if accept_sym st "(" then comma_list st ")" test_param else [] in
    (* a property test: `for all (xs: List[Int], n: Int)`, inputs the runner makes up *)
    let forall =
      if is_kw st "for" && next st = IDENT "all" && tok_at st (st.pos + 2) = SYM "(" then begin
        let ft = advance st in
        if kind = "bench" then raise (Diag.Fatal (Diag.make "E0003" ft.span "a bench cannot be a property test: its body is one operation, timed"));
        skip st;
        skip st;
        let input st =
          refuse_mut st "a property test's inputs cannot be `mut`";
          let pn, psp = expect_ident st in
          if not (is_sym st ":") then
            raise (Diag.Fatal (Diag.make "E0008" psp (Printf.sprintf "input `%s` needs a type, for example `%s: Int`: the runner makes up values of it" pn pn)));
          skip st;
          { prm_name = pn; prm_span = psp; prm_ty = parse_type st; prm_default = None; prm_mut = false }
        in
        match comma_list st ")" input with
        | [] -> raise (Diag.Fatal (Diag.make "E0003" ft.span "a property test names at least one input, as in `for all (xs: List[Int])`"))
        | ps -> ps
      end
      else []
    in
    (* a table test: `for (a, b, want) in [(1, 2, 3), (2, 2, 4)]`, each case run on its own *)
    let table =
      if kind = "test" && forall = [] && is_kw st "for" then begin
        let ft = advance st in
        let p = parse_pat st in
        if not (irrefutable_tuple p) then
          raise (Diag.Fatal (Diag.make "E0003" p.pspan "a table test names each case's parts, as in `for (a, b, want) in [(1, 2, 3)]`"));
        need_kw st "in";
        let e = parse_expr_ns st in
        match e.edesc with
        | EList (_ :: _) -> Some (p, e)
        | EList [] -> raise (Diag.Fatal (Diag.make "E0003" (merge ft.span e.espan) "a table test needs at least one case"))
        | _ ->
          raise
            (Diag.Fatal
               (Diag.make "E0003" e.espan
                  ~notes:[ "each case runs on its own and is named by its text, so the cases must be written out" ]
                  "a table test lists its cases in place, as in `for (a, want) in [(1, 2), (2, 4)]`"))
      end
      else None
    in
    let body = parse_block st in
    incr test_count;
    (* the generated name cannot be written in source, so tests cannot be called *)
    IFn
      { fn_name = Printf.sprintf "%s#%d" kind !test_count; fn_span = s.span; fn_gen = []; fn_params = params; fn_ret = None;
        fn_body = body; fn_test = Some name; fn_bench = kind = "bench"; fn_virtual = !virtual_clock; fn_table = table; fn_forall = forall; fn_contracts = []; fn_pub = false; fn_bounds = [];
        fn_foreign = None; fn_deprecated = None; fn_convert = None }
  | KW "fn" ->
    skip st;
    let name, nsp = expect_ident st in
    let gen, bounds = split_generics (parse_bounded_generics st) in
    need_sym st "(";
    let params = comma_list st ")" (fun st -> parse_param ~defaults:true ~mut_ok:true st) in
    let ret = if accept_sym st "->" then Some (parse_type st) else None in
    let contracts = parse_contracts st in
    let body = parse_block st in
    IFn { fn_name = name; fn_span = nsp; fn_gen = gen; fn_params = params; fn_ret = ret; fn_body = body; fn_test = None; fn_bench = false; fn_virtual = false; fn_table = None; fn_forall = []; fn_contracts = contracts; fn_pub = false; fn_bounds = bounds; fn_foreign = None; fn_deprecated = None; fn_convert = None }
  | KW "struct" ->
    skip st;
    let name, nsp = expect_ident st in
    let gen, bounds = split_generics (parse_bounded_generics st) in
    need_sym st "{";
    (* a field is `name: Type`, or a bare struct type that is embedded:
       `User`, `auth.User`, `Pair[Int]`, stored as a field named `User` *)
    let embeds = ref [] and keys = ref [] and attr_of = ref [] and key_fields = ref [] and field_dep = ref [] and nums = ref [] and kinds = ref [] and tags = ref [] in
    (* `as "key"` on the field's line, the form `@key("key")` replaced, is
       refused with a fix that rewrites it (which `limen fmt` applies). On
       the next line `as` is a field of that name. *)
    let has_key st = (match cur st with IDENT "as" -> true | _ -> false) && (not (cur_nl st)) && next st <> SYM ":" in
    let typed st =
      let f, fsp = expect_ident st in
      need_sym st ":";
      let te = parse_type st in
      if has_key st then begin
        let asp = (advance st).span in
        let s = peek st in
        let sp, fix =
          match s.tok with
          | STR [ Lit k ] when k <> "" && not (is_multiline st s.span) ->
            let lit = String.sub st.src s.span.lo (s.span.hi - s.span.lo) in
            ( { asp with hi = s.span.hi },
              Some
                { Diag.fmsg = Printf.sprintf "write it `@key(%s)`" lit;
                  edits = [ { Diag.at = { s.span with lo = te.tspan.hi }; replacement = Printf.sprintf " @key(%s)" lit } ] } )
          | _ -> (asp, None)
        in
        raise
          (Diag.Fatal
             (Diag.make "E0130" sp ?fix ~notes:[ "`as \"key\"` was replaced by `@key(\"key\")`; `limen fmt --write` rewrites it" ]
                "a field's key is written `@key(\"key\")` after its type"))
      end;
      (f, fsp, te)
    in
    (* a named field with its attributes *)
    let named attrs st =
      let ((f, fsp, _) as field) = typed st in
      let attrs = parse_attrs ~given:attrs st in
      List.iter (fun a -> attr_of := (a.a_span.lo, fsp.lo) :: !attr_of) attrs;
      let dep, key, _ = apply_attrs st PField attrs in
      (match key with
       | Some (k, ksp, asp) ->
         keys := (f, (k, ksp, asp)) :: !keys;
         key_fields := fsp.lo :: !key_fields
       | None -> ());
      Option.iter (fun d -> field_dep := (f, d) :: !field_dep) dep;
      Option.iter (fun n -> nums := (f, n) :: !nums) (num_of attrs);
      Option.iter (fun (k, _) -> kinds := (f, k) :: !kinds) (kind_of attrs);
      Option.iter (fun t -> tags := (f, t) :: !tags) (tags_of st attrs);
      field
    in
    let pubs = ref [] and grows = ref None in
    let field st =
          let attrs = parse_attrs st in
          let public = is_kw st "pub" in
          if public then skip st;
          let ((_, fsp, _) as field) =
          match (cur st, next st) with
          | IDENT _, SYM ":" -> named attrs st
          | IDENT n, nxt
            when is_upper n
                 || (nxt = SYM "." && match tok_at st (st.pos + 2) with IDENT b -> is_upper b | _ -> false) ->
            let te = parse_type st in
            let f =
              match te.tdesc with
              | TyName (n, _) -> ( match String.rindex_opt n '.' with Some i -> String.sub n (i + 1) (String.length n - i - 1) | None -> n)
              | _ -> ""
            in
            ignore (apply_attrs st (PEmbed f) (parse_attrs ~given:attrs st));
            embeds := f :: !embeds;
            (f, te.tspan, te)
          | _ -> named attrs st
          in
          if public then pubs := fsp.lo :: !pubs;
          field
    in
    let fields = List.filter_map Fun.id (comma_list st "}" (fun st -> growing st grows field)) in
    let nums = List.rev !nums in
    IStruct
      { st_name = name; st_span = nsp; st_gen = gen; st_bounds = bounds; st_fields = fields; st_embeds = List.rev !embeds; st_keys = List.rev !keys; st_key_fields = List.rev !key_fields; st_attr_of = !attr_of;
        st_nums = nums; st_kinds = List.rev !kinds; st_deprecated = None; st_field_deprecated = List.rev !field_dep; st_tags = List.rev !tags; st_pub = false;
        st_pub_fields = List.rev !pubs; st_grows = !grows; st_derive = None; st_foreign = None }
  | KW "enum" ->
    skip st;
    let name, nsp = expect_ident st in
    let gen, bounds = split_generics (parse_bounded_generics st) in
    need_sym st "{";
    let var_attr_of = ref [] and var_dep = ref [] and var_num = ref [] and var_kind = ref [] in
    let grows = ref None in
    let variant st =
          let attrs = parse_attrs st in
          if is_kw st "pub" then
            raise (Diag.Fatal (Diag.make "E0003" (peek st).span ~notes:[ "to hide them, keep the enum in a private field of a struct" ] "a variant has no `pub`: an enum's variants are all as visible as the enum"));
          let v, vsp = expect_ident st in
          let payload = if accept_sym st "(" then comma_list st ")" parse_type else [] in
          let attrs = parse_attrs ~given:attrs st in
          List.iter (fun a -> var_attr_of := (a.a_span.lo, vsp.lo) :: !var_attr_of) attrs;
          Option.iter (fun d -> var_dep := (v, d) :: !var_dep) (dep_of (apply_attrs st PVariant attrs));
          (match kind_of attrs with
           | Some (_, ksp) when payload = [] ->
             attr_fatal "E0128" ksp ~notes:[ "a variant without a payload is written as its number" ] "this variant's `@field` takes one integer"
           | Some (k, _) -> var_kind := (v, k) :: !var_kind
           | None -> ());
          (match num_of attrs with
           | Some (_, asp) when List.length payload > 1 ->
             attr_fatal "E0126" asp ~notes:[ "a variant with `@field` is a number in a protobuf enum, or one field of a oneof" ]
               "`@field` goes on a variant with at most one value"
           | Some n -> var_num := (v, n) :: !var_num
           | None -> ());
          (v, vsp, payload)
    in
    let variants = List.filter_map Fun.id (comma_list st "}" (fun st -> growing st grows variant)) in
    let nums = List.rev !var_num in
    IEnum
      { en_name = name; en_span = nsp; en_gen = gen; en_variants = variants; en_bounds = bounds; en_pub = false; en_grows = !grows; en_deprecated = None; en_derive = None;
        en_attr_of = !var_attr_of; en_var_deprecated = List.rev !var_dep; en_nums = nums; en_kinds = List.rev !var_kind }
  | KW "interface" ->
    skip st;
    let name, nsp = expect_ident st in
    let gen = parse_generics st in
    need_sym st "{";
    let mut_self = ref [] in
    let bodies = ref [] in
    let contracts = ref [] in
    let methods =
      comma_list st "}" (fun st ->
          ignore (apply_attrs st PIfaceMethod (parse_attrs st));
          if not (is_kw st "fn") then fail (peek st) "`fn name(self, ...)` in an interface";
          skip st;
          let m, msp = expect_ident st in
          need_sym st "(";
          if is_kw st "mut" then (skip st; mut_self := m :: !mut_self);
          let selft = peek st in
          (match selft.tok with
           | IDENT "self" -> skip st
           | _ -> raise (Diag.Fatal (Diag.make "E0003" selft.span "an interface method's first parameter is `self`, without a type")));
          let params =
            if accept_sym st "," then
              comma_list st ")" (fun st ->
                  let pm = is_kw st "mut" in
                  if pm then skip st;
                  let pn, psp = expect_ident st in
                  need_sym st ":";
                  { prm_name = pn; prm_span = psp; prm_ty = parse_type st; prm_default = None; prm_mut = pm })
            else (need_sym st ")"; [])
          in
          let ret = if accept_sym st "->" then Some (parse_type st) else None in
          (match parse_contracts st with [] -> () | cs -> contracts := (m, cs) :: !contracts);
          (* a default: `fn describe(self) -> Str { ... }` *)
          if is_sym st "{" then bodies := (m, parse_block st) :: !bodies;
          (m, msp, params, ret))
    in
    IIface { if_name = name; if_span = nsp; if_gen = gen; if_methods = methods; if_mut_self = List.rev !mut_self; if_pub = false; if_deprecated = None; if_bodies = List.rev !bodies; if_contracts = List.rev !contracts }
  | IDENT "type" when (match next st with IDENT _ -> true | _ -> false) ->
    (* `type` is a word only here, so it stays usable as a name elsewhere *)
    skip st;
    let name, nsp = expect_ident st in
    let gen = parse_generics st in
    need_sym st "=";
    let body = parse_type st in
    let where_ = match cur st with IDENT "where" -> skip st; Some (parse_refine st) | _ -> None in
    IType { ty_name = name; ty_span = nsp; ty_gen = gen; ty_body = body; ty_pub = false; ty_deprecated = None; ty_where = where_ }
  | _ -> fail t "an item (`fn`, `struct`, `enum`, `interface` or `type`)"

(* `foreign "lib" { fn name(p: T, ...) -> R  ... }`: C functions from library
   [lib], each with a signature and no body. `pub fn` exports one. A `...`
   among the parameters makes the function variadic: the parameters after it
   are the variadic arguments this declaration passes. `= "sym"` after the
   signature names the C function when it differs from the Limen name. A
   `struct Name { field: T, ... }` in the block declares a C struct passed by
   value. *)
let parse_foreign st =
  skip st;
  let s = advance st in
  let lib =
    match s.tok with
    | STR [ Lit n ] -> n
    | _ -> raise (Diag.Fatal (Diag.make "E0003" s.span "a foreign library name must be a plain string, as in `foreign \"sqlite3\" { ... }`"))
  in
  need_sym st "{";
  let items = ref [] in
  while not (is_sym st "}") do
    if cur st = EOF then fail (peek st) "`}` to end the foreign block";
    let attrs = parse_attrs st in
    let pub = if is_kw st "pub" then (skip st; true) else false in
    (* `blocking fn`: a word only here, not a keyword *)
    let blocking = match (cur st, next st) with IDENT "blocking", KW "fn" -> skip st; true | _ -> false in
    if is_kw st "struct" then begin
      skip st;
      let name, nsp = expect_ident st in
      if is_sym st "[" then raise (Diag.Fatal (Diag.make "E0003" (peek st).span "a foreign struct cannot have type parameters"));
      need_sym st "{";
      let pubs = ref [] in
      let fields =
        comma_list st "}" (fun st ->
            if is_sym st ".." then raise (Diag.Fatal (Diag.make "E0003" (peek st).span "a C struct cannot end with `..`: its fields are the ones C gives it"));
            let public = is_kw st "pub" in
            if public then skip st;
            let f, fsp = expect_ident st in
            need_sym st ":";
            if public then pubs := fsp.lo :: !pubs;
            (f, fsp, parse_type st))
      in
      items :=
        IStruct
          { st_name = name; st_span = nsp; st_gen = []; st_bounds = []; st_fields = fields; st_embeds = []; st_keys = []; st_key_fields = []; st_attr_of = [];
            st_nums = []; st_kinds = []; st_deprecated = None; st_field_deprecated = []; st_tags = []; st_pub = pub; st_pub_fields = List.rev !pubs; st_grows = None; st_derive = None;
            st_foreign = Some (lib, List.map (fun (_, _, t) -> t) fields) }
        :: !items
    end
    else begin
      if not (is_kw st "fn") then fail (peek st) "`fn name(...) -> Type` or `struct Name { ... }` in a foreign block";
      skip st;
      let name, nsp = expect_ident st in
      if is_sym st "[" then
        raise (Diag.Fatal (Diag.make "E0003" (peek st).span "a foreign function cannot have type parameters"));
      need_sym st "(";
      let variadic = ref None and count = ref 0 in
      let params =
        List.filter_map Fun.id
          (comma_list st ")" (fun st ->
               if is_sym st "..." then begin
                 let t = advance st in
                 if !variadic <> None then raise (Diag.Fatal (Diag.make "E0003" t.span "a foreign function has one `...`"));
                 variadic := Some !count;
                 None
               end
               else begin
                 incr count;
                 Some (parse_param ~mut_ok:true st)
               end))
      in
      List.iter
        (fun p -> if p.prm_name = "self" then raise (Diag.Fatal (Diag.make "E0003" p.prm_span "a foreign function is not a method: name the parameter something other than `self`")))
        params;
      let ret = if accept_sym st "->" then Some (parse_type st) else None in
      let hi = match ret with Some t -> t.tspan.hi | None -> nsp.hi in
      (* `= "printf"`: the C function, when it is not the Limen name *)
      let sym, hi =
        if accept_sym st "=" then
          let t = advance st in
          match t.tok with
          | STR [ Lit n ] -> (n, t.span.hi)
          | _ -> raise (Diag.Fatal (Diag.make "E0003" t.span "the C function is named by a plain string, as in `= \"printf\"`"))
        else (name, hi)
      in
      let contracts = parse_contracts st in
      let hi = List.fold_left (fun hi (_, (c : expr)) -> max hi c.espan.hi) hi contracts in
      if is_sym st "{" then
        raise (Diag.Fatal (Diag.make "E0003" (peek st).span "a foreign function has no body: its code is in the C library"));
      let body = { stmts = []; tail = None; bspan = { nsp with hi } } in
      items :=
        IFn
          { fn_name = name; fn_span = nsp; fn_gen = []; fn_params = params; fn_ret = ret; fn_body = body; fn_test = None; fn_bench = false; fn_virtual = false;
            fn_table = None; fn_forall = []; fn_contracts = contracts; fn_pub = pub; fn_bounds = []; fn_foreign = Some { flib = lib; fsym = sym; ftrusted = false; fvariadic = !variadic; fblocking = blocking };
            fn_deprecated = None; fn_convert = None }
        :: !items
    end;
    (match !items with x :: rest -> items := attach st attrs x :: rest | [] -> ());
    (* one declaration per line (or separated by `;`) *)
    if not (accept_sym st ";" || is_sym st "}" || cur_nl st) then fail (peek st) "a new line after a foreign declaration"
  done;
  skip st;
  List.rev !items

let set_pub = function
  | IFn d -> IFn { d with fn_pub = true }
  | IStruct s -> IStruct { s with st_pub = true }
  | IEnum e -> IEnum { e with en_pub = true }
  | IIface i -> IIface { i with if_pub = true }
  | IType a -> IType { a with ty_pub = true }

let parse_file file src : file =
  test_count := 0;
  safe_count := 0;
  let toks = Lexer.lex file src in
  let st = { toks; pos = 0; file; depth = 0; src } in
  let items = ref [] and uses = ref [] in
  while cur st <> EOF do
    let attrs = parse_attrs st in
    (match attrs with
     | [] -> ()
     | a :: _ -> (
       match cur st with
       | EOF -> fail (peek st) "a declaration after the attribute"
       | KW "use" -> attr_fatal "E0126" a.a_span "an attribute goes before a declaration, not a `use`"
       | IDENT "foreign" -> attr_fatal "E0126" a.a_span "an attribute goes before a declaration inside the foreign block, not the block"
       | _ -> ()));
    if is_kw st "use" then begin
      skip st;
      let m, msp = expect_ident st in
      (* `use util/strings`: a module in a subdirectory of the package *)
      let rec path m (msp : Span.t) =
        if is_sym st "/" && (not (cur_nl st)) && (match next st with IDENT _ -> true | _ -> false) then begin
          skip st;
          let p, psp = expect_ident st in
          path (m ^ "/" ^ p) (Span.merge msp psp)
        end
        else (m, msp)
      in
      let m, msp = path m msp in
      let alias = if (match cur st with IDENT "as" -> true | _ -> false) && not (cur_nl st) then (skip st; Some (fst (expect_ident st))) else None in
      uses := { u_path = m; u_as = alias; u_span = msp } :: !uses
    end
    else if is_kw st "pub" then begin
      skip st;
      match cur st with
      | KW ("fn" | "struct" | "enum" | "interface") | IDENT "type" -> items := attach st attrs (set_pub (parse_item st)) :: !items
      | _ -> fail (peek st) "`fn`, `struct`, `enum`, `interface` or `type` after `pub`"
    end
    else if (match cur st with IDENT "foreign" -> (match next st with STR _ -> true | _ -> false) | _ -> false) then
      items := List.rev_append (parse_foreign st) !items
    else items := attach st attrs (parse_item st) :: !items
  done;
  { uses = List.rev !uses; items = List.rev !items }

let parse_program file src : item list = (parse_file file src).items

(* An example from a doc comment (Modules.examples), as a block: [text] is
   the part of the file [src] from byte [base] on, with the comment marks
   blanked and the fences made `{` and `}`, so spans point into the file. *)
let parse_example file src base text : block =
  safe_count := 0;
  let toks = Lexer.lex ~base file text in
  let st = { toks; pos = 0; file; depth = 0; src } in
  let b = parse_block st in
  if cur st <> EOF then fail (peek st) "the end of the example";
  b
