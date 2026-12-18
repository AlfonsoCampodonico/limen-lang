(* `json.encode(x)` and `json.decode(s)`, and `sql.decode(row)`,
   `db.all(text, params)`, `db.one(text, params)` and `sql.values(x)`: the
   compiler writes the conversion.

   The standard json module declares both as generic functions whose bodies
   never run, so the checker types every use like any call. Once a program
   has checked, this pass finds each use, takes the type it was used at, and
   writes ordinary Limen functions for that type and every type inside it,
   into the json module: `json.to$N(x: T) -> json.Value` (for a type that
   holds a type that holds itself, `json.put$N(x: T) -> List[json.Part]`,
   the text in pieces) and `json.from$N(v: json.Value, at: Str) -> Result[T, Str]`,
   built from the helpers at the end of json.lmn; for a type that holds
   itself also `json.step$N`, its decoder a step at a time. Each use is pointed at a wrapper,
   `json.encode$N` or `json.decode$N`, and the program is checked again with
   the new functions, so the C backend and `limen eval` run them as any
   other code. `$` cannot be written in source, so the names are the
   compiler's own.

   The type must be known where `encode` or `decode` is used: a type
   parameter is E0212, since this pass runs on the checked program, before
   lowering instantiates generic functions, and there the type is still a
   name. `shape.of()` (Deriving) is the way through a generic function: a
   `shape.Of[T]` is a value, passed like any other. Types that have no JSON form (capabilities, functions,
   channels, `Bytes`, arrays, maps without `Str` keys, `dyn` values, `()`)
   are E0212 too, naming where in the type they are.

   `yaml.encode(x)` and `yaml.decode(s)` are written by the same walk, into
   the yaml module, over `yaml.Node` in place of `json.Value`: yaml.lmn has
   helpers of the same names and shapes as json.lmn's, so only the module
   and its value type differ. A `json.Value` in a type yaml converts is the
   YAML of the same shape (yaml's `from_json` and `to_json`); a `yaml.Node`
   in a type json converts is E0212, since the json module cannot call
   yaml's.

   The sql and postgres modules' work the same way, for structs whose fields are Int,
   Float, Str, Bool, Bytes or an Option of one: `sql.row$N(row: Row) ->
   Result[T, IoError]` reads each field from the column of its key (its
   name, or its `as "key"`), and
   `sql.values$N(x: T) -> List[Value]` writes the fields in order. A use of
   `decode` or `values` is pointed at them; a call `db.all(...)` or
   `db.one(...)` becomes a call of a wrapper, `sql.all$N(db, ...)`.

   A type with `@encode` and `@decode` functions (`conversions`, checked
   before any of this) is a leaf that goes through its representation:
   its encoder calls the `@encode` function, then the representation's
   encoder, and its decoder the representation's decoder, then the
   `@decode` function (`through` in json.lmn, yaml.lmn and the row
   modules, which puts the error where it happened). A direction without
   its function is E0212 where it is used.

   `shape.of()` and `default()` are settled here too: each use is pointed at
   the function `@derive(shape)` or `@derive(default)` wrote for the type
   expected there (Deriving), E0133 when there is none. *)
open Ast
open Types

let sprintf = Printf.sprintf

(* A type with `@encode` and `@decode` functions (SPEC 19, json): the
   conversions treat it as a leaf that goes through its representation. *)
type conv = {
  c_ty : string; (* the type, a struct or enum *)
  c_gen : string list; (* its type parameters *)
  c_enc : string option; (* its `@encode` function, `fn(T) -> R` *)
  c_dec : string option; (* its `@decode` function, `fn(R) -> Result[T, Str]` *)
  c_rep : ty list -> ty; (* R, for the type with these type arguments *)
}

(* A type by its name and arguments, as errors name it: its own type
   parameters for a conversion of every [Box[T]]. *)
let params gen = List.map (fun g -> TNamed (g, [])) gen
let conv_shown c = show (TNamed (c.c_ty, params c.c_gen))
let rep_shown c = show (c.c_rep (params c.c_gen))

type st = {
  q : string; (* the module's name in this program: "json" or "std/json", "yaml", "sql", ... *)
  vt : string; (* its value type, converted as it is: "Value" for json, "Node" for yaml *)
  other : string;
      (* the other one's, as named here, "" when it is not loaded: yaml
         converts a json.Value as the YAML of the same shape, and json, which
         cannot call yaml, refuses a yaml.Node. toml's is toml.Value, which
         its conversions, over toml's own Node, hold as it is *)
  foreign : string list;
      (* the value types of the other formats, which this one has no form
         for: json's and yaml's toml.Value, toml's json.Value and yaml.Node *)
  fallible : bool;
      (* `encode` gives a Result, as toml's does: not every value is a
         document, and TOML has no null *)
  mutable sp : span; (* the use being expanded, for every node written *)
  structs : (string, struct_decl) Hashtbl.t;
  enums : (string, enum_decl) Hashtbl.t;
  convs : (string, conv) Hashtbl.t; (* the types with `@encode` or `@decode`, by name *)
  names : (string, int) Hashtbl.t; (* a type, shown -> its number *)
  cyc : (string, bool) Hashtbl.t; (* [cyclic]'s answers, by type shown *)
  pln : (string, bool) Hashtbl.t; (* [plain]'s *)
  mutable count : int;
  mutable out : item list; (* reversed *)
  mutable diags : Diag.t list;
}

exception Unsupported of string

let ex st d = { edesc = d; espan = st.sp; ety = TUnit; einst = []; ecallee = None }
let var st n = ex st (EVar n)
let call st f args = ex st (ECall (var st f, args))
let str st s = ex st (EStr [ SPLit s ])
let jf st n = st.q ^ "." ^ n
let te st d = { tdesc = d; tspan = st.sp }
let pat st d = { pdesc = d; pspan = st.sp }
let block st stmts tail = { stmts; tail = Some tail; bspan = st.sp }
let try_ st e = ex st (ETry (e, None))

(* A type as written, for a generated function's parameters and result. *)
let rec written st t =
  match repr t with
  | TInt -> te st (TyName ("Int", []))
  | TFloat -> te st (TyName ("Float", []))
  | TFloat32 -> te st (TyName ("Float32", []))
  | TBool -> te st (TyName ("Bool", []))
  | TStr -> te st (TyName ("Str", []))
  | TBytes -> te st (TyName ("Bytes", []))
  | TFixed _ as t -> te st (TyName (show t, []))
  | TUnit -> te st TyUnit
  | TList a -> te st (TyName ("List", [ written st a ]))
  | TMap (k, v) -> te st (TyName ("Map", [ written st k; written st v ]))
  | TSimd (l, n) when (match repr n with TLen _ -> true | _ -> false) ->
    let k = match repr n with TLen k -> k | _ -> 0 in
    te st (TyName ("Simd", [ written st l; te st (TyInt k) ]))
  | TNamed (n, args) -> te st (TyName (n, List.map (written st) args))
  | t -> raise (Unsupported (show t))

(* The type of a declared field or payload, with the declaration's type
   parameters replaced by [env]. Names are qualified once modules load, and
   aliases are gone. *)
let rec field_ty env (t : ty_expr) =
  match t.tdesc with
  | TyUnit -> TUnit
  | TyName (n, []) when List.mem_assoc n env -> List.assoc n env
  | TyName (("Int" | "Int64"), []) -> TInt
  | TyName (n, []) when fixed_of_name n <> None -> Option.get (fixed_of_name n)
  | TyName ("Float", []) -> TFloat
  | TyName ("Float32", []) -> TFloat32
  | TyName ("Bool", []) -> TBool
  | TyName ("Str", []) -> TStr
  | TyName ("Bytes", []) -> TBytes
  | TyName ("List", [ a ]) -> TList (field_ty env a)
  | TyName ("Map", [ k; v ]) -> TMap (field_ty env k, field_ty env v)
  | TyName ("Simd", [ l; { tdesc = TyInt k; _ } ]) -> TSimd (field_ty env l, TLen k)
  | TyName ("Simd", [ l; { tdesc = TyName (g, []); _ } ]) when List.mem_assoc g env -> TSimd (field_ty env l, List.assoc g env)
  | TyName (n, _) when List.exists (fun c -> cap_name c = n) all_caps -> raise (Unsupported (sprintf "`%s`" n))
  | TyName (("Array" | "dyn" | "Chan" | "Atomic" | "Shared" | "Group") as n, _) -> raise (Unsupported (sprintf "`%s`" n))
  | TyName (n, args) -> TNamed (n, List.map (field_ty env) args)
  | TyFn _ | TyMut _ -> raise (Unsupported "a function")
  | TyInt _ -> raise (Unsupported "a number")

let value_ty st = TNamed (jf st st.vt, [])

(* What a type holds, for [cyclic]: nothing for a type converted by a
   helper, and nothing when a part has no JSON form (that is reported when
   its conversion is written). *)
let kids st t =
  try
    match repr t with
    | TNamed (n, args) when Hashtbl.mem st.convs n -> [ (Hashtbl.find st.convs n).c_rep args ]
    | TNamed (n, []) when n = jf st st.vt || (st.other <> "" && n = st.other) || List.mem n st.foreign -> []
    | TNamed ("Option", [ a ]) | TList a | TMap (_, a) | TSimd (a, _) -> [ a ]
    | TNamed (n, args) when is_tuple_name n -> args
    | TNamed (n, args) when Hashtbl.mem st.structs n ->
      let sd = Hashtbl.find st.structs n in
      let env = List.combine sd.st_gen args in
      List.map (fun (_, _, fte) -> field_ty env fte) sd.st_fields
    | TNamed (n, args) when Hashtbl.mem st.enums n ->
      let ed = Hashtbl.find st.enums n in
      let env = List.combine ed.en_gen args in
      List.concat_map (fun (_, _, ts) -> List.map (field_ty env) ts) ed.en_variants
    | _ -> []
  with Unsupported _ | Invalid_argument _ -> []

(* Every type reachable from [t] whose answer is not known yet, answered at
   once: the strongly connected parts of the graph of what holds what
   (Tarjan), a type holding itself when its part has more than one type or
   it holds itself directly. Linear in the types, where asking each type
   alone would be quadratic. *)
let classify st t =
  let idx = Hashtbl.create 16 and low = Hashtbl.create 16 and on = Hashtbl.create 16 in
  let stack = ref [] and next = ref 0 in
  let rec connect v =
    let k = show v in
    Hashtbl.replace idx k !next;
    Hashtbl.replace low k !next;
    incr next;
    stack := v :: !stack;
    Hashtbl.replace on k ();
    List.iter
      (fun w ->
        let wk = show w in
        if Hashtbl.mem st.cyc wk then ()
        else if not (Hashtbl.mem idx wk) then begin
          connect w;
          Hashtbl.replace low k (min (Hashtbl.find low k) (Hashtbl.find low wk))
        end
        else if Hashtbl.mem on wk then Hashtbl.replace low k (min (Hashtbl.find low k) (Hashtbl.find idx wk)))
      (kids st v);
    if Hashtbl.find low k = Hashtbl.find idx k then begin
      let rec pop acc =
        match !stack with
        | u :: rest ->
          stack := rest;
          Hashtbl.remove on (show u);
          if show u = k then u :: acc else pop (u :: acc)
        | [] -> acc
      in
      let part = pop [] in
      let many = List.length part > 1 in
      List.iter
        (fun u ->
          let uk = show u in
          Hashtbl.replace st.cyc uk (many || List.exists (fun w -> show w = uk) (kids st u)))
        part
    end
  in
  if not (Hashtbl.mem st.cyc (show t)) then connect t

(* Does [t] hold itself? Then a value can be as deep as it is long, so its
   encoder leaves those parts for later and its decoder goes a step at a
   time (json.lmn), rather than recursing once per level. *)
let cyclic st t =
  classify st t;
  Hashtbl.find st.cyc (show t)

(* Is no type that holds itself inside [t], [t] included? Then its values
   are only so deep, and it is encoded as before: a json.Value, then
   `stringify`. A type that is not inside itself has parts that are not
   inside it either, so this recursion ends. *)
let rec plain st t =
  let k = show t in
  match Hashtbl.find_opt st.pln k with
  | Some b -> b
  | None ->
    let b = (not (cyclic st t)) && List.for_all (plain st) (kids st t) in
    Hashtbl.replace st.pln k b;
    b

(* The encoder and decoder of [t], as function names: a helper of json.lmn
   for the simple types, written ones otherwise. The encoder of a plain
   type is `to$N`, giving a json.Value; any other's is `put$N`, giving the
   text in pieces. A type that holds itself has a third, its decoder a step
   at a time, `step$N`. *)
let rec coders st t : string * string =
  match repr t with
  | TInt -> (jf st "of_int", jf st "from_int")
  | TFixed _ as t -> (jf st ("of_" ^ String.lowercase_ascii (show t)), jf st ("from_" ^ String.lowercase_ascii (show t)))
  | TFloat -> (jf st "of_float", jf st "from_float")
  | TFloat32 -> (jf st "of_float32", jf st "from_float32")
  | TStr -> (jf st "of_str", jf st "from_str")
  | TBool -> (jf st "of_bool", jf st "from_bool")
  | TNamed (n, []) when n = jf st st.vt -> (jf st "of_value", jf st "from_itself")
  | TNamed (n, []) when st.other <> "" && n = st.other ->
    if st.vt = "Node" then (jf st "of_other", jf st "from_other") else raise (Unsupported (sprintf "`%s`" (show t)))
  | TNamed (n, []) when List.mem n st.foreign -> raise (Unsupported (sprintf "`%s`" (show t)))
  | t -> (
    let key = show t in
    let enc_name k = jf st (sprintf (if plain st t then "to$%d" else "put$%d") k) in
    match Hashtbl.find_opt st.names key with
    | Some k -> (enc_name k, jf st (sprintf "from$%d" k))
    | None ->
      st.count <- st.count + 1;
      let k = st.count in
      Hashtbl.replace st.names key k;
      let put = enc_name k and from = jf st (sprintf "from$%d" k) in
      let enc, dec, step = bodies st t in
      let fn ?(gen = []) name params ret body =
        IFn
          { fn_name = name; fn_span = st.sp; fn_gen = gen; fn_params = params; fn_ret = Some ret; fn_body = body;
            fn_test = None; fn_bench = false; fn_virtual = false; fn_table = None; fn_forall = []; fn_contracts = []; fn_pub = false; fn_bounds = [];
            fn_foreign = None; fn_deprecated = None; fn_convert = None }
      in
      let prm n t = { prm_name = n; prm_span = st.sp; prm_ty = t; prm_default = None; prm_mut = false } in
      let parts = te st (TyName ("List", [ te st (TyName (jf st "Part", [])) ])) in
      let result = written st (TNamed ("Result", [ t; TStr ])) in
      let dec_params = [ prm "v" (written st (value_ty st)); prm "at" (written st TStr) ] in
      let encoder = fn put [ prm "x" (written st t) ] (if plain st t then written st (value_ty st) else parts) enc in
      (match step with
       | None -> st.out <- fn from dec_params result dec :: encoder :: st.out
       | Some body ->
         (* the decoder runs the steps *)
         let start = call st (jf st "stop") [ var st "r" ] in
         let dec = block st [] (call st (jf st "run") [ call st (jf st (sprintf "step$%d" k)) [ var st "v"; var st "at"; ex st (EClosure ([ ("r", None, st.sp) ], start)) ] ]) in
         let next = te st (TyName (jf st "Next", [ te st (TyName ("R$", [])) ])) in
         let kont = te st (TyFn ([ result ], next)) in
         let stepper = fn ~gen:[ "R$" ] (jf st (sprintf "step$%d" k)) (dec_params @ [ prm "k" kont ]) next body in
         st.out <- fn from dec_params result dec :: stepper :: encoder :: st.out);
      (put, from))

and step_name st t = jf st (sprintf "step$%d" (Hashtbl.find st.names (show t)))

(* The bodies of [t]'s encoder (of `x`) and decoder (of `v` at `at`), and
   when [t] holds itself, its decoder a step at a time (of `v` at `at`, on
   to `k`). The parts' conversions are written first, in order. *)
and bodies st t : block * block * block option =
  let x = var st "x" and v = var st "v" and at = var st "at" in
  let fnv n = var st n in
  let only e = block st [] e in
  let ok e = call st "Ok" [ e ] in
  let int n = ex st (EInt (Int64.of_int n)) in
  let need ts = List.iter (fun a -> ignore (coders st a)) ts in
  (* old encoder: a part's Value *)
  let enc_of a e = let p, _ = coders st a in call st p [ e ] in
  (* the pieces of a part: a plain one's Value as text, later when it holds
     itself *)
  let put_of a e =
    let p, _ = coders st a in
    let simple = match repr a with TInt -> Some "put_int" | TFloat -> Some "put_float" | TStr -> Some "put_str" | TBool -> Some "put_bool" | TNamed (n, []) when n = jf st st.vt -> Some "put_value" | TNamed (n, []) when st.other <> "" && n = st.other -> Some "put_other" | _ -> None in
    match simple with
    | Some h -> call st (jf st h) [ e ]
    | None ->
    if plain st a then call st (jf st "put_value") [ call st p [ e ] ]
    else if cyclic st a then call st (jf st "later") [ ex st (EClosure ([], call st p [ e ])) ]
    else call st p [ e ]
  in
  let fields_obj fs = call st (jf st "of_fields") [ ex st (EList (List.map (fun (n, e) -> call st (jf st "field") [ str st n; e ]) fs)) ] in
  let list_of es = call st (jf st "of_list") [ ex st (EList es) ] in
  let pl = plain st t in
  let dec_of a v at = let _, d = coders st a in try_ st (call st d [ v; at ]) in
  let items_of n v at decs =
    let s = { sdesc = SLet (false, "items", st.sp, None, try_ st (call st (jf st "from_items") [ v; at; int n ])); sspan = st.sp } in
    let es = List.mapi (fun i t -> dec_of t (ex st (EIndex (var st "items", int i))) (call st (jf st "item_at") [ at; int i ])) decs in
    (s, es)
  in
  (* a step at a time: [kont e] hands e on, [seq parts made] decodes the
     parts in order, each [(type, direct, by_step)] binding d0, d1, ...,
     then hands on [made] *)
  let go e = call st (jf st "go") [ ex st (EClosure ([], e)) ] in
  let kont e = go (call st "k" [ e ]) in
  let fail = { apat = pat st (PVariant (None, "Err", [ pat st (PBind "e") ])); aguard = None; abody = kont (call st "Err" [ var st "e" ]) } in
  let on_ok r name body =
    let bind = if name = "_" then PWild else PBind name in
    ex st (EMatch (r, [ { apat = pat st (PVariant (None, "Ok", [ pat st bind ])); aguard = None; abody = body }; fail ]))
  in
  let seq parts made =
    let rec loop i = function
      | [] -> kont made
      | (a, direct, by_step) :: rest ->
        let name = sprintf "d%d" i in
        if cyclic st a then go (by_step (ex st (EClosure ([ ("r", None, st.sp) ], on_ok (var st "r") name (loop (i + 1) rest)))))
        else on_ok (direct ()) name (loop (i + 1) rest)
    in
    loop 0 parts
  in
  let ds n = List.init n (fun i -> var st (sprintf "d%d" i)) in
  (* the parts of an array of exactly [ts] items at [at] *)
  let item_parts at ts =
    List.mapi
      (fun i a ->
        let iv = ex st (EIndex (var st "items", int i)) and iat = call st (jf st "item_at") [ at; int i ] in
        (a, (fun () -> call st (snd (coders st a)) [ iv; iat ]), fun kk -> call st (step_name st a) [ iv; iat; kk ]))
      ts
  in
  let items_then v at ts made = on_ok (call st (jf st "from_items") [ v; at; int (List.length ts) ]) "items" (seq (item_parts at ts) made) in
  let self = cyclic st t in
  match repr t with
  | TNamed (n, args) when Hashtbl.mem st.convs n ->
    (* through the representation, which holds its type again only through
       a type argument (E0129 otherwise); a direction without its function
       is never used (E0212), and is written as a stand-in *)
    let c = Hashtbl.find st.convs n in
    let r = c.c_rep args in
    (try need [ r ] with Unsupported w -> raise (Unsupported (sprintf "%s through the representation of `%s`" w (show t))));
    let enc =
      match c.c_enc with
      | Some f -> let y = call st f [ x ] in if pl then enc_of r y else put_of r y
      | None -> if pl then call st (jf st "of_str") [ str st "" ] else call st (jf st "put_str") [ str st "" ]
    in
    let dec =
      match c.c_dec with
      | Some f -> call st (jf st "through") [ call st (snd (coders st r)) [ v; at ]; at; fnv f ]
      | None -> call st "Err" [ str st "" ]
    in
    let step () =
      let made = match c.c_dec with Some f -> call st (jf st "through") [ var st "r"; at; fnv f ] | None -> call st "Err" [ str st "" ] in
      only (go (call st (step_name st r) [ v; at; ex st (EClosure ([ ("r", None, st.sp) ], kont made)) ]))
    in
    (only enc, only dec, if self then Some (step ()) else None)
  | TNamed ("Option", [ a ]) ->
    need [ a ];
    let e, d = coders st a in
    ( only (if pl then call st (jf st "of_option") [ x; fnv e ] else call st (jf st "put_option") [ x; fnv e ]),
      only (call st (jf st "from_option") [ v; at; fnv d ]),
      if self then Some (only (call st (jf st "option_k") [ v; at; fnv (step_name st a); var st "k" ])) else None )
  | TList a ->
    need [ a ];
    let e, d = coders st a in
    ( only (if pl then call st (jf st "of_list") [ ex st (EMethod (x, "map", st.sp, [ fnv e ])) ] else call st (jf st "put_list") [ x; fnv e ]),
      only (call st (jf st "from_list") [ v; at; fnv d ]),
      if self then Some (only (call st (jf st "list_k") [ v; at; fnv (step_name st a); var st "k" ])) else None )
  | TMap (k, a) -> (
    match repr k with
    | TStr ->
      need [ a ];
      let e, d = coders st a in
      ( only (if pl then call st (jf st "of_map") [ x; fnv e ] else call st (jf st "put_map") [ x; fnv e ]),
        only (call st (jf st "from_map") [ v; at; fnv d ]),
        if self then Some (only (call st (jf st "map_k") [ v; at; fnv (step_name st a); var st "k" ])) else None )
    | k -> raise (Unsupported (sprintf "`%s` (a map's keys must be `Str`)" (show (TMap (k, a))))))
  | TNamed (n, args) when is_tuple_name n ->
    need args;
    let enc =
      if pl then list_of (List.mapi (fun i a -> enc_of a (ex st (EField (x, string_of_int i, st.sp)))) args)
      else call st (jf st "put_items") [ ex st (EList (List.mapi (fun i a -> put_of a (ex st (EField (x, string_of_int i, st.sp)))) args)) ]
    in
    let s, es = items_of (List.length args) v at args in
    let build es = ex st (EStruct (n, st.sp, List.mapi (fun i e -> (string_of_int i, st.sp, e)) es)) in
    (only enc, block st [ s ] (ok (build es)), if self then Some (only (items_then v at args (ok (build (ds (List.length args)))))) else None)
  | TSimd (l, n) ->
    (* an array of its lanes, exactly as many as it has: lanes are
       numbers or Bools, so it never holds itself *)
    let k = match repr n with TLen k -> k | _ -> raise (Unsupported "a `Simd` whose number of lanes is a type parameter") in
    need [ l ];
    let lanes = List.init k (fun _ -> l) in
    let lane i = ex st (EIndex (x, int i)) in
    let enc = if pl then list_of (List.mapi (fun i a -> enc_of a (lane i)) lanes) else call st (jf st "put_items") [ ex st (EList (List.mapi (fun i a -> put_of a (lane i)) lanes)) ] in
    let s, es = items_of k v at lanes in
    (* the lanes as a list literal where the Simd is expected *)
    let r = { sdesc = SLet (false, "r", st.sp, Some (written st t), ex st (EList es)); sspan = st.sp } in
    (only enc, block st [ s; r ] (ok (var st "r")), None)
  | TNamed (n, args) when Hashtbl.mem st.structs n ->
    let sd = Hashtbl.find st.structs n in
    let env = List.combine sd.st_gen args in
    let fs = List.map (fun (f, _, fte) -> (f, field_ty env fte)) sd.st_fields in
    need (List.map snd fs);
    (* a field is read and written by its key, `as "key"` or its name *)
    let key f = str st (field_key sd f) in
    (* a field that is None is left out: a struct with an Option field
       builds each field as an Option, `x.f.map(|o| ...)` for an Option
       field and `Some(...)` for the others *)
    let opt_of ft = match repr ft with TNamed ("Option", [ a ]) -> Some a | _ -> None in
    let some e = call st (jf st "some") [ e ] in
    let mapped f body = ex st (EMethod (ex st (EField (x, f, st.sp)), "map", st.sp, [ ex st (EClosure ([ ("o", None, st.sp) ], body (var st "o"))) ])) in
    let enc =
      if List.exists (fun (_, ft) -> opt_of ft <> None) fs then
        if pl then
          call st (jf st "of_some_fields")
            [ ex st
                (EList
                   (List.map
                      (fun (f, ft) ->
                        let fld e = call st (jf st "field") [ key f; e ] in
                        match opt_of ft with
                        | Some a -> mapped f (fun o -> fld (enc_of a o))
                        | None -> some (fld (enc_of ft (ex st (EField (x, f, st.sp))))))
                      fs)) ]
        else
          call st (jf st "put_some_fields")
            [ ex st (EList (List.map (fun (f, _) -> key f) fs));
              ex st
                (EList
                   (List.map
                      (fun (f, ft) ->
                        match opt_of ft with
                        | Some a -> mapped f (fun o -> put_of a o)
                        | None -> some (put_of ft (ex st (EField (x, f, st.sp)))))
                      fs)) ]
      else if pl then fields_obj (List.map (fun (f, ft) -> (field_key sd f, enc_of ft (ex st (EField (x, f, st.sp))))) fs)
      else
      call st (jf st "put_fields")
        [ ex st (EList (List.map (fun (f, _) -> key f) fs)); ex st (EList (List.map (fun (f, ft) -> put_of ft (ex st (EField (x, f, st.sp)))) fs)) ]
    in
    let check = { sdesc = SExpr (try_ st (call st (jf st "need_object") [ v; at ])); sspan = st.sp } in
    let dec =
      ex st
        (EStruct
           ( n, st.sp,
             List.map
               (fun (f, ft) -> (f, st.sp, try_ st (call st (jf st "member") [ v; at; key f; fnv (snd (coders st ft)) ])))
               fs ))
    in
    let step () =
      let parts =
        List.map
          (fun (f, ft) ->
            ( ft,
              (fun () -> call st (jf st "member") [ v; at; key f; fnv (snd (coders st ft)) ]),
              fun kk -> call st (jf st "member_k") [ v; at; key f; fnv (step_name st ft); kk ] ))
          fs
      in
      let made = ok (ex st (EStruct (n, st.sp, List.mapi (fun i (f, _) -> (f, st.sp, var st (sprintf "d%d" i))) fs))) in
      only (on_ok (call st (jf st "need_object") [ v; at ]) "_" (seq parts made))
    in
    (only enc, block st [ check ] (ok dec), if self then Some (step ()) else None)
  | TNamed (n, args) when Hashtbl.mem st.enums n ->
    let ed = Hashtbl.find st.enums n in
    let env = List.combine ed.en_gen args in
    let vs = List.map (fun (vn, _, ts) -> (vn, List.map (field_ty env) ts)) ed.en_variants in
    need (List.concat_map snd vs);
    let arms =
      List.map
        (fun (vn, ts) ->
          let names = List.mapi (fun i _ -> sprintf "p%d" i) ts in
          let body =
            match ts with
            | [] when pl -> call st (jf st "of_str") [ str st vn ]
            | [ a ] when pl -> call st (jf st "of_variant") [ str st vn; enc_of a (var st "p0") ]
            | _ when pl -> call st (jf st "of_variant") [ str st vn; list_of (List.map2 (fun a p -> enc_of a (var st p)) ts names) ]
            | [] -> call st (jf st "put_str") [ str st vn ]
            | [ a ] -> call st (jf st "put_variant") [ str st vn; put_of a (var st "p0") ]
            | _ -> call st (jf st "put_variant") [ str st vn; call st (jf st "put_items") [ ex st (EList (List.map2 (fun a p -> put_of a (var st p)) ts names)) ] ]
          in
          { apat = pat st (PVariant (Some n, vn, List.map (fun p -> pat st (PBind p)) names)); aguard = None; abody = body })
        vs
    in
    let enc = ex st (EMatch (x, arms)) in
    let got = var st "got" in
    let name = ex st (EField (got, "0", st.sp)) and payload = ex st (EField (got, "1", st.sp)) in
    let inner = call st (jf st "inside") [ at; name ] in
    let darms =
      List.map
        (fun (vn, ts) ->
          let made =
            match ts with
            | [] -> ok (ex st (EField (var st n, vn, st.sp)))
            | [ a ] -> ok (ex st (EMethod (var st n, vn, st.sp, [ dec_of a payload inner ])))
            | _ ->
              let s, es = items_of (List.length ts) payload inner ts in
              ex st (EBlock (block st [ s ] (ok (ex st (EMethod (var st n, vn, st.sp, es))))))
          in
          { apat = pat st (PStr vn); aguard = None; abody = made })
        vs
    in
    let names = String.concat ", " (List.map (fun (vn, _) -> sprintf "`%s`" vn) vs) in
    let other = { apat = pat st PWild; aguard = None; abody = call st "Err" [ call st (jf st "no_variant") [ at; name; str st names ] ] } in
    let s = { sdesc = SLet (false, "got", st.sp, None, try_ st (call st (jf st "from_variant") [ v; at ])); sspan = st.sp } in
    let step () =
      let sarms =
        List.map
          (fun (vn, ts) ->
            let made es = ok (if ts = [] then ex st (EField (var st n, vn, st.sp)) else ex st (EMethod (var st n, vn, st.sp, es))) in
            let body =
              match ts with
              | [] -> kont (made [])
              | [ a ] -> seq [ (a, (fun () -> call st (snd (coders st a)) [ payload; inner ]), fun kk -> call st (step_name st a) [ payload; inner; kk ]) ] (made (ds 1))
              | _ -> items_then payload inner ts (made (ds (List.length ts)))
            in
            { apat = pat st (PStr vn); aguard = None; abody = body })
          vs
      in
      let other = { apat = pat st PWild; aguard = None; abody = kont (call st "Err" [ call st (jf st "no_variant") [ at; name; str st names ] ]) } in
      only (on_ok (call st (jf st "from_variant") [ v; at ]) "got" (ex st (EMatch (name, sarms @ [ other ]))))
    in
    (only enc, block st [ s ] (ex st (EMatch (name, darms @ [ other ]))), if self then Some (step ()) else None)
  | t -> raise (Unsupported (sprintf "`%s`" (show t)))

(* ---------- SQL rows ---------- *)

(* The helper suffix for a column type, if [t] is one. *)
let column t = match repr t with TInt -> Some "int" | TFixed _ as t -> Some (String.lowercase_ascii (show t)) | TFloat -> Some "float" | TStr -> Some "str" | TBool -> Some "bool" | TBytes -> Some "bytes" | _ -> None

(* The struct's name without its module, for errors. *)
let short n = match String.rindex_opt n '.' with Some i -> String.sub n (i + 1) (String.length n - i - 1) | None -> n

(* The reader and writer of the struct [t] as rows, `sql.row$N` and
   `sql.values$N`, written the first time [t] is asked for. [st.q] is the
   sql module's name here. *)
let row_coders st t : string * string =
  let key = "row " ^ show t in
  match Hashtbl.find_opt st.names key with
  | Some k -> (jf st (sprintf "row$%d" k), jf st (sprintf "values$%d" k))
  | None -> (
    match repr t with
    | TNamed (n, args) when Hashtbl.mem st.structs n && not (is_tuple_name n) ->
      let sd = Hashtbl.find st.structs n in
      let env = List.combine sd.st_gen args in
      let fs =
        List.map
          (fun (f, _, fte) ->
            try (f, field_ty env fte)
            with Unsupported w -> raise (Unsupported (sprintf "its field `%s` holds %s, which is not a column type" f w)))
          sd.st_fields
      in
      let owner = short n in
      let row = var st "row" and x = var st "x" in
      let parts =
        List.map
          (fun (f, ft) ->
            (* the column of the field's key, `as "key"` or its name *)
            let col = field_key sd f in
            let path = owner ^ "." ^ f in
            let at k = try_ st (call st (jf st (k ^ "_at")) [ row; str st col; str st path ]) in
            let value = ex st (EField (x, f, st.sp)) in
            (* a type with `@encode`/`@decode` is a column of its
               representation; a direction without its function is never
               used (E0212), and is written as a stand-in *)
            let conv a =
              match repr a with
              | TNamed (n, args) when Hashtbl.mem st.convs n -> (
                let c = Hashtbl.find st.convs n in
                let r = c.c_rep args in
                match column r with
                | Some k -> Some (c, k)
                | None ->
                  raise
                    (Unsupported (sprintf "its field `%s` is a `%s`, represented as `%s`, which is not a column type" f (show ft) (show r))))
              | _ -> None
            in
            let stub_read = try_ st (call st "Err" [ call st "Failed" [ str st "" ] ]) and stub_write = call st (jf st "of_str") [ str st "" ] in
            match (column ft, repr ft) with
            | Some k, _ -> (try_ st (call st (jf st "required") [ at k; str st col; str st path ]), call st (jf st ("of_" ^ k)) [ value ])
            | None, TNamed ("Option", [ a ]) when column a <> None ->
              let k = Option.get (column a) in
              (at k, call st (jf st "of_option") [ value; var st (jf st ("of_" ^ k)) ])
            | None, _ when conv ft <> None ->
              let c, k = Option.get (conv ft) in
              ( (match c.c_dec with
                 | Some d ->
                   try_ st (call st (jf st "through") [ try_ st (call st (jf st "required") [ at k; str st col; str st path ]); var st d; str st col; str st path ])
                 | None -> stub_read),
                match c.c_enc with Some e -> call st (jf st ("of_" ^ k)) [ call st e [ value ] ] | None -> stub_write )
            | None, TNamed ("Option", [ a ]) when conv a <> None ->
              let c, k = Option.get (conv a) in
              ( (match c.c_dec with
                 | Some d -> try_ st (call st (jf st "through_option") [ at k; var st d; str st col; str st path ])
                 | None -> stub_read),
                match c.c_enc with
                | Some e -> call st (jf st "of_option") [ ex st (EMethod (value, "map", st.sp, [ var st e ])); var st (jf st ("of_" ^ k)) ]
                | None -> stub_write )
            | _ -> raise (Unsupported (sprintf "its field `%s` is a `%s`, which is not a column type" f (show ft))))
          fs
      in
      st.count <- st.count + 1;
      let k = st.count in
      Hashtbl.replace st.names key k;
      let reader = jf st (sprintf "row$%d" k) and writer = jf st (sprintf "values$%d" k) in
      let fn name params ret body =
        IFn
          { fn_name = name; fn_span = st.sp; fn_gen = []; fn_params = params; fn_ret = Some ret; fn_body = body;
            fn_test = None; fn_bench = false; fn_virtual = false; fn_table = None; fn_forall = []; fn_contracts = []; fn_pub = false; fn_bounds = [];
            fn_foreign = None; fn_deprecated = None; fn_convert = None }
      in
      let prm n t = { prm_name = n; prm_span = st.sp; prm_ty = t; prm_default = None; prm_mut = false } in
      let value_list = TList (TNamed (jf st "Value", [])) in
      let made = ex st (EStruct (n, st.sp, List.map2 (fun (f, _) (r, _) -> (f, st.sp, r)) fs parts)) in
      st.out <-
        fn writer [ prm "x" (written st t) ] (written st value_list) (block st [] (ex st (EList (List.map snd parts))))
        :: fn reader [ prm "row" (written st (TNamed (jf st "Row", []))) ] (written st (TNamed ("Result", [ t; TNamed ("IoError", []) ])))
             (block st [] (call st "Ok" [ made ]))
        :: st.out;
      (reader, writer)
    | _ -> raise (Unsupported "it is not a struct"))

(* ---------- protobuf ---------- *)

(* What a type has no protobuf form for: the words after "cannot convert
   `T`: ". *)
exception Proto_no of string

(* The helper suffix and wire type of a scalar: protobuf's int64, int32,
   uint32, uint64, bool, double, string and bytes. `Int8` and `Int16` go
   as int32, and `UInt8` and `UInt16` as uint32, checked on decode. *)
let proto_scalar t =
  match repr t with
  | TInt -> Some ("int", 0)
  | TFixed _ as t -> Some (String.lowercase_ascii (show t), 0)
  | TBool -> Some ("bool", 0)
  | TFloat -> Some ("double", 1)
  | TStr -> Some ("str", 2)
  | TBytes -> Some ("bytes", 2)
  | _ -> None

(* The helper suffix and wire type of a number written as `@field(n, kind)`
   says, or None when protobuf has no such kind for it. *)
let proto_kind t kind =
  match (kind, proto_scalar t) with
  | "sint", Some (("int" | "int32") as s, _) -> Some ("sint_" ^ s, 0)
  | "fixed", Some ("uint32", _) -> Some ("fixed_uint32", 5)
  | "fixed", Some ("uint64", _) -> Some ("fixed_uint64", 1)
  | "sfixed", Some ("int", _) -> Some ("sfixed_int", 1)
  | "sfixed", Some ("int32", _) -> Some ("sfixed_int32", 5)
  | "float", Some ("double", _) -> Some ("float", 5)
  | _ -> None

(* A type with `@encode`/`@decode`: converted through its representation,
   never by its own shape. *)
let proto_conv st t =
  match repr t with
  | TNamed (n, args) when Hashtbl.mem st.convs n -> let c = Hashtbl.find st.convs n in Some (c, c.c_rep args)
  | _ -> None

let proto_struct st t =
  match repr t with
  | TNamed (n, args) when Hashtbl.mem st.structs n && (not (is_tuple_name n)) && not (Hashtbl.mem st.convs n) -> Some (n, args)
  | _ -> None

let proto_enum st t =
  match repr t with TNamed (n, args) when n <> "Option" && Hashtbl.mem st.enums n && not (Hashtbl.mem st.convs n) -> Some (n, args) | _ -> None

(* What a type is written as: its representation's, all the way down. *)
let rec proto_rep st t = match proto_conv st t with Some (_, r) -> proto_rep st r | None -> t

(* The wire type of an element: a scalar's, 0 for an enum, 2 for a
   message; a type with a representation has its representation's. *)
let proto_wire st t =
  let t = proto_rep st t in
  match proto_scalar t with Some (_, w) -> w | None -> if proto_enum st t <> None then 0 else 2

(* A oneof: an `Option` of an enum whose variants each carry one value and
   have a `@field` number, on a struct field without one. The enum, and its
   variants with their numbers, types and kinds. *)
let proto_oneof st ft =
  match repr ft with
  | TNamed ("Option", [ a ]) -> (
    match proto_enum st a with
    | Some (n, args) -> (
      let ed = Hashtbl.find st.enums n in
      let one (v, _, ts) = match (ts, List.assoc_opt v ed.en_nums) with [ t ], Some (k, _) -> Some (v, k, t) | _ -> None in
      match List.map one ed.en_variants with
      | vs when vs <> [] && List.for_all Option.is_some vs ->
        let env = List.combine ed.en_gen args in
        Some (n, List.map (fun (v, k, t) -> (v, k, field_ty env t, List.assoc_opt v ed.en_kinds)) (List.filter_map Fun.id vs))
      | _ -> None)
    | None -> None)
  | _ -> None

(* A struct's fields with their numbers (0 for a oneof, whose variants have
   their own) and types, once [proto_check] has
   passed it. *)
let proto_fields st n args =
  let sd = Hashtbl.find st.structs n in
  let env = List.combine sd.st_gen args in
  List.map
    (fun (f, _, fte) ->
      let ft = field_ty env fte in
      let num =
        match proto_oneof st ft with
        | Some _ -> 0
        | None -> fst (List.assoc f sd.st_nums)
      in
      (f, num, ft, List.assoc_opt f sd.st_kinds))
    sd.st_fields

(* A variant's number: its `@field`, or its index. *)
let proto_variants st n =
  let ed = Hashtbl.find st.enums n in
  List.mapi (fun i (v, _, _) -> (v, match List.assoc_opt v ed.en_nums with Some (k, _) -> k | None -> i)) ed.en_variants

(* Raise Proto_no for the first part of [top] protobuf has no form for, in
   the order the fields are declared: [top] is a message, a struct whose
   fields all have `@field`; a field is a scalar, a message or an enum
   without payloads (an element), or an Option or List of one, or a Map
   from `Str` or an integer to one. *)
let proto_check st top =
  let seen = Hashtbl.create 16 in
  let no t =
    raise (Proto_no (if show t = show top then "it has no protobuf form" else sprintf "it holds `%s`, which has no protobuf form" (show t)))
  in
  let rec message t n args =
    if not (Hashtbl.mem seen (show t)) then begin
      Hashtbl.replace seen (show t) ();
      let sd = Hashtbl.find st.structs n in
      let env = List.combine sd.st_gen args in
      let taken = Hashtbl.create 8 in
      let take k what =
        match Hashtbl.find_opt taken k with
        | Some other -> raise (Proto_no (sprintf "%s and %s of `%s` both have the number %d" other what (show t) k))
        | None -> Hashtbl.replace taken k what
      in
      List.iter
        (fun (f, _, fte) ->
          let num = List.assoc_opt f sd.st_nums in
          let oneof = if num <> None then None else match field_ty env fte with ft -> proto_oneof st ft | exception Unsupported _ -> None in
          if num = None && oneof = None then raise (Proto_no (sprintf "field `%s` of `%s` has no `@field` number" f (show t)));
          Option.iter (fun (k, _) -> take k (sprintf "field `%s`" f)) num;
          let ft =
            try field_ty env fte
            with Unsupported w -> raise (Proto_no (sprintf "field `%s` of `%s` holds %s, which has no protobuf form" f (show t) w))
          in
          (match List.assoc_opt f sd.st_kinds with
           | Some k ->
             let a = match repr ft with TNamed ("Option", [ a ]) | TList a -> a | TMap (_, v) -> v | _ -> ft in
             if proto_kind a k = None then
               raise (Proto_no (sprintf "field `%s` of `%s` is `%s`, which protobuf does not write as `%s`" f (show t) (show ft) k))
           | None -> ());
          match oneof with
          | Some (n, vs) ->
            List.iter
              (fun (v, k, a, kind) ->
                take k (sprintf "variant `%s` of `%s`" v n);
                (match kind with
                 | Some w when proto_kind a w = None ->
                   raise (Proto_no (sprintf "variant `%s` of `%s` is `%s`, which protobuf does not write as `%s`" v n (show a) w))
                 | _ -> ());
                elem a)
              vs
          | None ->
            field ft;
            (* one that is always there, through a type with parameters, may
               be this message again, which would have no end *)
            (match proto_conv st ft with
             | Some (c, r) when c.c_gen <> [] && needs (show t) (Hashtbl.create 8) r ->
               raise (Proto_no (sprintf "field `%s` of `%s` always holds another `%s`, through the representation of `%s`" f (show t) (show t) (show ft)))
             | _ -> ()))
        sd.st_fields
    end
  (* is a message shown as [k] always inside a [t]? *)
  and needs k seen t =
    let t = proto_rep st t in
    match proto_struct st t with
    | None -> false
    | Some (n, args) ->
      show t = k
      || (not (Hashtbl.mem seen (show t)))
         && begin
           Hashtbl.replace seen (show t) ();
           let sd = Hashtbl.find st.structs n in
           let env = List.combine sd.st_gen args in
           List.exists (fun (_, _, fte) -> match field_ty env fte with ft -> needs k seen ft | exception Unsupported _ -> false) sd.st_fields
         end
  and field ft =
    match repr ft with
    | TNamed ("Option", [ a ]) | TList a -> elem a
    | TMap (k, v) -> (
      match proto_scalar k with Some (("bool" | "double" | "bytes"), _) | None -> no ft | Some _ -> elem v)
    | _ -> elem ft
  and elem a =
    match proto_conv st a with
    | Some (_, r) ->
      if proto_scalar r = None && proto_struct st r = None && proto_enum st r = None && proto_conv st r = None then
        raise (Proto_no (sprintf "it holds `%s`, represented as `%s`, which has no protobuf form" (show a) (show r)));
      elem r
    | None ->
    if proto_scalar a = None then
      match (proto_struct st a, proto_enum st a) with
      | Some (n, args), _ -> message a n args
      | None, Some (n, _) ->
        List.iter
          (fun (v, _, ts) -> if ts <> [] then raise (Proto_no (sprintf "variant `%s` of `%s` has a payload" v (show a))))
          (Hashtbl.find st.enums n).en_variants
      | None, None -> no a
  in
  match (proto_conv st top, proto_struct st top) with
  | Some (_, r), _ ->
    if proto_struct st (proto_rep st top) = None then
      raise (Proto_no (sprintf "it is represented as `%s`, and only a struct whose fields have `@field` numbers is a message" (show r)));
    elem top
  | None, Some (n, args) -> message top n args
  | None, None -> raise (Proto_no "only a struct whose fields have `@field` numbers is a message")

(* The encoder, decoder and wire type of an element type: a helper of
   protobuf.lmn for a scalar, and `to$N` and `from$N` written for a message
   or an enum the first time it is asked for, after the coders of its
   fields' types, in order. *)
let rec proto_coders st t : string * string * int =
  match proto_scalar t with
  | Some (s, w) -> (jf st ("of_" ^ s), jf st ("from_" ^ s), w)
  | None -> (
    let wire = proto_wire st t in
    let key = show t in
    match Hashtbl.find_opt st.names key with
    | Some k -> (jf st (sprintf "to$%d" k), jf st (sprintf "from$%d" k), wire)
    | None ->
      st.count <- st.count + 1;
      let k = st.count in
      Hashtbl.replace st.names key k;
      let to_ = jf st (sprintf "to$%d" k) and from = jf st (sprintf "from$%d" k) in
      let enc, dec = proto_bodies st t in
      let fn name params ret body =
        IFn
          { fn_name = name; fn_span = st.sp; fn_gen = []; fn_params = params; fn_ret = Some ret; fn_body = body;
            fn_test = None; fn_bench = false; fn_virtual = false; fn_table = None; fn_forall = []; fn_contracts = []; fn_pub = false; fn_bounds = [];
            fn_foreign = None; fn_deprecated = None; fn_convert = None }
      in
      let prm n t = { prm_name = n; prm_span = st.sp; prm_ty = t; prm_default = None; prm_mut = false } in
      st.out <-
        fn from [ prm "r" (te st (TyName (jf st "Raw", []))); prm "at" (written st TStr) ] (written st (TNamed ("Result", [ t; TStr ]))) dec
        :: fn to_ [ prm "x" (written st t) ] (written st TBytes) enc
        :: st.out;
      (to_, from, wire))

(* The bodies of [t]'s encoder (of `x`, its bytes) and decoder (of the
   field `r`, at `at`). *)
and proto_bodies st t : block * block =
  let x = var st "x" and r = var st "r" and at = var st "at" in
  let int n = ex st (EInt (Int64.of_int n)) in
  let only e = block st [] e in
  match (proto_conv st t, proto_struct st t, proto_enum st t) with
  | Some (c, rep), _, _ ->
    (* through the representation; a direction without its function is
       never used (E0212), and is written as a stand-in *)
    let e, d, _ = proto_coders st rep in
    let enc = match c.c_enc with Some f -> call st e [ call st f [ x ] ] | None -> call st (jf st "of_str") [ str st "" ] in
    let dec = match c.c_dec with Some f -> call st (jf st "through") [ call st d [ r; at ]; at; var st f ] | None -> call st "Err" [ str st "" ] in
    (only enc, only dec)
  | None, Some (n, args), _ ->
    let fs = proto_fields st n args in
    (* the parts' coders first, in order *)
    List.iter
      (fun (_, _, ft, _) ->
        match repr ft with
        | _ when proto_oneof st ft <> None ->
          Option.iter (fun (_, vs) -> List.iter (fun (_, _, a, _) -> ignore (proto_coders st a)) vs) (proto_oneof st ft)
        | TNamed ("Option", [ a ]) | TList a -> ignore (proto_coders st a)
        | TMap (k, v) -> ignore (proto_coders st k); ignore (proto_coders st v)
        | _ -> ignore (proto_coders st ft))
      fs;
    let coders kind a =
      match Option.bind kind (proto_kind a) with
      | Some (s, w) -> (jf st ("of_" ^ s), jf st ("from_" ^ s), w)
      | None -> proto_coders st a
    in
    let put (f, num, ft, kind) =
      let enc_of a = let e, _, _ = coders kind a in e and wire_of a = let _, _, w = coders kind a in w in
      let value = ex st (EField (x, f, st.sp)) in
      match repr ft with
      | TNamed ("Option", [ a ]) -> call st (jf st "put_option") [ int num; int (wire_of a); value; var st (enc_of a) ]
      | TList a -> call st (jf st (if wire_of a = 2 then "put_repeated" else "put_packed")) [ int num; value; var st (enc_of a) ]
      | TMap (k, v) -> call st (jf st "put_map") [ int num; value; int (proto_wire st k); var st (let e, _, _ = proto_coders st k in e); int (wire_of v); var st (enc_of v) ]
      | _ when proto_struct st (proto_rep st ft) <> None -> call st (jf st "always") [ int num; int 2; call st (enc_of ft) [ value ] ]
      | _ -> call st (jf st "put") [ int num; int (wire_of ft); call st (enc_of ft) [ value ] ]
    in
    let get (f, num, ft, kind) =
      let dec_of a = let _, d, _ = coders kind a in d and wire_of a = let _, _, w = coders kind a in w in
      let fsv = var st "fs" and path = call st (jf st "inside") [ at; str st f ] in
      let got =
        match repr ft with
        | _ when proto_oneof st ft <> None ->
          let n, vs = Option.get (proto_oneof st ft) in
          let arm (v, k, a, kind) =
            let _, d, _ = coders kind a in
            let read = try_ st (call st (jf st "one") [ fsv; int k; path; var st d ]) in
            { apat = pat st (PInt (Int64.of_int k)); aguard = None; abody = call st "Ok" [ call st "Some" [ ex st (EMethod (var st n, v, st.sp, [ read ])) ] ] }
          in
          let none = { apat = pat st PWild; aguard = None; abody = call st "Ok" [ var st "None" ] } in
          let last = call st (jf st "latest") [ fsv; ex st (EList (List.map (fun (_, k, _, _) -> int k) vs)) ] in
          ex st (EMatch (last, List.map arm vs @ [ none ]))
        | TNamed ("Option", [ a ]) -> call st (jf st "maybe") [ fsv; int num; path; var st (dec_of a) ]
        | TList a when wire_of a = 2 -> call st (jf st "repeated") [ fsv; int num; path; var st (dec_of a) ]
        | TList a -> call st (jf st "packed") [ fsv; int num; path; int (wire_of a); var st (dec_of a) ]
        | TMap (k, v) -> call st (jf st "map_of") [ fsv; int num; path; var st (let _, d, _ = proto_coders st k in d); var st (dec_of v) ]
        | _ -> call st (jf st "one") [ fsv; int num; path; var st (dec_of ft) ]
      in
      (f, st.sp, try_ st got)
    in
    (* written in order of their numbers, as protobuf's libraries write them *)
    let puts =
      List.concat_map
        (fun ((f, num, ft, _) as field) ->
          match proto_oneof st ft with
          | Some (n, vs) ->
            (* a part for each variant, at its own number *)
            List.map
              (fun (v, k, a, kind) ->
                let e, _, w = coders kind a in
                let set =
                  { apat = pat st (PVariant (None, "Some", [ pat st (PVariant (Some n, v, [ pat st (PBind "p") ])) ])); aguard = None;
                    abody = call st (jf st "always") [ int k; int w; call st e [ var st "p" ] ] }
                in
                let other = { apat = pat st PWild; aguard = None; abody = call st (jf st "nothing") [] } in
                (k, ex st (EMatch (ex st (EField (x, f, st.sp)), [ set; other ]))))
              vs
          | None -> [ (num, put field) ])
        fs
    in
    let by_num = List.stable_sort (fun (a, _) (b, _) -> compare a b) puts in
    let enc = call st (jf st "message") [ ex st (EList (List.map snd by_num)) ] in
    let s = { sdesc = SLet (false, "fs", st.sp, None, try_ st (call st (jf st "fields") [ r; at ])); sspan = st.sp } in
    (only enc, block st [ s ] (call st "Ok" [ ex st (EStruct (n, st.sp, List.map get fs)) ]))
  | None, None, Some (n, _) ->
    let vs = proto_variants st n in
    let enc =
      call st (jf st "of_int")
        [ ex st (EMatch (x, List.map (fun (v, k) -> { apat = pat st (PVariant (Some n, v, [])); aguard = None; abody = int k }) vs)) ]
    in
    let s = { sdesc = SLet (false, "n", st.sp, None, try_ st (call st (jf st "from_int") [ r; at ])); sspan = st.sp } in
    let arms = List.map (fun (v, k) -> { apat = pat st (PInt (Int64.of_int k)); aguard = None; abody = call st "Ok" [ ex st (EField (var st n, v, st.sp)) ] }) vs in
    let other = { apat = pat st PWild; aguard = None; abody = call st "Err" [ call st (jf st "no_variant") [ at; var st "n"; str st (show t) ] ] } in
    (only enc, block st [ s ] (ex st (EMatch (var st "n", arms @ [ other ]))))
  | None, None, None -> raise (Unsupported (show t))

(* ---------- @encode and @decode ---------- *)

(* The module an item's name is in: "" for the program's main file. *)
let module_of n = match String.rindex_opt n '.' with Some i -> String.sub n 0 i | None -> ""

(* A type inside [t] (or [t]) with a representation but without the
   function a conversion in this direction needs, if any: its conversion,
   and the type as it is there. *)
let lacking st t encode =
  let seen = Hashtbl.create 16 in
  let rec go t =
    let k = show t in
    if Hashtbl.mem seen k then None
    else begin
      Hashtbl.replace seen k ();
      match repr t with
      | TNamed (n, _) when Hashtbl.mem st.convs n && (let c = Hashtbl.find st.convs n in (if encode then c.c_enc else c.c_dec) = None) ->
        Some (Hashtbl.find st.convs n, k)
      | _ -> List.find_map go (kids st t)
    end
  in
  go t

(* A struct inside [t] (or [t]) with a field private to another file than
   [file], and the field: what the compiler writes for a file is what the
   file could write, and a conversion reads or builds every field. A type
   with a representation is converted by its own module's functions; only
   its type arguments are the caller's. *)
let closed st file t =
  let seen = Hashtbl.create 16 in
  let rec go t =
    let k = show t in
    if Hashtbl.mem seen k then None
    else begin
      Hashtbl.replace seen k ();
      match repr t with
      | TNamed (n, args) when Hashtbl.mem st.convs n -> List.find_map go args
      | TNamed (n, _) when Hashtbl.mem st.structs n && not (is_tuple_name n) -> (
        let s = Hashtbl.find st.structs n in
        match List.find_opt (fun (f, _, _) -> not (Embed.shows s file f)) s.st_fields with
        | Some (f, _, _) -> Some (k, s, f)
        | None -> List.find_map go (kids st t))
      | _ -> List.find_map go (kids st t)
    end
  in
  go t

(* The E0212 for converting [t] (in [what]), which [closed] refuses. *)
let private_part (e : expr) what t (held, (s : struct_decl), f) =
  Diag.make "E0212" e.espan
    (if show t = held then sprintf "`%s` cannot convert `%s`: its field `%s` is private" what held f
     else sprintf "`%s` cannot convert `%s`: it holds `%s`, whose field `%s` is private" what (show t) held f)
    ~notes:
      [ sprintf "a conversion reads or builds every field, which only code in %s may; `@encode` and `@decode` functions beside `%s` say how other modules convert it"
          s.st_span.file s.st_name ]

(* The E0212 for converting [t] (in [what]) in a direction [c] has no
   function for. *)
let missing (e : expr) what t ((c : conv), held) encode =
  let attr = if encode then "encode" else "decode" in
  let gens = if c.c_gen = [] then "" else sprintf "[%s]" (String.concat ", " c.c_gen) in
  Diag.make "E0212" e.espan
    (if show t = held then sprintf "`%s` cannot convert `%s`: it has no `@%s` function" what held attr
     else sprintf "`%s` cannot convert `%s`: it holds `%s`, which has no `@%s` function" what (show t) held attr)
    ~notes:
      [ (if encode then sprintf "add an `@encode` function beside `%s`: `fn%s(%s) -> %s`" c.c_ty gens (conv_shown c) (rep_shown c)
         else sprintf "add a `@decode` function beside `%s`: `fn%s(%s) -> Result[%s, Str]`" c.c_ty gens (rep_shown c) (conv_shown c)) ]

(* Are [args] the type parameters [gens], each once? *)
let all_params gens (args : ty_expr list) =
  let names = List.filter_map (fun (a : ty_expr) -> match a.tdesc with TyName (p, []) -> Some p | _ -> None) args in
  List.length names = List.length args && List.sort compare names = List.sort compare gens

(* The program's `@encode` and `@decode` functions, by the type they
   convert, and what is wrong with them (E0129, E0402): each takes one
   value and gives another, a struct or enum declared in the same module
   to and from its representation, at most one of each per type, both
   through the same representation, and the representation never holds the
   type again. A type with type parameters is converted for all of its
   arguments: the function's type parameters are the type's, in any order
   and by any names, without bounds. In a module they are `pub`:
   the conversions are written in the json, yaml and sql modules. *)
let conversions (items : item list) : (string, conv) Hashtbl.t * Diag.t list =
  let structs = Hashtbl.create 16 and enums = Hashtbl.create 16 in
  List.iter (function IStruct s -> Hashtbl.replace structs s.st_name s | IEnum e -> Hashtbl.replace enums e.en_name e | _ -> ()) items;
  (* a refined type converts through the two functions written for it *)
  let refined = List.filter_map (function IType { ty_name; ty_where = Some _; _ } -> Some ty_name | _ -> None) items in
  let convs = Hashtbl.create 8 and order = ref [] and diags = ref [] in
  (* where each type's functions are, for the problems found once all are known *)
  let where = Hashtbl.create 8 in
  let gens n =
    match (Hashtbl.find_opt structs n, Hashtbl.find_opt enums n) with
    | Some sd, _ -> sd.st_gen
    | _, Some ed -> ed.en_gen
    | _ -> []
  in
  List.iter
    (function
      | IFn ({ fn_convert = Some (kind, asp); _ } as d) -> (
        let name = match String.rindex_opt d.fn_name '.' with Some i -> String.sub d.fn_name (i + 1) (String.length d.fn_name - i - 1) | None -> d.fn_name in
        let encode = kind = "encode" in
        let shape = if encode then sprintf "`fn %s(x: T) -> R`" name else sprintf "`fn %s(v: R) -> Result[T, Str]`" name in
        (* the struct or enum [te] names, when it is declared in this module *)
        let target (te : ty_expr) =
          match te.tdesc with
          | TyName (n, args) when (Hashtbl.mem structs n || Hashtbl.mem enums n || List.mem n refined) && module_of n = module_of d.fn_name -> Some (n, args)
          | _ -> None
        in
        let rep_of (te : ty_expr) = try Ok (field_ty (List.map (fun g -> (g, TNamed (g, []))) d.fn_gen) te, te) with Unsupported w -> Error w in
        let checked =
          match d.fn_params with
          | [ p ] when not p.prm_mut -> (
              let t, r =
                if encode then (target p.prm_ty, match d.fn_ret with Some te -> Some (rep_of te) | None -> None)
                else
                  ( (match d.fn_ret with
                     | Some { tdesc = TyName ("Result", [ t; { tdesc = TyName ("Str", []); _ } ]); _ } -> target t
                     | _ -> None),
                    Some (rep_of p.prm_ty) )
              in
              match (t, r) with
              | None, _ ->
                Error
                  (if encode then sprintf "an `@encode` function takes a struct or enum declared in its module: %s" shape
                   else sprintf "a `@decode` function gives a struct or enum declared in its module: %s" shape)
              | Some (n, _), _ when gens n = [] && d.fn_gen <> [] -> Error (sprintf "`%s` has no type parameters, so `%s` cannot have any" n name)
              | Some (n, args), _ when gens n <> [] && not (all_params d.fn_gen args) ->
                let gs = String.concat ", " (gens n) in
                Error
                  (sprintf "`%s` has type parameters, so `%s` converts every `%s[%s]`: %s" n name n gs
                     (if encode then sprintf "`fn %s[%s](x: %s[%s]) -> R`" name gs n gs else sprintf "`fn %s[%s](v: R) -> Result[%s[%s], Str]`" name gs n gs))
              | Some (n, _), _ when List.exists (fun (_, bs) -> bs <> []) d.fn_bounds ->
                Error (sprintf "`%s` converts every `%s[%s]`, so its type parameters cannot have bounds" name n (String.concat ", " (gens n)))
              | Some _, None -> Error (sprintf "an `@encode` function gives the representation: %s" shape)
              | Some (n, _), Some (Error w) ->
                Error (sprintf "the representation of `%s` cannot be %s, which json, yaml and sql do not convert" n w)
              | Some (n, _), Some (Ok (TNamed (rn, _), _)) when rn = n -> Error (sprintf "`%s` is converted to another type, and `%s` %s `%s` itself" n name (if encode then "gives" else "takes") n)
              | Some (n, args), Some (Ok (_, te)) ->
                (* the representation, from the type's arguments in order *)
                let ps = List.map (fun (a : ty_expr) -> match a.tdesc with TyName (p, _) -> p | _ -> "") args in
                Ok (n, fun ts -> field_ty (List.combine ps ts) te))
          | _ ->
            Error
              (if encode then sprintf "an `@encode` function takes one parameter, the value it converts: %s" shape
               else sprintf "a `@decode` function takes one parameter, the representation: %s" shape)
        in
        match checked with
        | Error msg -> diags := Diag.make "E0129" d.fn_span msg :: !diags
        | Ok (n, r) -> (
          let have = Hashtbl.find_opt convs n in
          let fn = d.fn_name in
          match have with
          | Some c when (if encode then c.c_enc else c.c_dec) <> None ->
            let prev = Option.get (if encode then c.c_enc else c.c_dec) in
            diags :=
              Diag.make "E0129" d.fn_span (sprintf "`%s` has two `@%s` functions, `%s` and `%s`" n kind (snd (Option.get (Hashtbl.find_opt where prev))) name)
              :: !diags
          | Some c when (let own = List.mapi (fun i _ -> TNamed (sprintf "$%d" i, [])) c.c_gen in show (c.c_rep own) <> show (r own)) ->
            let own = params c.c_gen in
            let other = Option.get (if encode then c.c_dec else c.c_enc) in
            let oname = snd (Hashtbl.find where other) in
            let enc_n, enc_r, dec_n, dec_r = if encode then (name, r, oname, c.c_rep) else (oname, c.c_rep, name, r) in
            diags :=
              Diag.make "E0129" d.fn_span
                ~notes:[ "a type has one representation: `@encode` gives it and `@decode` takes it" ]
                (sprintf "`%s` gives `%s`, but `%s` takes `%s`" enc_n (show (enc_r own)) dec_n (show (dec_r own)))
              :: !diags
          | _ ->
            if module_of fn <> "" && not d.fn_pub then
              diags :=
                Diag.make "E0402" asp ~notes:[ "mark it `pub fn`" ]
                  (sprintf "`%s` is `@%s`, so it must be `pub`: the conversions are written in the json, yaml and sql modules" name kind)
                :: !diags;
            Hashtbl.replace where fn (d.fn_span, name);
            (match have with
             | None -> order := n :: !order; Hashtbl.replace convs n { c_ty = n; c_gen = gens n; c_enc = None; c_dec = None; c_rep = r }
             | Some _ -> ());
            let c = Hashtbl.find convs n in
            Hashtbl.replace convs n (if encode then { c with c_enc = Some fn } else { c with c_dec = Some fn })))
      | _ -> ())
    items;
  (* a representation that holds its type again would be converted forever *)
  let st =
    { q = ""; vt = ""; other = ""; foreign = []; fallible = false; sp = Span.dummy; structs; enums; convs; names = Hashtbl.create 1; cyc = Hashtbl.create 1; pln = Hashtbl.create 1; count = 0;
      out = []; diags = [] }
  in
  List.iter
    (fun n ->
      let c = Hashtbl.find convs n in
      let seen = Hashtbl.create 16 in
      let rec holds t =
        let k = show t in
        (match repr t with TNamed (m, _) -> m = n | _ -> false)
        || (not (Hashtbl.mem seen k))
           && begin
             Hashtbl.replace seen k ();
             List.exists holds (kids st t)
           end
      in
      if holds (c.c_rep (List.mapi (fun i _ -> TNamed (sprintf "$%d" i, [])) c.c_gen)) then
        let first = Option.get (match c.c_enc with Some f -> Some f | None -> c.c_dec) in
        diags :=
          Diag.make "E0129" (fst (Hashtbl.find where first))
            (sprintf "the representation of `%s`, `%s`, holds `%s` again: converting it would never end" n (rep_shown c) n)
          :: !diags)
    (List.rev !order);
  (convs, List.rev !diags)

(* Every expression of a function body, outermost first, in source order. *)
let rec iter_expr f (e : expr) =
  f e;
  let go = iter_expr f in
  let blk = iter_block f in
  match e.edesc with
  | EInt _ | EFloat _ | EBool _ | EUnit | EVar _ -> ()
  | EStr parts -> List.iter (function SPExpr x -> go x | SPLit _ -> ()) parts
  | EList es -> List.iter go es
  | EBin (_, a, b) -> go a; go b
  | EUn (_, a) -> go a
  | ECall (c, args) -> go c; List.iter go args
  | EMethod (r, _, _, args) -> go r; List.iter go args
  | EField (r, _, _) -> go r
  | EIndex (a, i) -> go a; go i
  | ETry (a, c) -> go a; Option.iter go c
  | EIf (c, b, els) -> go c; blk b; Option.iter go els
  | EIfLet (cs, b, els) -> List.iter (function CLet (_, _, e) | CExpr e -> go e) cs; blk b; Option.iter go els
  | EMatch (s, arms) -> go s; List.iter (fun a -> Option.iter go a.aguard; go a.abody) arms
  | EBlock b -> blk b
  | EClosure (_, body) -> go body
  | EStruct (_, _, fs) -> List.iter (fun (_, _, x) -> go x) fs
  | EGroup (_, _, d, b) -> List.iter go (until_exprs d); blk b
  | EDyn (x, _) -> go x
  | ESelect arms ->
    List.iter
      (fun a ->
        (match a.sop with
         | SelRecv (_, c) -> go c
         | SelSend (c, x) -> go c; go x
         | SelAfter (c, ms) -> go c; go ms
         | SelDefault -> ());
        Option.iter go a.sguard;
        go a.sbody)
      arms
  | EPipe (a, b) -> go a; go b
  | EWith (b, fs) -> go b; List.iter (fun (_, _, x) -> go x) fs
  | ESafe (b, _, rest, _) -> go b; go rest
  | ENamed (_, _, x) | EMut x -> go x

and iter_block f (b : block) =
  List.iter
    (fun s ->
      match s.sdesc with
      | SLet (_, _, _, _, e) | SExpr e | SYield e -> iter_expr f e
      | SAssign (a, b) -> iter_expr f a; iter_expr f b
      | SReturn e -> Option.iter (iter_expr f) e
      | SWhile (c, b) -> iter_expr f c; iter_block f b
      | SFor (_, _, e, b) -> iter_expr f e; iter_block f b
      | SLetPat (_, e) -> iter_expr f e
      | SWhileLet (cs, b) -> List.iter (function CLet (_, _, e) | CExpr e -> iter_expr f e) cs; iter_block f b
      | SLetElse (_, e, b) -> iter_expr f e; Option.iter (iter_block f) b
      | SForPat (_, e, b) -> iter_expr f e; iter_block f b
      | SBreak | SContinue | SBreakTo _ | SContinueTo _ -> ()
      | SLabelled (_, _, s) -> iter_block f { stmts = [ s ]; tail = None; bspan = s.sspan }
      | SDefer b -> iter_block f b)
    b.stmts;
  Option.iter (iter_expr f) b.tail

(* Is the type known all the way down? *)
let rec concrete t =
  match repr t with
  | TParam _ | TVar _ -> false
  | TList a | TChan a | TShared a | TGroup a -> concrete a
  | TMap (a, b) | TArray (a, b) | TSimd (a, b) -> concrete a && concrete b
  | TNamed (_, args) | TDyn (_, args) -> List.for_all concrete args
  | TFn (ps, r) -> List.for_all concrete ps && concrete r
  | _ -> true

(* The program with every `json.encode` and `json.decode`, every
   `yaml.encode` and `yaml.decode`, every `toml.encode` and `toml.decode`,
   and every `sql.decode`, `sql.values`, `db.all` and `db.one`, and every
   gRPC `c.call` and `c.call_within`, and every `send_message` and
   `recv_message` of a gRPC stream or server call, pointed at its
   conversion and those conversions added, or None when it uses none of
   them. [json], [yaml],
   [toml], [rows], [proto] and [grpc] are those modules' names here, when
   loaded. *)
let expand ?json ?yaml ?toml ?(rows = []) ?proto ?grpc ?shape ?(convs = Hashtbl.create 1) (items : item list) : (item list * Diag.t list) option =
  begin
    let structs = Hashtbl.create 16 and enums = Hashtbl.create 16 in
    (* the prelude's types too: Result is an enum like any other *)
    List.iter (function IStruct s -> Hashtbl.replace structs s.st_name s | IEnum e -> Hashtbl.replace enums e.en_name e | _ -> ()) (Prelude.items () @ items);
    let mk ?(other = "") ?(foreign = []) ?(fallible = false) vt q = { q; vt; other; foreign; fallible; sp = Span.dummy; structs; enums; convs; names = Hashtbl.create 16; cyc = Hashtbl.create 16; pln = Hashtbl.create 16; count = 0; out = []; diags = [] } in
    let qualified m t = match m with Some q -> q ^ "." ^ t | None -> "" in
    let foreign ms = List.filter (fun n -> n <> "") (List.map (fun (m, t) -> qualified m t) ms) in
    let js = mk ~other:(qualified yaml "Node") ~foreign:(foreign [ (toml, "Value") ]) "Value" (Option.value ~default:"" json) in
    (* yaml's conversions are json's, over yaml.Node, in the yaml module *)
    let ys = mk ~other:(qualified json "Value") ~foreign:(foreign [ (toml, "Value") ]) "Node" (Option.value ~default:"" yaml) in
    (* toml's too, over its own Node, a toml.Value or the null TOML lacks,
       with an `encode` that can fail *)
    let ts =
      mk ~other:(qualified toml "Value") ~foreign:(foreign [ (json, "Value"); (yaml, "Node") ]) ~fallible:true "Node"
        (Option.value ~default:"" toml)
    in
    (* the modules that read rows into structs, each writing its own conversions *)
    let rgs = List.map (mk "Value") rows in
    (* protobuf's, in the protobuf module *)
    let ps = mk "" (Option.value ~default:"" proto) in
    (* grpc's calls, in the grpc module, their problems with protobuf's *)
    let gs = mk "" (Option.value ~default:"" grpc) in
    let wrappers = Hashtbl.create 16 in
    let found = ref false in
    let is_json n = json <> None && (n = jf js "encode" || n = jf js "decode" || n = jf js "to_value" || n = jf js "from_value") in
    let is_yaml n = yaml <> None && (n = jf ys "encode" || n = jf ys "decode") in
    let is_toml n = toml <> None && (n = jf ts "encode" || n = jf ts "decode") in
    let is_proto n = proto <> None && (n = jf ps "encode" || n = jf ps "decode") in
    let row_module n = List.find_opt (fun st -> n = jf st "decode" || n = jf st "values") rgs in
    let db_module (recv : expr) =
      match repr recv.ety with TNamed (n, []) -> List.find_opt (fun st -> n = jf st "Db") rgs | _ -> None
    in
    (* is [recv] a grpc.Client, a grpc.Stream or a grpc.ServerCall ([kind])? *)
    let grpc_on kind (recv : expr) = grpc <> None && proto <> None && (match repr recv.ety with TNamed (n, []) -> n = jf gs kind | _ -> false) in
    let grpc_client = grpc_on "Client" in
    let fn_item w sp params ret body =
      IFn
        { fn_name = w; fn_span = sp; fn_gen = []; fn_params = params; fn_ret = Some ret; fn_body = body;
          fn_test = None; fn_bench = false; fn_virtual = false; fn_table = None; fn_forall = []; fn_contracts = []; fn_pub = false; fn_bounds = [];
          fn_foreign = None; fn_deprecated = None; fn_convert = None }
    in
    (* the type a use converts, [t] when given or the use's one type
       argument, or an E0212 when it is not known or not this file's to
       convert *)
    let known ?t st (e : expr) what note =
      st.sp <- e.espan;
      let t = match t with Some t -> repr t | None -> (match e.einst with [ (_, t) ] -> repr t | _ -> TErr) in
      let t = named_refined t in
      if concrete t then (
        match closed st e.espan.file t with
        | Some c -> st.diags <- private_part e what t c :: st.diags; None
        | None -> Some t)
      else begin
        st.diags <-
          Diag.make "E0212" e.espan
            (sprintf "`%s` needs to know the type it converts here, and it is %s" what
               (match t with TParam p -> sprintf "the type parameter `%s`" p | _ -> "not known yet"))
            ~notes:[ note ]
          :: st.diags;
        None
      end
    in
    let no_form st (e : expr) what t inner holds =
      st.diags <-
        Diag.make "E0212" e.espan
          (if inner = sprintf "`%s`" (show t) then sprintf "`%s` cannot convert `%s`: it has no %s form" what (show t) holds
           else if holds = "SQL" then sprintf "`%s` cannot convert `%s`: %s" what (show t) inner
           else sprintf "`%s` cannot convert `%s`: it holds %s, which has no %s form" what (show t) inner holds)
          ~notes:
            [ (if holds = "SQL" then "a row is read into a struct whose fields are Int, a fixed-size integer, Float, Str, Bool, Bytes, or an Option of one of those"
               else if holds = "YAML" then "YAML holds Int, the fixed-size integers, Float, Float32, Str, Bool, yaml.Node, Option, List, Map with Str keys, tuples, Simd, and structs and enums of those"
               else if holds = "TOML" then "TOML holds Int, the fixed-size integers, Float, Float32, Str, Bool, toml.Value, Option, List, Map with Str keys, tuples, Simd, and structs and enums of those"
               else "JSON holds Int, the fixed-size integers, Float, Float32, Str, Bool, json.Value, Option, List, Map with Str keys, tuples, Simd, and structs and enums of those") ]
        :: st.diags
    in
    (* a use of `encode` or `decode` of json (or yaml: [m], [holds]) *)
    let convert st m holds n (e : expr) =
      (* encode and to_value write, decode and from_value read; the
         `_value` ones without the text *)
      let op = String.sub n (String.length st.q + 1) (String.length n - String.length st.q - 1) in
      let encode = op = "encode" || op = "to_value" and text = op = "encode" || op = "decode" in
      let what = m ^ "." ^ op in
      match known st e what (if encode then sprintf "convert where the type is known, and pass the %s" (if text then "text" else "value") else sprintf "say the type: `let t: Todo = %s.%s(%s)?`" m op (if text then "s" else "v")) with
      | None -> ()
      | Some t -> (
        let key = what ^ " " ^ show t in
        match Hashtbl.find_opt wrappers key with
        | Some w -> e.edesc <- EVar w; e.einst <- []
        | None -> (
          match lacking st t encode with
          | Some c -> st.diags <- missing e what t c encode :: st.diags
          | None ->
          try
            let to_, from = coders st t in
            let w = jf st (sprintf "%s$%d" op (Hashtbl.length wrappers + 1)) in
            let prm n t = { prm_name = n; prm_span = e.espan; prm_ty = t; prm_default = None; prm_mut = false } in
            let value = written st (TNamed (jf st st.vt, [])) and result = written st (TNamed ("Result", [ t; TStr ])) in
            let body, params, ret =
              match (encode, text) with
              | true, true ->
                (* toml's `node_text`, which can fail, in place of `stringify` *)
                let text = if plain st t then if st.fallible then "node_text" else "stringify" else "write" in
                let ret = if st.fallible then written st (TNamed ("Result", [ TStr; TStr ])) else written st TStr in
                (block st [] (call st (jf st text) [ call st to_ [ var st "x" ] ]), [ prm "x" (written st t) ], ret)
              | false, true -> (block st [] (call st (jf st "from_text") [ var st "s"; var st from ]), [ prm "s" (written st TStr) ], result)
              | true, false -> (block st [] (if plain st t then call st to_ [ var st "x" ] else call st (jf st "value_of_parts") [ call st to_ [ var st "x" ] ]), [ prm "x" (written st t) ], value)
              | false, false -> (block st [] (call st from [ var st "v"; str st "" ]), [ prm "v" value ], result)
            in
            st.out <- fn_item w e.espan params ret body :: st.out;
            Hashtbl.replace wrappers key w;
            e.edesc <- EVar w;
            e.einst <- []
          with Unsupported inner ->
            (* a function held through a struct's fields is named by its path *)
            let inner = match fn_via t with Some p when inner = "a function" -> sprintf "a function through `%s`" p | _ -> inner in
            no_form st e what t inner holds))
    in
    (* protobuf's conversion of [t], one way, written once: its wrapper's
       name, or None with an E0212 for [what], the use [e] *)
    let proto_wrapper st encode what (e : expr) t =
      let key = (if encode then "protobuf.encode" else "protobuf.decode") ^ " " ^ show t in
      match Hashtbl.find_opt wrappers key with
      | Some w -> Some w
      | None -> (
        match lacking st t encode with
        | Some c -> st.diags <- missing e what t c encode :: st.diags; None
        | None ->
        try
          proto_check st t;
          let to_, from, _ = proto_coders st t in
          let w = jf st (sprintf "%s$%d" (if encode then "encode" else "decode") (Hashtbl.length wrappers + 1)) in
          let prm n t = { prm_name = n; prm_span = e.espan; prm_ty = t; prm_default = None; prm_mut = false } in
          let item =
            if encode then fn_item w e.espan [ prm "x" (written st t) ] (written st TBytes) (block st [] (call st to_ [ var st "x" ]))
            else
              fn_item w e.espan [ prm "b" (written st TBytes) ] (written st (TNamed ("Result", [ t; TStr ])))
                (block st [] (call st (jf st "from_message") [ var st "b"; var st from ]))
          in
          st.out <- item :: st.out;
          Hashtbl.replace wrappers key w;
          Some w
        with Proto_no clause ->
          let note =
            if String.ends_with ~suffix:"has no `@field` number" clause then "give every field a number: `id: Int @field(1)`"
            else "protobuf holds Int, the fixed-size integers, Bool, Float, Str, Bytes, structs whose fields have `@field` numbers, enums without payloads, and Option, List and Map of those"
          in
          st.diags <- Diag.make "E0212" e.espan (sprintf "`%s` cannot convert `%s`: %s" what (show t) clause) ~notes:[ note ] :: st.diags;
          None)
    in
    (* a use of protobuf's `encode` or `decode` *)
    let convert_proto st n (e : expr) =
      let encode = n = jf st "encode" in
      let what = if encode then "protobuf.encode" else "protobuf.decode" in
      match known st e what (if encode then "convert where the type is known" else "say the type: `let p: Ping = protobuf.decode(b)?`") with
      | None -> ()
      | Some t -> (
        match proto_wrapper st encode what e t with
        | Some w -> e.edesc <- EVar w; e.einst <- []
        | None -> ())
    in
    (* a gRPC call, `c.call(path, req, metadata)` or `c.call_within(clock,
       ms, path, req, metadata)` ([m]): pointed at `grpc.call$N`, which
       encodes the request, makes the call with `call_bytes` (or
       `call_bytes_within`) and decodes the response *)
    let convert_call (e : expr) recv m args =
      let st = ps in
      let what = "grpc." ^ m in
      let arg n = match List.assoc_opt n e.einst with Some t -> t | None -> TErr in
      let shown = if m = "call" then "c.call(path, req)" else "c.call_within(clock, ms, path, req)" in
      match known ~t:(arg "Req") st e what "convert where the type is known" with
      | None -> ()
      | Some req -> (
        match known ~t:(arg "Resp") st e what (sprintf "say the type: `let r: Reply = %s?`" shown) with
        | None -> ()
        | Some resp -> (
          let key = gs.q ^ " " ^ what ^ " " ^ show req ^ " " ^ show resp in
          let point w = e.edesc <- ECall ({ (var st w) with espan = e.espan }, recv :: args); e.einst <- [] in
          match Hashtbl.find_opt wrappers key with
          | Some w -> point w
          | None -> (
            match proto_wrapper st true what e req with
            | None -> ()
            | Some enc -> (
              match proto_wrapper st false what e resp with
              | None -> ()
              | Some dec -> (
                (* the method it stands for, its parameters as they are
                   written with the request's type put in; their defaults
                   are all `[]` *)
                match List.find_map (function IFn d when d.fn_name = jf gs "Client" ^ "::" ^ m -> Some d | _ -> None) items with
                | None -> ()
                | Some d ->
                  let params =
                    List.map
                      (fun p ->
                        { p with
                          prm_span = e.espan;
                          prm_ty = (if p.prm_name = "req" then written st req else p.prm_ty);
                          prm_default = Option.map (fun _ -> ex st (EList [])) p.prm_default })
                      d.fn_params
                  in
                  let pass = List.map (fun p -> if p.prm_name = "req" then call st enc [ var st "req" ] else var st p.prm_name) (List.tl d.fn_params) in
                  let bytes_call = ex st (EMethod (var st "self", (if m = "call" then "call_bytes" else "call_bytes_within"), st.sp, pass)) in
                  let body = block st [] (call st (jf gs "decoded") [ bytes_call; var st dec ]) in
                  let ret = TNamed ("Result", [ resp; TNamed (jf gs "Status", []) ]) in
                  let w = jf gs (sprintf "%s$%d" m (Hashtbl.length wrappers + 1)) in
                  st.out <- fn_item w e.espan params (written st ret) body :: st.out;
                  Hashtbl.replace wrappers key w;
                  point w)))))
    in
    (* a typed message of a streaming call, `s.send_message(msg)` or
       `s.recv_message()` ([m]) on a grpc.Stream or a grpc.ServerCall
       ([kind]): pointed at `grpc.send_message$N` (or `recv_message$N`),
       which encodes the message and sends it with `send`, or receives one
       with `recv` and decodes it (`decoded_next` on a Stream,
       `request_next` on a ServerCall) *)
    let convert_stream (e : expr) (recv : expr) kind m args =
      let st = ps in
      let what = sprintf "grpc.%s.%s" kind m in
      let send = m = "send_message" in
      let note =
        if send then "convert where the type is known"
        else sprintf "say the type: `let m: Option[Note] = %s.recv_message()?`" (if kind = "Stream" then "s" else "c")
      in
      match known ~t:(match List.assoc_opt "T" e.einst with Some t -> t | None -> TErr) st e what note with
      | None -> ()
      | Some t -> (
        (* the method it stands for *)
        match List.find_map (function IFn d when d.fn_name = jf gs kind ^ "::" ^ m -> Some d | _ -> None) items with
        | None -> ()
        | Some d -> (
          let key = gs.q ^ " " ^ what ^ " " ^ show t in
          (* a `mut self` takes the receiver as a `mut` argument *)
          let recv =
            match recv.edesc with
            | EMut _ -> recv
            | _ when (List.hd d.fn_params).prm_mut -> { recv with edesc = EMut { recv with edesc = recv.edesc } }
            | _ -> recv
          in
          let point w = e.edesc <- ECall ({ (var st w) with espan = e.espan }, recv :: args); e.einst <- [] in
          match Hashtbl.find_opt wrappers key with
          | Some w -> point w
          | None -> (
            match proto_wrapper st send what e t with
            | None -> ()
            | Some conv ->
              let params =
                List.map (fun p -> { p with prm_span = e.espan; prm_ty = (if p.prm_name = "msg" then written st t else p.prm_ty) }) d.fn_params
              in
              let body =
                if send then block st [] (ex st (EMethod (var st "self", "send", st.sp, [ call st conv [ var st "msg" ] ])))
                else
                  block st []
                    (call st (jf gs (if kind = "Stream" then "decoded_next" else "request_next")) [ ex st (EMethod (var st "self", "recv", st.sp, [])); var st conv ])
              in
              let ret =
                TNamed ("Result", [ (if send then TUnit else TNamed ("Option", [ t ])); TNamed (jf gs "Status", []) ])
              in
              let w = jf gs (sprintf "%s$%d" m (Hashtbl.length wrappers + 1)) in
              st.out <- fn_item w e.espan params (written st ret) body :: st.out;
              Hashtbl.replace wrappers key w;
              point w)))
    in
    (* the functions `@derive(default)` wrote (Deriving) *)
    let fns = Hashtbl.create 64 in
    List.iter (function IFn d -> Hashtbl.replace fns d.fn_name () | _ -> ()) items;
    (* `shape.of()` (Deriving): the types `@derive(shape)` reads, the
       functions written for the uses whose type is made of others, by the
       type, and those functions *)
    let shape_tables = Deriving.tables (Prelude.items () @ items) in
    let shape_fns : (string, string) Hashtbl.t = Hashtbl.create 8 in
    let shape_out = ref [] in
    let visit (e : expr) =
      match e.edesc with
      | EVar n when (match shape with Some q -> n = q ^ ".of" | None -> false) -> (
        (* `shape.of()`: pointed at the function of the type expected there,
           `shape$User`, or at one written here that makes the shape from
           those, `shape.of$1` for a `List[User]` *)
        found := true;
        let q = Option.get shape in
        let sp = e.espan in
        let te d = { tdesc = d; tspan = sp } in
        let problem msg note = js.diags <- Diag.make "E0133" sp msg ~notes:[ note ] :: js.diags in
        let say = "say the type: `let s: shape.Of[User] = shape.of()`" in
        let rec as_written t =
          match repr t with
          | TUnit -> te TyUnit
          | TList a -> te (TyName ("List", [ as_written a ]))
          | TMap (k, v) -> te (TyName ("Map", [ as_written k; as_written v ]))
          | TNamed (n, args) -> te (TyName (n, List.map as_written args))
          | TSimd (l, n) -> te (TyName ("Simd", [ as_written l; (match repr n with TLen k -> te (TyInt k) | n -> te (TyName (show n, []))) ]))
          | t -> te (TyName (show t, []))
        in
        match (match e.einst with [ (_, t) ] -> repr t | _ -> TErr) with
        | TParam p -> problem (sprintf "`shape.of()` needs to know the type it describes here, and it is the type parameter `%s`" p) say
        | t when not (concrete t) -> problem "`shape.of()` needs to know the type it describes here, and it is not known yet" say
        | TErr -> problem "`shape.of()` needs to know the type it describes here, and it is not known yet" say
        | t -> (
          match Deriving.shape_of shape_tables ~q ~params:[] sp (as_written t) with
          | Error (Deriving.Underived u) ->
            problem (sprintf "`shape.of()` has no shape for `%s`: `%s` has no `@derive(shape)`" (show t) u) (sprintf "add it where `%s` is declared: `@derive(shape)`" u)
          | Error (Deriving.Private (u, f)) ->
            problem (sprintf "`shape.of()` has no shape for `%s` here: field `%s` of `%s` is private" (show t) f u) "a shape reads and builds every field, which only the module that declares the type may"
          | Error _ ->
            problem (sprintf "`shape.of()` has no shape for `%s`" (show t))
              "a shape is made of numbers, text, bytes, lists, maps, options, results, tuples of up to four items, and structs and enums that have `@derive(shape)`"
          | Ok { edesc = ECall ({ edesc = EVar f; _ }, []); _ } -> e.edesc <- EVar f; e.einst <- []
          | Ok made ->
            let key = show t in
            let w =
              match Hashtbl.find_opt shape_fns key with
              | Some w -> w
              | None ->
                let w = sprintf "%s.of$%d" q (Hashtbl.length shape_fns + 1) in
                Hashtbl.replace shape_fns key w;
                shape_out := fn_item w sp [] (te (TyName (q ^ ".Of", [ as_written t ]))) { stmts = []; tail = Some made; bspan = sp } :: !shape_out;
                w
            in
            e.edesc <- EVar w;
            e.einst <- []))
      | EVar "default" when (match e.einst with [ ("$default", _) ] -> true | _ -> false) -> (
        (* `default()`: pointed at the function of the type expected there *)
        found := true;
        let problem msg note = js.diags <- Diag.make "E0133" e.espan msg ~notes:[ note ] :: js.diags in
        let say = "say the type: `let c: Config = default()`" in
        match repr (snd (List.hd e.einst)) with
        | TNamed (n, _) when Hashtbl.mem fns (Deriving.default_name n) -> e.edesc <- EVar (Deriving.default_name n); e.einst <- []
        | TParam p -> problem (sprintf "`default()` needs to know the type it makes here, and it is the type parameter `%s`" p) say
        | TVar _ | TErr -> problem "`default()` needs to know the type it makes here, and it is not known yet" say
        | TNamed (n, _) as t when (Hashtbl.mem structs n || Hashtbl.mem enums n) && not (is_tuple_name n) && not (List.exists (function IStruct s -> s.st_name = n | IEnum en -> en.en_name = n | _ -> false) (Prelude.items ())) ->
          problem (sprintf "`default()` has no value for `%s`: `%s` has no `@derive(default)`" (show t) n) (sprintf "add it where `%s` is declared: `@derive(default)`" n)
        | t ->
          problem (sprintf "`default()` has no value for `%s`" (show t))
            "`default()` makes a struct or an enum that has `@derive(default)`; write any other value as it is")
      | EVar n when is_proto n ->
        found := true;
        convert_proto ps n e;
        (* one list of problems with json's and yaml's, in source order *)
        js.diags <- ps.diags @ js.diags;
        ps.diags <- []
      | EVar n when is_json n -> found := true; convert js "json" "JSON" n e
      | EVar n when is_yaml n ->
        found := true;
        convert ys "yaml" "YAML" n e;
        (* one list of problems for both, in source order *)
        js.diags <- ys.diags @ js.diags;
        ys.diags <- []
      | EVar n when is_toml n ->
        found := true;
        convert ts "toml" "TOML" n e;
        js.diags <- ts.diags @ js.diags;
        ts.diags <- []
      | EVar n when row_module n <> None -> (
        found := true;
        let st = Option.get (row_module n) in
        (* `sql`, also when the program names the module `std/sql` *)
        let m = match String.rindex_opt st.q '/' with Some i -> String.sub st.q (i + 1) (String.length st.q - i - 1) | None -> st.q in
        let decode = n = jf st "decode" in
        let what = m ^ (if decode then ".decode" else ".values") in
        match known st e what (if decode then sprintf "say the type: `let t: Todo = %s.decode(row)?`" m else "convert where the type is known") with
        | None -> ()
        | Some t -> (
          match lacking st t (not decode) with
          | Some c -> st.diags <- missing e what t c (not decode) :: st.diags
          | None -> (
          try
            let reader, writer = row_coders st t in
            e.edesc <- EVar (if decode then reader else writer);
            e.einst <- []
          with Unsupported inner -> no_form st e what t inner "SQL")))
      | EMethod (recv, (("call" | "call_within") as m), _, args) when grpc_client recv ->
        found := true;
        convert_call e recv m args;
        js.diags <- ps.diags @ js.diags;
        ps.diags <- []
      | EMethod (recv, (("send_message" | "recv_message") as m), _, args) when grpc_on "Stream" recv || grpc_on "ServerCall" recv ->
        found := true;
        convert_stream e recv (if grpc_on "Stream" recv then "Stream" else "ServerCall") m args;
        js.diags <- ps.diags @ js.diags;
        ps.diags <- []
      | EMethod (recv, (("all" | "one") as m), _, args) when db_module recv <> None -> (
        found := true;
        let st = Option.get (db_module recv) in
        let what = "db." ^ m in
        match known st e what (sprintf "say the type: `let t: %s = db.%s(...)?`" (if m = "all" then "List[Todo]" else "Option[Todo]") m) with
        | None -> ()
        | Some t -> (
          (* the module too: the same struct can be read from sql and postgres *)
          let key = st.q ^ " " ^ what ^ " " ^ show t in
          let point w = e.edesc <- ECall ({ (var st w) with espan = e.espan }, recv :: args); e.einst <- [] in
          match Hashtbl.find_opt wrappers key with
          | Some w -> point w
          | None -> (
            match lacking st t false with
            | Some c -> st.diags <- missing e what t c false :: st.diags
            | None ->
            try
              let reader, _ = row_coders st t in
              let w = jf st (sprintf "%s$%d" m (Hashtbl.length wrappers + 1)) in
              let prm n t = { prm_name = n; prm_span = e.espan; prm_ty = t; prm_default = None; prm_mut = false } in
              let db = TNamed (jf st "Db", []) and values = TList (TNamed (jf st "Value", [])) in
              let query = if m = "all" then "query" else "query_one" in
              (* sql's take a Query, a tagged string; postgres's the text and the parameters *)
              let takes_query = Hashtbl.mem st.structs (jf st "Query") in
              let args = if takes_query then [ var st "q" ] else [ var st "text"; var st "params" ] in
              let rows = try_ st (ex st (EMethod (var st "self", query, st.sp, args))) in
              let body = block st [] (call st (jf st (if m = "all" then "rows_as" else "row_as")) [ rows; var st reader ]) in
              let ret = TNamed ("Result", [ (if m = "all" then TList t else TNamed ("Option", [ t ])); TNamed ("IoError", []) ]) in
              let params =
                if takes_query then [ prm "self" (written st db); prm "q" (written st (TNamed (jf st "Query", []))) ]
                else
                  [ prm "self" (written st db); prm "text" (written st TStr);
                    (* as the method it stands for, so a call that left it out still fits *)
                    { (prm "params" (written st values)) with prm_default = Some (ex st (EList [])) } ]
              in
              st.out <- fn_item w e.espan params (written st ret) body :: st.out;
              Hashtbl.replace wrappers key w;
              point w
            with Unsupported inner -> no_form st e what t inner "SQL")))
      | _ -> ()
    in
    (* a table test's case, then the body, as selfhost/walk.lmn orders them *)
    List.iter (function IFn d -> Option.iter (fun (_, c) -> iter_expr visit c) d.fn_table; iter_block visit d.fn_body | _ -> ()) items;
    if not !found then None
    else
      Some
        ( items @ List.rev js.out @ List.rev ys.out @ List.rev ts.out @ List.concat_map (fun st -> List.rev st.out) rgs @ List.rev ps.out @ List.rev !shape_out,
          List.rev js.diags @ List.concat_map (fun st -> List.rev st.diags) rgs )
  end
