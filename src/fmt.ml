(* limen fmt: print a program in the canonical style.

   - 4-space indentation, one struct field / enum variant / match arm per line.
   - Statements one per line (`;` separators are dropped); a single blank line
     between statements is kept where the author had one; one blank line
     between items.
   - Parentheses only where precedence needs them.
   - Kept from the source: comments, number spellings (`1_000`, `2.5E-3`),
     string literals exactly as written, struct field shorthand, and the
     author's choice to break a list, an argument list, a struct literal or a
     method chain over several lines.
   Comments stay where they are: between statements, items, fields,
   variants, arms and list elements, and inside an expression. A comment
   inside an argument list, list or struct literal written on one line puts
   that list one element per line; one after a binary operator or a closure's
   parameters breaks the line there; one in a method chain stays between its
   links. *)
open Ast

type out = { mutable lines : (int * Buffer.t) list (* reversed: indent, text *) }

type ctx = {
  src : string;
  o : out;
  mutable pending : (int * int * string) list; (* comments not printed yet, by position *)
}

let new_line c ind = c.o.lines <- (ind, Buffer.create 64) :: c.o.lines
let add c s = match c.o.lines with (_, b) :: _ -> Buffer.add_string b s | [] -> ()
let blank c = new_line c 0
let slice c (sp : Span.t) = String.sub c.src sp.lo (sp.hi - sp.lo)

let line_of c off =
  let n = ref 0 in
  for i = 0 to min off (String.length c.src) - 1 do if c.src.[i] = '\n' then incr n done;
  !n

let has_newline c lo hi =
  let r = ref false in
  for i = max 0 lo to min hi (String.length c.src) - 1 do if c.src.[i] = '\n' then r := true done;
  !r

(* Was there an empty line in the source between offsets lo and hi? *)
let blank_between c lo hi =
  let count = ref 0 and found = ref false in
  for i = max 0 lo to min hi (String.length c.src) - 1 do
    match c.src.[i] with
    | '\n' -> incr count; if !count >= 2 then found := true
    | ' ' | '\t' | '\r' -> ()
    | _ -> count := 0
  done;
  !found

(* Comments that start before [lo]: printed on their own lines at [ind]. *)
let leading c ind ~prev lo =
  let rec go prev =
    match c.pending with
    | (clo, chi, text) :: rest when clo < lo ->
      c.pending <- rest;
      if prev >= 0 && blank_between c prev clo then blank c;
      new_line c ind;
      add c text;
      go chi
    | _ -> prev
  in
  go prev

(* Comments on the same source line, right after a node that ends at [hi]. *)
let trailing c hi =
  let l = line_of c hi in
  let rec go () =
    match c.pending with
    | (clo, _, text) :: rest when clo >= hi && line_of c clo = l ->
      c.pending <- rest;
      (* at least two spaces, more if the author lined comments up *)
      let k = ref clo in
      while !k > 0 && c.src.[!k - 1] = ' ' do decr k done;
      add c (String.make (max 2 (clo - !k)) ' ' ^ text);
      go ()
    | _ -> ()
  in
  go ()

(* Is there a comment not printed yet that starts in [lo, hi)? *)
let comment_in c lo hi = List.exists (fun (clo, _, _) -> clo >= lo && clo < hi) c.pending

(* ... in [lo, hi) but outside every span in [inner]: a comment inside an
   argument belongs to that argument, not to the list around it *)
let comment_between c lo hi (inner : Span.t list) =
  List.exists
    (fun (clo, _, _) -> clo >= lo && clo < hi && not (List.exists (fun (sp : Span.t) -> clo >= sp.lo && clo < sp.hi) inner))
    c.pending

(* Does the source text of [lo, hi) sit inside one pair of parentheses,
   `(...)`, with the one at [lo] closed by the one at [hi - 1]? The parser
   gives a parenthesized expression the span of its parentheses. *)
let wrapped_span c lo hi =
  let n = String.length c.src in
  lo >= 0 && hi <= n && hi - lo >= 2 && c.src.[lo] = '(' && c.src.[hi - 1] = ')'
  &&
  let depth = ref 1 and i = ref (lo + 1) and ok = ref true in
  while !ok && !i < hi - 1 do
    (match c.src.[!i] with
     | '"' ->
       (* skip a string, its interpolations and lines included *)
       i := Lexer.skip_string c.src !i (fun () -> hi) - 1
     | '`' -> i := Lexer.skip_raw c.src !i (fun () -> hi) - 1
     | '(' | '[' | '{' -> incr depth
     | ')' | ']' | '}' -> decr depth; if !depth = 0 then ok := false
     | _ -> ());
    incr i
  done;
  !ok

(* The span of a literal without parentheses written around it. *)
let rec bare_span c (sp : Span.t) =
  if wrapped_span c sp.lo sp.hi then begin
    let lo = ref (sp.lo + 1) and hi = ref (sp.hi - 1) in
    while !lo < !hi && (c.src.[!lo] = ' ' || c.src.[!lo] = '\n') do incr lo done;
    while !hi > !lo && (c.src.[!hi - 1] = ' ' || c.src.[!hi - 1] = '\n') do decr hi done;
    bare_span c { sp with lo = !lo; hi = !hi }
  end
  else sp

let bare_slice c sp = slice c (bare_span c sp)

(* A multi-line string at [lo], its source [text], on an output line
   indented [ind]: its lines move with the line it opens on, keeping how
   far the closing quotes sit to the right of that line's indentation. The
   closing line's indentation is taken off every line of the string, so
   moving them together keeps its value; a line of only spaces, which may
   be less indented, becomes empty, and a `\r` before a line break goes, as
   the lexer drops it. *)
let multiline c ind lo text =
  let ws ch = ch = ' ' || ch = '\t' in
  let indent_of s = let k = ref 0 in while !k < String.length s && ws s.[!k] do incr k done; !k in
  let ls = match String.rindex_from_opt c.src (max 0 (lo - 1)) '\n' with Some j when lo > 0 -> j + 1 | _ -> 0 in
  let open_ind = indent_of (String.sub c.src ls (lo - ls)) in
  let lines = List.map (fun l -> if String.ends_with ~suffix:"\r" l then String.sub l 0 (String.length l - 1) else l) (String.split_on_char '\n' text) in
  let close = List.nth lines (List.length lines - 1) in
  let old = indent_of close in
  let pad = String.make (ind + max 0 (old - open_ind)) ' ' in
  let body = List.filteri (fun i _ -> i > 0 && i < List.length lines - 1) lines in
  let moved l =
    if String.length l >= old && String.sub l 0 old = String.sub close 0 old then
      if String.length l = old then "" else pad ^ String.sub l old (String.length l - old)
    else if indent_of l = String.length l then ""
    else l
  in
  String.concat "\n" (("\"\"\"" :: List.map moved body) @ [ pad ^ "\"\"\"" ])

let is_multiline c (sp : Span.t) = sp.hi - sp.lo >= 6 && Lexer.ml_start c.src sp.lo >= 0

(* The indentation of the output line being written. *)
let current_indent c = match c.o.lines with (ind, _) :: _ -> ind | [] -> 0

(* The expression goes on past a comment: the comments on this line after
   [hi], those on their own lines before [lo], then a new line at [ind]. *)
let break_at_comments c ind hi lo =
  trailing c hi;
  ignore (leading c ind ~prev:(-1) lo);
  new_line c ind

(* After [after], is the next non-space character followed by a newline?
   i.e. did the author break right after this opening bracket? *)
let breaks_after_open c from open_ch =
  let n = String.length c.src in
  let i = ref from in
  while !i < n && c.src.[!i] <> open_ch do incr i done;
  incr i;
  while !i < n && (c.src.[!i] = ' ' || c.src.[!i] = '\t' || c.src.[!i] = '\r') do incr i done;
  !i < n && (c.src.[!i] = '\n' || (!i + 1 < n && c.src.[!i] = '/' && c.src.[!i + 1] = '/'))

(* ---------- types and patterns ---------- *)

let rec ty (t : ty_expr) =
  match t.tdesc with
  | TyUnit -> "()"
  | TyInt n -> string_of_int n
  | TyName ("dyn", [ i ]) -> "dyn " ^ ty i
  | TyName (n, args) when is_tuple_name n -> "(" ^ String.concat ", " (List.map ty args) ^ ")"
  | TyName (n, []) -> n
  | TyName (n, args) -> n ^ "[" ^ String.concat ", " (List.map ty args) ^ "]"
  (* `fn(A)`, written without a result: the parser gives its `()` an empty span *)
  | TyFn (ps, { tdesc = TyUnit; tspan }) when tspan.lo = tspan.hi -> "fn(" ^ String.concat ", " (List.map ty ps) ^ ")"
  | TyFn (ps, r) -> "fn(" ^ String.concat ", " (List.map ty ps) ^ ") -> " ^ ty r
  | TyMut t -> "mut " ^ ty t

(* A closure parameter: `x`, `x: T` or `mut x: T`. *)
let closure_param (n, t, _) =
  match t with
  | Some { tdesc = TyMut t; _ } -> "mut " ^ n ^ ": " ^ ty t
  | Some t -> n ^ ": " ^ ty t
  | None -> n

let escape s =
  let b = Buffer.create (String.length s) in
  String.iter
    (function
      | '\\' -> Buffer.add_string b "\\\\" | '"' -> Buffer.add_string b "\\\"" | '{' -> Buffer.add_string b "\\{"
      | '}' -> Buffer.add_string b "\\}" | '\n' -> Buffer.add_string b "\\n" | '\t' -> Buffer.add_string b "\\t"
      | '\r' -> Buffer.add_string b "\\r" | '\000' -> Buffer.add_string b "\\0" | ch -> Buffer.add_char b ch)
    s;
  Buffer.contents b

(* The source being formatted: a raw string in a pattern stays one. *)
let source = ref ""

let rec pat (p : pat) =
  match p.pdesc with
  | PWild -> "_"
  | PBind n -> n
  | PInt n -> Int64.to_string n
  | PStr _ when p.pspan.lo < String.length !source && !source.[p.pspan.lo] = '`' ->
    String.sub !source p.pspan.lo (p.pspan.hi - p.pspan.lo)
  | PStr s -> "\"" ^ escape s ^ "\""
  | PBool b -> string_of_bool b
  | PVariant (q, v, args) ->
    (match q with Some e -> e ^ "." ^ v | None -> v) ^ if args = [] then "" else "(" ^ String.concat ", " (List.map pat args) ^ ")"
  | PTuple ps -> "(" ^ String.concat ", " (List.map pat ps) ^ ")"
  | PList ps -> "[" ^ String.concat ", " (List.map pat ps) ^ "]"
  | PRest None -> ".."
  | PRest (Some n) -> ".." ^ n
  | POr ps -> String.concat " | " (List.map (fun q -> match q.pdesc with PAs _ -> "(" ^ pat q ^ ")" | _ -> pat q) ps)
  | PStruct (n, _, [], false) -> n ^ " {}"
  | PStruct (n, _, fs, rest) ->
    (* `x` alone where the pattern is the field's own name, as written *)
    let field (f, fsp, q) = match q.pdesc with PBind b when b = f && q.pspan = fsp -> f | _ -> f ^ ": " ^ pat q in
    n ^ " { " ^ String.concat ", " (List.map field fs @ if rest then [ ".." ] else []) ^ " }"
  | PAs (q, n, _) -> pat q ^ " as " ^ n

(* ---------- expressions ---------- *)

(* doubled, so a range fits between comparison and arithmetic *)
let prec = function
  | Or -> 2 | And -> 4 | Eq | Ne -> 6 | Lt | Le | Gt | Ge -> 8 | Range -> 9 | Add | Sub | BitOr | BitXor -> 10
  | Mul | Div | Mod | BitAnd | Shl | Shr -> 12 | Else -> 14

let op_str = function
  | Or -> "||" | And -> "&&" | Eq -> "==" | Ne -> "!=" | Lt -> "<" | Le -> "<=" | Gt -> ">" | Ge -> ">="
  | Add -> "+" | Sub -> "-" | Mul -> "*" | Div -> "/" | Mod -> "%" | Else -> "??" | Range -> "..<"
  | BitAnd -> "&" | BitOr -> "|" | BitXor -> "^" | Shl -> "<<" | Shr -> ">>"

(* A struct literal that would be read as the start of a block in an
   `if`/`while`/`for`/`match` head. *)
let rec bare_struct e =
  match e.edesc with
  | EStruct (n, _, _) -> not (is_tuple_name n)
  | EBin (_, a, b) | EPipe (a, b) -> bare_struct a || bare_struct b
  | EUn (_, a) | ETry (a, _) | EField (a, _, _) | EIndex (a, _) | ESafe (a, _, _, _) -> bare_struct a
  | EMethod (r, _, _, _) -> bare_struct r
  | ECall (f, _) -> bare_struct f
  | _ -> false

(* A closure the author wrote after the call's parentheses,
   `f(a) { |x| ... }`: the arguments before it, and the closure. fmt keeps
   the form the author chose; both are canonical. *)
let trailing_arg c args =
  match List.rev args with
  | ({ edesc = EClosure (_, { edesc = EBlock _; _ }); espan; _ } as last) :: rest
    when espan.lo < String.length c.src && c.src.[espan.lo] = '{' ->
    Some (List.rev rest, last)
  | _ -> None

(* An expression with a trailing closure, which an `if`/`while`/`for`/`match`
   head would read as the start of its body. *)
let rec bare_trailing c e =
  match e.edesc with
  | ECall (f, args) -> trailing_arg c args <> None || bare_trailing c f
  | EMethod (r, _, _, args) -> trailing_arg c args <> None || bare_trailing c r
  | EBin (_, a, b) -> bare_trailing c a || bare_trailing c b
  | EUn (_, a) | ETry (a, _) | EField (a, _, _) | EIndex (a, _) -> bare_trailing c a
  | _ -> false

let rec simple_expr e =
  match e.edesc with
  | EBlock _ | EIf _ | EIfLet _ | EMatch _ | EGroup _ -> false
  | EClosure (_, b) -> simple_expr b
  | EBin (_, a, b) | EIndex (a, b) | EPipe (a, b) -> simple_expr a && simple_expr b
  | EUn (_, a) | ETry (a, None) | EField (a, _, _) -> simple_expr a
  | ETry (a, Some c) -> simple_expr a && simple_expr c
  | ECall (f, args) -> simple_expr f && List.for_all simple_expr args
  | EMethod (r, _, _, args) -> simple_expr r && List.for_all simple_expr args
  | EList es -> List.for_all simple_expr es
  | EStruct (_, _, fs) -> List.for_all (fun (_, _, x) -> simple_expr x) fs
  | EWith (b, fs) -> simple_expr b && List.for_all (fun (_, _, x) -> simple_expr x) fs
  | ESafe (b, _, rest, _) -> simple_expr b && simple_expr rest
  | _ -> true

(* [keep]: this is an operand, and parentheses the author wrote around a
   compound one stay even where precedence does not need them, as in
   `(a && b) || c` *)
let rec expr c ind ?(min = 0) ?(keep = false) e =
  let p =
    match e.edesc with
    | EBin (op, _, _) -> prec op
    | EPipe _ -> 1
    (* tighter than any binary operator, so `x ?? -1` needs no parentheses *)
    | EUn _ -> 15
    | EClosure _ -> 0
    | _ -> 18
  in
  let kept =
    keep
    && (match e.edesc with EBin _ | EPipe _ | EIf _ | EIfLet _ | EMatch _ -> true | _ -> false)
    && wrapped_span c e.espan.lo e.espan.hi
  in
  if p < min || kept then (add c "("; expr_inner c ind e; add c ")") else expr_inner c ind e

and expr_inner c ind e =
  match e.edesc with
  (* a tagged string, `sql"..."`: the name, then the string as written *)
  | ECall ({ edesc = EVar n; _ }, [ { edesc = EMethod (({ edesc = EStr _; _ } as s), "template$", _, []); _ } ]) ->
    add c n;
    expr_inner c ind s
  | EStr _ when is_multiline c (bare_span c e.espan) ->
    let sp = bare_span c e.espan in
    add c (multiline c (current_indent c) sp.lo (slice c sp))
  | EInt _ | EFloat _ | EStr _ -> add c (bare_slice c e.espan)
  | EBool b -> add c (string_of_bool b)
  | EUnit -> add c "()"
  | EVar n -> add c n
  | EBin (op, a, b) ->
    let p = prec op in
    expr c ind ~min:p ~keep:true a;
    if comment_in c a.espan.hi b.espan.lo then begin
      (* `a +  // why` then `b` on the next line: an operator at the end of a line continues it *)
      add c (if op = Range then op_str op else " " ^ op_str op);
      break_at_comments c (ind + 4) a.espan.hi b.espan.lo
    end
    else add c (if op = Range then op_str op else " " ^ op_str op ^ " ");
    expr c ind ~min:(p + 1) ~keep:true b
  | EPipe (a, b) ->
    (* a pipeline written one step per line stays that way *)
    expr c ind ~min:1 a;
    if has_newline c a.espan.hi b.espan.lo then begin
      break_at_comments c (ind + 4) a.espan.hi b.espan.lo;
      add c "|> "
    end
    else add c " |> ";
    expr c ind ~min:2 b
  | EUn (op, a) ->
    add c (match op with Neg -> "-" | Not -> "!" | BitNot -> "~");
    expr c ind ~min:16 a
  | ECall (f, args) ->
    (* a field holding a function is called as `(h.f)(x)`; `h.f(x)` is a method call *)
    (match f.edesc with EField _ -> add c "("; expr c ind f; add c ")" | _ -> expr c ind ~min:16 f);
    call_args c ind f.espan.hi e.espan.hi args
  | ENamed (n, _, x) ->
    add c (n ^ ": ");
    expr c ind x
  | EMut x ->
    add c "mut ";
    expr c ind x
  | EMethod (r, name, nsp, args) ->
    receiver c ind r nsp;
    add c name;
    call_args c ind nsp.hi e.espan.hi args
  | EField (r, name, nsp) ->
    receiver c ind r nsp;
    add c name
  | EIndex (a, i) ->
    expr c ind ~min:16 a;
    add c "[";
    expr c ind i;
    add c "]"
  | ETry (a, ctx) ->
    expr c ind ~min:16 a;
    add c "?";
    Option.iter (fun x -> add c " "; expr c ind x) ctx
  | EList es -> seq c ind "[" "]" (breaks_after_open c e.espan.lo '[') ~lo:e.espan.lo ~hi:e.espan.hi (fun i x -> expr c i x) (fun x -> x.espan) es
  | EStruct (name, _, fields) when is_tuple_name name ->
    seq c ind "(" ")" (breaks_after_open c e.espan.lo '(') ~lo:e.espan.lo ~hi:e.espan.hi (fun i (_, _, x) -> expr c i x) (fun (_, _, x) -> x.espan) fields
  | EStruct (name, nsp, fields) ->
    add c (name ^ " ");
    let field i (f, fsp, v) =
      if v.espan = fsp then add c f (* shorthand *)
      else (add c (f ^ ": "); expr c i v)
    in
    let values = List.map (fun (_, _, v) -> v.espan) fields in
    if fields = [] then add c "{}"
    else if breaks_after_open c nsp.hi '{' || comment_between c nsp.hi e.espan.hi values then begin
      add c "{";
      List.iter
        (fun ((_, (fsp : Span.t), v) as fl) ->
          ignore (leading c (ind + 4) ~prev:(-1) fsp.lo);
          new_line c (ind + 4);
          field (ind + 4) fl;
          add c ",";
          trailing c (if v.espan = fsp then fsp.hi else v.espan.hi))
        fields;
      ignore (leading c (ind + 4) ~prev:(-1) (e.espan.hi - 1));
      new_line c ind;
      add c "}"
    end
    else begin
      (* on one line: a value that breaks hugs the braces, at this indentation *)
      add c "{ ";
      List.iteri (fun i fl -> if i > 0 then add c ", "; field ind fl) fields;
      add c " }"
    end
  | ESafe (base, x, rest, _) ->
    (* `rest` starts from the value inside the Option: print it with that
       value written as `base?`, so `.b` after it reads `base?.b` *)
    let rec fill (e : expr) =
      let d =
        match e.edesc with
        | EVar n when n = x -> ETry (base, None)
        | EField (r, n, sp) -> EField (fill r, n, sp)
        | EMethod (r, n, sp, args) -> EMethod (fill r, n, sp, args)
        | ECall (g, args) -> ECall (fill g, args)
        | EIndex (a, i) -> EIndex (fill a, i)
        | ESafe (b, y, r, fl) -> ESafe (fill b, y, r, fl)
        | d -> d
      in
      (* the filled-in `base?` keeps the span of the `?.`; [receiver] knows it by that *)
      { e with edesc = d }
    in
    expr_inner c ind (fill rest)
  | EWith (base, fields) ->
    (* like a struct literal: one line, or one field per line if written so *)
    let field i (f, fsp, v) =
      if v.espan = fsp then add c f (* shorthand *)
      else (add c (f ^ ": "); expr c i v)
    in
    add c "{ ";
    expr c ind base;
    add c " with";
    let first = match fields with (_, (fsp : Span.t), _) :: _ -> fsp.lo | [] -> e.espan.hi in
    let values = List.map (fun (_, _, v) -> v.espan) fields in
    if has_newline c base.espan.hi first || comment_between c base.espan.hi e.espan.hi values then begin
      List.iter
        (fun ((_, (fsp : Span.t), v) as fl) ->
          ignore (leading c (ind + 4) ~prev:(-1) fsp.lo);
          new_line c (ind + 4);
          field (ind + 4) fl;
          add c ",";
          trailing c (if v.espan = fsp then fsp.hi else v.espan.hi))
        fields;
      ignore (leading c (ind + 4) ~prev:(-1) (e.espan.hi - 1));
      new_line c ind;
      add c "}"
    end
    else begin
      add c " ";
      List.iteri (fun i fl -> if i > 0 then add c ", "; field ind fl) fields;
      add c " }"
    end
  | EBlock b -> block c ind b
  | EIf _ | EIfLet _ -> if_chain c ind e
  | EMatch (s, arms) ->
    add c "match ";
    head c ind s;
    add c " {";
    let prev = ref (-1) in
    List.iter
      (fun a ->
        ignore (leading c (ind + 4) ~prev:!prev a.apat.pspan.lo);
        new_line c (ind + 4);
        add c (pat a.apat);
        (match a.aguard with Some g -> add c " if "; expr c (ind + 4) g | None -> ());
        add c " => ";
        expr c (ind + 4) a.abody;
        add c ",";
        trailing c a.abody.espan.hi;
        prev := a.abody.espan.hi)
      arms;
    ignore (leading c (ind + 4) ~prev:!prev (e.espan.hi - 1));
    new_line c ind;
    add c "}"
  | ESelect arms ->
    add c "select {";
    let prev = ref (-1) in
    List.iter
      (fun a ->
        ignore (leading c (ind + 4) ~prev:!prev a.sspan_.lo);
        new_line c (ind + 4);
        (match a.sop with
         | SelRecv (b, ch) ->
           (match b with Some (n, _) -> add c (n ^ " = ") | None -> ());
           expr c (ind + 4) ch;
           add c ".recv()"
         | SelSend (ch, v) ->
           expr c (ind + 4) ch;
           add c ".send(";
           expr c (ind + 4) v;
           add c ")"
         | SelAfter (clk, ms) ->
           expr c (ind + 4) clk;
           add c ".after(";
           expr c (ind + 4) ms;
           add c ")"
         | SelDefault -> add c "_");
        (match a.sguard with Some g -> add c " if "; expr c (ind + 4) g | None -> ());
        add c " => ";
        expr c (ind + 4) a.sbody;
        add c ",";
        trailing c a.sbody.espan.hi;
        prev := a.sbody.espan.hi)
      arms;
    ignore (leading c (ind + 4) ~prev:!prev (e.espan.hi - 1));
    new_line c ind;
    add c "}"
  | EClosure (ps, body) ->
    if ps = [] then add c "||"
    else
      add c
        ("|" ^ String.concat ", " (List.map closure_param ps) ^ "|");
    if comment_in c e.espan.lo body.espan.lo then begin
      (* the body on the next line, after the comment *)
      let after_params = List.fold_left (fun h (_, t, (sp : Span.t)) -> max h (match t with Some t -> t.tspan.hi | None -> sp.hi)) e.espan.lo ps in
      break_at_comments c (ind + 4) after_params body.espan.lo;
      expr c (ind + 4) body
    end
    else begin
      add c " ";
      expr c ind body
    end
  | EGroup (name, interleaved, until, b) ->
    add c ("group " ^ name ^ " ");
    if interleaved then add c "interleaved ";
    (match until with
     | Some (UAfter (clk, ms)) ->
       add c "until ";
       expr c ind clk;
       add c ".after(";
       expr c ind ms;
       add c ") "
     | Some (URecv ch) ->
       add c "until ";
       expr c ind ch;
       add c ".recv() "
     | None -> ());
    block c ind b
  | EDyn (x, _) -> expr c ind x

(* The receiver of `.name`, then the dot: on the next line if the author
   broke the chain there. A `base?` whose span starts after its operand is
   the start of a safe-navigation chain (see ESafe), printed `base?.`. *)
and receiver c ind r nsp =
  match r.edesc with
  | ETry (b, None) when r.espan.lo >= b.espan.hi ->
    expr c ind ~min:16 b;
    if has_newline c b.espan.hi nsp.lo then break_at_comments c (ind + 4) b.espan.hi r.espan.lo;
    add c "?."
  | _ ->
    (* `(e?).name`: without the parentheses it would read as `e?.name` *)
    (match r.edesc with ETry _ -> add c "("; expr c ind r; add c ")" | _ -> expr c ind ~min:16 r);
    if has_newline c r.espan.hi nsp.lo then break_at_comments c (ind + 4) r.espan.hi nsp.lo;
    add c "."

(* `(a, b)`, or `(a) { |x| ... }` / ` { ... }` with a trailing closure;
   the arguments start after [lo]. *)
and call_args c ind lo hi args =
  let plain xs hi = seq c ind "(" ")" (breaks_after_open c lo '(') ~lo ~hi (fun i x -> expr c i x) (fun x -> x.espan) xs in
  match trailing_arg c args with
  | Some (rest, ({ edesc = EClosure (ps, { edesc = EBlock b; _ }); _ } as clo)) ->
    if rest <> [] then plain rest clo.espan.lo;
    add c " ";
    let params =
      if ps = [] then ""
      else "|" ^ String.concat ", " (List.map closure_param ps) ^ "|"
    in
    block c ind ~params b
  | _ -> plain args hi

and head c ind e =
  if bare_struct e || bare_trailing c e then (add c "("; expr c ind e; add c ")") else expr c ind e

(* A condition with a `let`. Its parts are joined by `&&`, so one that binds
   looser keeps its parentheses, and so does the right side of a `let`;
   those the author wrote around a compound part stay. *)
and conds c ind cs =
  let part min e = if bare_struct e || bare_trailing c e then (add c "("; expr c ind e; add c ")") else expr c ind ~min ~keep:true e in
  let lo = function CLet (sp, _, _) -> sp.Span.lo | CExpr e -> e.espan.lo and hi = function CLet (_, _, e) | CExpr e -> e.espan.hi in
  ignore
    (List.fold_left
       (fun prev p ->
         (match prev with
          | None -> ()
          | Some q when comment_in c (hi q) (lo p) ->
            add c " &&";
            break_at_comments c (ind + 4) (hi q) (lo p)
          | Some _ -> add c " && ");
         (match p with
          | CLet (_, p, e) -> add c ("let " ^ pat p ^ " = "); part (prec And + 1) e
          | CExpr e -> part (prec And) e);
         Some p)
       None cs)

and if_chain c ind e =
  let rest b els =
    add c " ";
    block c ind b;
    match els with
    | None -> ()
    | Some ({ edesc = EIf _ | EIfLet _; _ } as x) -> add c " else "; if_chain c ind x
    | Some x -> add c " else "; expr c ind x
  in
  match e.edesc with
  | EIf (cond, b, els) -> add c "if "; head c ind cond; rest b els
  | EIfLet (cs, b, els) -> add c "if "; conds c ind cs; rest b els
  | _ -> expr c ind e

(* `( ... )` / `[ ... ]`: on one line, or one item per line with a trailing
   comma when the author broke after the opening bracket. [item] prints an
   element at the indentation it is given. On one line an element that
   breaks hugs the brackets: `f([` ... `])`, its insides one level in. *)
and seq : 'a. ctx -> int -> string -> string -> bool -> lo:int -> hi:int -> (int -> 'a -> unit) -> ('a -> Span.t) -> 'a list -> unit =
 fun c ind op cl multi ~lo ~hi item span xs ->
  (* a comment between elements puts one element per line, so it can stay where it is *)
  let multi = multi || comment_between c lo hi (List.map span xs) in
  if multi && xs <> [] then begin
    add c op;
    let prev = ref (-1) in
    List.iter
      (fun x ->
        let sp = span x in
        ignore (leading c (ind + 4) ~prev:!prev sp.lo);
        new_line c (ind + 4);
        item (ind + 4) x;
        add c ",";
        trailing c sp.hi;
        prev := sp.hi)
      xs;
    ignore (leading c (ind + 4) ~prev:!prev (hi - 1));
    new_line c ind;
    add c cl
  end
  else begin
    add c op;
    List.iteri (fun i x -> if i > 0 then add c ", "; item ind x) xs;
    add c cl
  end

(* [params]: the block is a trailing closure's body, `{ |x| ... }`. *)
and block c ind ?(params = "") b =
  let inline =
    b.stmts = [] && (match b.tail with None -> true | Some e -> simple_expr e) && not (has_newline c b.bspan.lo b.bspan.hi)
  in
  (* `?? { return None }`, `=> { done = true }`: one short jump or
     assignment, written on one line, stays on it *)
  let one_line_stmt =
    match (b.stmts, b.tail) with
    | [ s ], None when params = "" && not (has_newline c b.bspan.lo b.bspan.hi) -> (
      match s.sdesc with
      | SReturn None | SBreak | SContinue | SBreakTo _ | SContinueTo _ -> Some s
      | SReturn (Some e) when simple_expr e -> Some s
      | SAssign (l, r) when simple_expr l && simple_expr r -> Some s
      | _ -> None)
    | _ -> None
  in
  if inline then
    match b.tail with
    | None -> add c (if params = "" then "{}" else "{ " ^ params ^ " }")
    | Some e -> add c ("{ " ^ (if params = "" then "" else params ^ " ")); expr c ind e; add c " }"
  else if one_line_stmt <> None && not (comment_in c b.bspan.lo b.bspan.hi) then begin
    add c "{ ";
    Option.iter (stmt c ind) one_line_stmt;
    add c " }"
  end
  else begin
    add c (if params = "" then "{" else "{ " ^ params);
    let prev = ref (-1) in
    let elems = List.map (fun s -> `S s) b.stmts @ (match b.tail with Some e -> [ `E e ] | None -> []) in
    List.iter
      (fun el ->
        let lo, hi = match el with `S s -> (s.sspan.lo, s.sspan.hi) | `E e -> (e.espan.lo, e.espan.hi) in
        let after_comments = leading c (ind + 4) ~prev:!prev lo in
        if after_comments >= 0 && blank_between c after_comments lo then blank c;
        new_line c (ind + 4);
        (match el with `S s -> stmt c (ind + 4) s | `E e -> expr c (ind + 4) e);
        (* `{ f(); }` is a block of type (), unlike `{ f() }`: keep the `;` *)
        (match (el, b.tail, List.rev b.stmts) with
         | `S ({ sdesc = SExpr _; _ } as s), None, last :: _ when s == last -> add c ";"
         | _ -> ());
        trailing c hi;
        prev := hi)
      elems;
    ignore (leading c (ind + 4) ~prev:!prev (b.bspan.hi - 1));
    new_line c ind;
    add c "}"
  end

and stmt c ind s =
  match s.sdesc with
  | SLet (m, n, _, t, e) ->
    add c ("let " ^ (if m then "mut " else "") ^ n ^ (match t with Some t -> ": " ^ ty t | None -> "") ^ " = ");
    expr c ind e
  | SAssign (l, r) ->
    expr c ind l;
    add c " = ";
    expr c ind r
  | SExpr e -> expr c ind e
  | SReturn None -> add c "return"
  | SReturn (Some e) -> add c "return "; expr c ind e
  | SWhile (cond, b) ->
    add c "while ";
    head c ind cond;
    add c " ";
    block c ind b
  | SFor (n, _, e, b) ->
    add c ("for " ^ n ^ " in ");
    head c ind e;
    add c " ";
    block c ind b
  | SLetPat (p, e) ->
    add c ("let " ^ pat p ^ " = ");
    expr c ind e
  | SWhileLet (cs, b) ->
    add c "while ";
    conds c ind cs;
    add c " ";
    block c ind b
  | SLetElse (p, e, els) ->
    add c ("let " ^ pat p ^ " = ");
    expr c ind e;
    Option.iter (fun b -> add c " else "; block c ind b) els
  | SForPat (p, e, b) ->
    add c ("for " ^ pat p ^ " in ");
    head c ind e;
    add c " ";
    block c ind b
  | SBreak -> add c "break"
  | SYield e -> add c "yield "; expr c ind e
  | SContinue -> add c "continue"
  | SLabelled (l, _, s) -> add c (l ^ ": "); stmt c ind s
  | SBreakTo (l, _) -> add c ("break " ^ l)
  | SContinueTo (l, _) -> add c ("continue " ^ l)
  | SDefer { stmts = []; tail = Some e; _ } -> add c "defer "; expr c ind e
  | SDefer { stmts = [ ({ sdesc = SAssign _ | SReturn _ | SBreak | SContinue; _ } as s) ]; tail = None; _ } -> add c "defer "; stmt c ind s
  | SDefer b -> add c "defer "; block c ind b

(* ---------- items ---------- *)

let gens = function [] -> "" | g -> "[" ^ String.concat ", " g ^ "]"

(* Offset of the `}` that closes a struct or enum, scanning from [from] and
   skipping comments. *)
let closing_brace c from =
  let n = String.length c.src in
  let rec go i =
    if i >= n then n - 1
    else if c.src.[i] = '/' && i + 1 < n && c.src.[i + 1] = '/' then
      go (match String.index_from_opt c.src i '\n' with Some j -> j | None -> n)
    else if c.src.[i] = '}' then i
    else go (i + 1)
  in
  go from

(* The span of the attribute of [attrs] on the field or variant whose name,
   [name], is at [nsp]: two may share a name. *)
let own_attr attr_of attrs name (nsp : Span.t) =
  List.find_map
    (fun (g, (_, (asp : Span.t))) -> if g = name && List.assoc_opt asp.lo attr_of = Some nsp.lo then Some asp else None)
    attrs

let after hi spans = List.fold_left (fun hi sp -> match sp with Some (sp : Span.t) -> max hi sp.hi | None -> hi) hi spans

(* Where a field ends: after its attributes, or its type. *)
let field_end (s : struct_decl) ((f, fsp, (t : ty_expr)), own) =
  after t.tspan.hi
    [ Option.map (fun (_, _, asp) -> asp) own;
      own_attr s.st_attr_of s.st_nums f fsp; own_attr s.st_attr_of s.st_tags f fsp; own_attr s.st_attr_of s.st_field_deprecated f fsp ]

let variant_end (e : enum_decl) v (vsp : Span.t) ts =
  after
    (match List.rev ts with (t : ty_expr) :: _ -> t.tspan.hi + 1 | [] -> vsp.hi)
    [ own_attr e.en_attr_of e.en_nums v vsp; own_attr e.en_attr_of e.en_var_deprecated v vsp ]

let struct_close c (s : struct_decl) =
  closing_brace c
    (match (s.st_grows, List.rev (field_keys s)) with
     | Some sp, _ -> sp.hi
     | None, field :: _ -> field_end s field
     | None, [] -> s.st_span.hi)

let enum_close c (e : enum_decl) =
  closing_brace c
    (match (e.en_grows, List.rev e.en_variants) with
     | Some sp, _ -> sp.hi
     | None, (v, vsp, ts) :: _ -> variant_end e v vsp ts
     | None, [] -> e.en_span.hi)

(* The `..` at the end of a struct's or an enum's list, on its own line. *)
let grows c ~single prev = function
  | None -> ()
  | Some (sp : Span.t) ->
    ignore (leading c 4 ~prev:!prev sp.lo);
    new_line c 4;
    add c "..";
    if not single then trailing c sp.hi;
    prev := sp.hi

let iface_last_hi (i : iface_decl) =
  match List.rev i.if_methods with
  | (m, _, _, _) :: _ when List.mem_assoc m i.if_bodies -> (List.assoc m i.if_bodies).bspan.hi
  | (_, msp, ps, r) :: _ -> (
    match r with Some t -> t.tspan.hi | None -> ( match List.rev ps with p :: _ -> p.prm_ty.tspan.hi | [] -> msp.hi))
  | [] -> i.if_span.hi

(* Type parameters with their bounds: `[K: Key, V]`. *)
let bgens gs bounds =
  match gs with
  | [] -> ""
  | gs ->
    "[" ^ String.concat ", " (List.map (fun g -> match List.assoc_opt g bounds with Some bs -> g ^ ": " ^ String.concat " + " (List.map ty bs) | None -> g) gs) ^ "]"

let item c (it : item) =
  match it with
  | IType a ->
    new_line c 0;
    add c ((if a.ty_pub then "pub " else "") ^ "type " ^ a.ty_name ^ gens a.ty_gen ^ " = " ^ ty a.ty_body ^ (match a.ty_where with Some r -> " where " ^ refine_text r | None -> ""));
    trailing c (match a.ty_where with Some r -> r.rf_span.hi | None -> a.ty_body.tspan.hi)
  | IIface i ->
    new_line c 0;
    add c ((if i.if_pub then "pub " else "") ^ "interface " ^ i.if_name ^ gens i.if_gen ^ " {");
    let close = closing_brace c (iface_last_hi i) in
    let prev = ref (-1) in
    List.iter
      (fun (m, (msp : Span.t), ps, r) ->
        ignore (leading c 4 ~prev:!prev msp.lo);
        new_line c 4;
        let params = (if List.mem m i.if_mut_self then "mut self" else "self") :: List.map (fun p -> (if p.prm_mut then "mut " else "") ^ p.prm_name ^ ": " ^ ty p.prm_ty) ps in
        add c ("fn " ^ m ^ "(" ^ String.concat ", " params ^ ")" ^ match r with Some t -> " -> " ^ ty t | None -> "");
        let hi = match r with Some t -> t.tspan.hi | None -> ( match List.rev ps with p :: _ -> p.prm_ty.tspan.hi + 1 | [] -> msp.hi) in
        let hi =
          match List.assoc_opt m i.if_bodies with
          | Some b -> add c " "; block c 4 b; b.bspan.hi
          | None -> hi
        in
        trailing c hi;
        prev := hi)
      i.if_methods;
    if i.if_methods = [] then add c "}"
    else begin
      ignore (leading c 4 ~prev:!prev close);
      new_line c 0;
      add c "}"
    end;
    trailing c (close + 1)
  | IFn ({ fn_test = Some name; _ } as d) ->
    new_line c 0;
    add c ((if d.fn_bench then "bench" else "test") ^ " "
      ^ (if d.fn_span.lo < String.length c.src && c.src.[d.fn_span.lo] = '`' then slice c d.fn_span else "\"" ^ escape name ^ "\"") ^ " ");
    let cap p = p.prm_name ^ ": " ^ (if d.fn_virtual && p.prm_ty.tdesc = TyName ("Clock", []) then "virtual " else "") ^ ty p.prm_ty in
    if d.fn_params <> [] then add c ("(" ^ String.concat ", " (List.map cap d.fn_params) ^ ") ");
    if d.fn_forall <> [] then add c ("for all (" ^ String.concat ", " (List.map (fun p -> p.prm_name ^ ": " ^ ty p.prm_ty) d.fn_forall) ^ ") ");
    (match d.fn_table with
     | Some (p, cases) ->
       add c ("for " ^ pat p ^ " in ");
       head c 0 cases;
       add c " "
     | None -> ());
    block c 0 d.fn_body;
    trailing c d.fn_body.bspan.hi
  | IFn d ->
    new_line c 0;
    let params =
      List.map
        (fun p -> (if p.prm_mut then "mut " else "") ^ p.prm_name ^ ": " ^ ty p.prm_ty ^ match p.prm_default with Some e -> " = " ^ bare_slice c e.espan | None -> "")
        d.fn_params
    in
    add c ((if d.fn_pub then "pub " else "") ^ "fn " ^ d.fn_name ^ bgens d.fn_gen d.fn_bounds);
    if breaks_after_open c d.fn_span.hi '(' && params <> [] then begin
      add c "(";
      List.iter (fun p -> new_line c 4; add c (p ^ ",")) params;
      new_line c 0;
      add c ")"
    end
    else add c ("(" ^ String.concat ", " params ^ ")");
    (match d.fn_ret with Some t -> add c (" -> " ^ ty t) | None -> ());
    (* contracts, one a line, and the body's brace on a line of its own *)
    List.iter
      (fun (ens, e) ->
        new_line c 4;
        add c (if ens then "ensures " else "requires ");
        head c 4 e)
      d.fn_contracts;
    if d.fn_contracts = [] then add c " " else new_line c 0;
    block c 0 d.fn_body;
    trailing c d.fn_body.bspan.hi
  | IStruct s ->
    new_line c 0;
    add c ((if s.st_pub then "pub " else "") ^ "struct " ^ s.st_name ^ bgens s.st_gen s.st_bounds ^ " {");
    let close = struct_close c s in
    (* a struct written on one line keeps its trailing comment after the brace *)
    let single = not (has_newline c s.st_span.lo close) in
    let prev = ref (-1) in
    let attr = function Some asp -> " " ^ slice c asp | None -> "" in
    List.iter
      (fun (((f, (fsp : Span.t), t), own) as field) ->
        ignore (leading c 4 ~prev:!prev fsp.lo);
        new_line c 4;
        (* an embedded struct is written as its type alone; a field's
           attributes after its type, `@key` first *)
        let attrs =
          (match own with Some (_, _, asp) -> " " ^ slice c asp | None -> "")
          ^ attr (own_attr s.st_attr_of s.st_nums f fsp)
          ^ attr (own_attr s.st_attr_of s.st_tags f fsp)
          ^ attr (own_attr s.st_attr_of s.st_field_deprecated f fsp)
        in
        add c ((if pub_field s fsp then "pub " else "") ^ (if List.mem f s.st_embeds then ty t else f ^ ": " ^ ty t) ^ attrs ^ ",");
        let hi = field_end s field in
        if not single then trailing c hi;
        prev := hi)
      (field_keys s);
    grows c ~single prev s.st_grows;
    if s.st_fields = [] && s.st_grows = None then add c "}"
    else begin
      ignore (leading c 4 ~prev:!prev close);
      new_line c 0;
      add c "}"
    end;
    trailing c (close + 1)
  | IEnum e ->
    new_line c 0;
    add c ((if e.en_pub then "pub " else "") ^ "enum " ^ e.en_name ^ bgens e.en_gen e.en_bounds ^ " {");
    let close = enum_close c e in
    let single = not (has_newline c e.en_span.lo close) in
    let prev = ref (-1) in
    let attr = function Some asp -> " " ^ slice c asp | None -> "" in
    List.iter
      (fun (v, (vsp : Span.t), ts) ->
        ignore (leading c 4 ~prev:!prev vsp.lo);
        new_line c 4;
        let attrs =
          attr (own_attr e.en_attr_of e.en_nums v vsp) ^ attr (own_attr e.en_attr_of e.en_var_deprecated v vsp)
        in
        add c (v ^ (if ts = [] then "" else "(" ^ String.concat ", " (List.map ty ts) ^ ")") ^ attrs ^ ",");
        let hi = variant_end e v vsp ts in
        if not single then trailing c hi;
        prev := hi)
      e.en_variants;
    grows c ~single prev e.en_grows;
    if e.en_variants = [] && e.en_grows = None then add c "}"
    else begin
      ignore (leading c 4 ~prev:!prev close);
      new_line c 0;
      add c "}"
    end;
    trailing c (close + 1)

(* A `foreign "lib" { ... }` block: its declarations are consecutive items. *)
let foreign_sig (d : fn_decl) =
  let params = List.map (fun p -> (if p.prm_mut then "mut " else "") ^ p.prm_name ^ ": " ^ ty p.prm_ty) d.fn_params in
  let fo = Option.get d.fn_foreign in
  (* a variadic function's `...` goes back among its parameters *)
  let params =
    match fo.fvariadic with Some k -> List.filteri (fun i _ -> i < k) params @ [ "..." ] @ List.filteri (fun i _ -> i >= k) params | None -> params
  in
  (if d.fn_pub then "pub " else "") ^ (if fo.fblocking then "blocking " else "") ^ "fn " ^ d.fn_name ^ "(" ^ String.concat ", " params ^ ")"
  ^ (match d.fn_ret with Some t -> " -> " ^ ty t | None -> "")
  ^ if fo.fsym <> d.fn_name then " = \"" ^ escape fo.fsym ^ "\"" else ""

(* where the block's `foreign` keyword starts: the nearest line before [lo] that begins with it *)
let foreign_open c lo =
  let rec go k =
    if k <= 0 then 0
    else
      let ls = match String.rindex_from_opt c.src (k - 1) '\n' with Some j -> j + 1 | None -> 0 in
      let line = String.trim (String.sub c.src ls (min (String.length c.src - ls) 9)) in
      if String.starts_with ~prefix:"foreign" line then ls else if ls = 0 then 0 else go (ls - 1)
  in
  go lo

(* A C struct in a foreign block: on one line, unless it was written over several. *)
let foreign_struct c (s : struct_decl) =
  let close = struct_close c s in
  let head = (if s.st_pub then "pub " else "") ^ "struct " ^ s.st_name ^ " {" in
  let pub sp = if pub_field s sp then "pub " else "" in
  if not (has_newline c s.st_span.lo close) then
    add c (head ^ (if s.st_fields = [] then "}" else " " ^ String.concat ", " (List.map (fun (f, fsp, t) -> pub fsp ^ f ^ ": " ^ ty t) s.st_fields) ^ " }"))
  else begin
    add c head;
    let prev = ref (-1) in
    List.iter
      (fun (f, (fsp : Span.t), t) ->
        ignore (leading c 8 ~prev:!prev fsp.lo);
        new_line c 8;
        add c (pub fsp ^ f ^ ": " ^ ty t ^ ",");
        trailing c t.tspan.hi;
        prev := t.tspan.hi)
      s.st_fields;
    ignore (leading c 8 ~prev:!prev close);
    new_line c 4;
    add c "}"
  end;
  close + 1

let deprecated_of = function
  | IFn d -> d.fn_deprecated | IStruct s -> s.st_deprecated | IEnum e -> e.en_deprecated | IIface i -> i.if_deprecated | IType a -> a.ty_deprecated

let line_start c lo =
  let k = ref lo in
  while !k > 0 && c.src.[!k - 1] <> '\n' do decr k done;
  !k

(* The spans of an item's attributes, in the order they are written. *)
let attr_spans = function
  | IFn d -> List.sort (fun (a : Span.t) (b : Span.t) -> compare a.lo b.lo) (List.filter_map (Option.map snd) [ d.fn_deprecated; d.fn_convert ])
  | it ->
    let derive = match it with IStruct s -> Option.map snd s.st_derive | IEnum e -> Option.map snd e.en_derive | _ -> None in
    List.sort (fun (a : Span.t) (b : Span.t) -> compare a.lo b.lo) (List.filter_map Fun.id [ Option.map snd (deprecated_of it); derive ])

(* An item's attributes, `@deprecated(...)`, `@encode`, each on its own line
   above it, as written, then the comments between them and the item.
   [lo]: where the item's name is. *)
let item_attr c ind it lo =
  let rec go = function
    | [] -> ()
    | (asp : Span.t) :: rest ->
      new_line c ind;
      add c (slice c asp);
      (* a comment after attributes on one line goes after the last *)
      (match rest with (b : Span.t) :: _ when line_of c b.lo = line_of c asp.hi -> () | _ -> trailing c asp.hi);
      let upto = match rest with (b : Span.t) :: _ -> b.lo | [] -> line_start c lo in
      ignore (leading c ind ~prev:asp.hi upto);
      go rest
  in
  go (attr_spans it)

(* Where an item's text starts: its first attribute's line, or its own. *)
let item_line c it lo = line_start c (List.fold_left (fun m (s : Span.t) -> min m s.lo) lo (attr_spans it))

let foreign_block c lib (ds : item list) =
  new_line c 0;
  add c ("foreign \"" ^ escape lib ^ "\" {");
  let prev = ref (-1) in
  List.iter
    (fun it ->
      let lo = match it with IFn d -> d.fn_span.lo | IStruct s -> s.st_span.lo | _ -> 0 in
      let k = ref (item_line c it lo) in
      if !prev >= 0 && blank_between c !prev !k then blank c;
      let after = leading c 4 ~prev:!prev !k in
      if after >= 0 && !prev >= 0 && blank_between c after !k then blank c;
      item_attr c 4 it lo;
      new_line c 4;
      let hi =
        match it with
        | IFn d -> add c (foreign_sig d); d.fn_body.bspan.hi
        | IStruct s -> foreign_struct c s
        | _ -> !prev
      in
      trailing c hi;
      prev := hi)
    ds;
  let close = closing_brace c !prev in
  ignore (leading c 4 ~prev:!prev close);
  new_line c 0;
  add c "}";
  trailing c (close + 1);
  close + 1

let item_span c = function
  | IFn d -> (d.fn_span.lo, d.fn_body.bspan.hi)
  | IStruct s -> (s.st_span.lo, struct_close c s + 1)
  | IEnum e -> (e.en_span.lo, enum_close c e + 1)
  | IIface i -> (i.if_span.lo, closing_brace c (iface_last_hi i) + 1)
  | IType a -> (a.ty_span.lo, match a.ty_where with Some r -> r.rf_span.hi | None -> a.ty_body.tspan.hi)

(* Parse [src], first rewriting each field key written `as "key"`, the
   form `@key("key")` replaced, by the fix its E0130 carries. *)
let rec parse_migrating file src =
  Source.add file src;
  try (src, Parser.parse_file file src)
  with Diag.Fatal { code = "E0130"; fix = Some { edits = [ { at; replacement } ]; _ }; _ } ->
    parse_migrating file (String.sub src 0 at.lo ^ replacement ^ String.sub src at.hi (String.length src - at.hi))

(* [src] with `pub` on every field of each `pub struct`, which is what a
   field without one meant before fields could be private. A struct that has
   a `pub` field already was written since, and is left as it is. *)
let pub_fields file src =
  let src, (f : file) = parse_migrating file src in
  let at =
    List.concat_map
      (function
        | IStruct s when s.st_pub && s.st_pub_fields = [] -> List.map (fun (_, (sp : Span.t), _) -> sp.lo) s.st_fields
        | _ -> [])
      f.items
  in
  List.fold_left
    (fun src lo -> String.sub src 0 lo ^ "pub " ^ String.sub src lo (String.length src - lo))
    src
    (List.rev (List.sort compare at))

(* Format [src]; raises Diag.Fatal if it does not parse. [mark]: with
   [pub_fields] first. *)
let format ?(mark = false) ~file src =
  let src = if mark then pub_fields file src else src in
  let src, ({ uses; items } : file) = parse_migrating file src in
  let comments = List.sort compare !Lexer.comments in
  source := src;
  let c = { src; o = { lines = [] }; pending = comments } in
  let prev = ref (-1) in
  List.iter
    (fun (u : use_decl) ->
      let sp = u.u_span in
      ignore (leading c 0 ~prev:!prev sp.lo);
      new_line c 0;
      add c ("use " ^ u.u_path ^ match u.u_as with Some a -> " as " ^ a | None -> "");
      trailing c sp.hi;
      prev := sp.hi)
    uses;
  let nuses = List.length uses in
  (* consecutive declarations of one foreign block print as that block *)
  let foreign_lib = function
    | IFn { fn_foreign = Some { flib; _ }; _ } -> Some flib
    | IStruct { st_foreign = Some (l, _); _ } -> Some l
    | _ -> None
  in
  let rec groups = function
    | [] -> []
    | it :: rest when foreign_lib it <> None ->
      let lib = foreign_lib it in
      let rec take acc = function
        | it :: r when foreign_lib it = lib -> take (it :: acc) r
        | r -> (List.rev acc, r)
      in
      let ds, rest = take [ it ] rest in
      `Foreign (Option.get lib, ds) :: groups rest
    | it :: rest -> `Item it :: groups rest
  in
  let last_alias = ref false in
  List.iteri
    (fun i g ->
      let i = i + nuses in
      (* consecutive aliases stay together, like `use` lines, unless the author spaced them *)
      let alias = match g with `Item (IType _) -> true | _ -> false in
      let follows_alias = alias && !last_alias in
      last_alias := alias;
      match g with
      | `Foreign (lib, ds) ->
        let first = List.hd ds in
        let kw_lo = foreign_open c (item_line c first (match first with IFn d -> d.fn_span.lo | IStruct s -> s.st_span.lo | _ -> 0)) in
        if i > 0 then blank c;
        let after = leading c 0 ~prev:!prev kw_lo in
        if after >= 0 && List.length c.o.lines > 0 && blank_between c after kw_lo then blank c;
        prev := foreign_block c lib ds
      | `Item it ->
      let lo, _ = item_span c it in
      (* the item keyword starts a little before its name span *)
      let kw_lo = item_line c it lo in
      if i > 0 && not (follows_alias && not (blank_between c !prev kw_lo)) then blank c;
      let after = leading c 0 ~prev:!prev kw_lo in
      if after >= 0 && List.length c.o.lines > 0 && blank_between c after kw_lo then blank c;
      item_attr c 0 it lo;
      item c it;
      prev := snd (item_span c it))
    (groups items);
  (* comments after the last item *)
  ignore (leading c 0 ~prev:!prev max_int);
  let lines = List.rev_map (fun (ind, b) -> (ind, Buffer.contents b)) c.o.lines in
  (* drop leading blank lines and collapse runs of blank lines *)
  let rec squeeze prev_blank = function
    | [] -> []
    | (_, "") :: rest -> if prev_blank then squeeze true rest else (0, "") :: squeeze true rest
    | l :: rest -> l :: squeeze false rest
  in
  let lines = squeeze true lines in
  let lines = List.rev (match List.rev lines with (_, "") :: r -> r | r -> r) in
  String.concat "" (List.map (fun (ind, t) -> if t = "" then "\n" else String.make ind ' ' ^ t ^ "\n") lines)
