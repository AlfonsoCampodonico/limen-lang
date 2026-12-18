(* Typed AST -> IR. Generic functions are instantiated per concrete type
   arguments (monomorphization); closures are lifted to top-level functions
   that receive their captured values; list map/filter/fold and the Option and
   Result helpers become plain loops and branches. *)
open Ast
open Types
module I = Ir

let sprintf = Printf.sprintf

type gctx = {
  fns : (string, fn_decl) Hashtbl.t;
  structs : (string, struct_decl) Hashtbl.t;
  enums : (string, enum_decl) Hashtbl.t;
  ctors : (string, string) Hashtbl.t; (* variant -> enum, when unambiguous *)
  instances : (string, string) Hashtbl.t; (* "name[args]" -> C name *)
  mutable queue : (string * fn_decl * (string * ty) list) list;
  mutable out : I.fn list;
  mutable counter : int;
  (* the C name of the function being lowered: its closures and lifted
     functions are named after it *)
  mutable job : string;
  used : (string, unit) Hashtbl.t; (* the instances' C names *)
}

(* A `defer` being lowered: its body, the names in scope at the defer, the
   loop depth there, its guard number and the defers around it. *)
type dframe = { dbody : block; dscopes : (string, I.var) Hashtbl.t list; dloop : int; did : int; douter : dframe list }

(* What the lowering knows holds where it is (Facts): a comparison of two
   terms, kept as [pos - neg <= k], a missing side being 0. A term is a
   variable, a field of one, or the length of a built-in value: reading it
   again gives the same value until something changes its variable. *)
type term = TVar of string | TField of term * string | TLen of term

type fact = { pos : term option; neg : term option; k : int64 }

type fctx = {
  g : gctx;
  genv : (string * ty) list;
  mutable scopes : (string, I.var) Hashtbl.t list;
  mutable buf : I.stmt list; (* reversed *)
  mutable dead : bool; (* control cannot reach this point *)
  ret : ty;
  parent : fctx option;
  caps : (I.var * I.var) list ref; (* captured: outer var, inner var *)
  mutable defers : dframe list; (* innermost first *)
  mutable loop_depth : int;
  mutable facts : fact list;
      (* comparisons known to hold here, which let a contract's check or a
         bounds check go (SPEC 4, Contracts): the function's own `requires`,
         an enclosing `if`'s condition, a range `for`'s bounds; a statement
         that changes a variable drops those that read it first *)
}

let guard_counter = ref 0

let var_counter = ref 0

let fresh_var ?(by_ref = false) name ty =
  incr var_counter;
  { I.id = !var_counter; name; ty; by_ref }

let new_fctx g genv ret parent =
  { g; genv; scopes = [ Hashtbl.create 8 ]; buf = []; dead = false; ret; parent; caps = ref []; defers = []; loop_depth = 0; facts = [] }

let emit f s = if not f.dead then f.buf <- s :: f.buf

(* Whether to mark where each Limen statement starts (I.Line), for `#line`
   in the C of a development build. *)
let lines = ref false

let tmp f ty rhs =
  let v = fresh_var "t" ty in
  emit f (I.Let (v, rhs));
  I.V v

(* ---------- facts ---------- *)

let rec term_root = function TVar n -> n | TField (t, _) | TLen t -> term_root t

let fact_vars (x : fact) = List.map term_root (Option.to_list x.pos @ Option.to_list x.neg)

let fact_reads n (x : fact) = List.mem n (fact_vars x)

let fact_names f = List.sort_uniq compare (List.concat_map fact_vars f.facts)

(* Forget what is known about variable [n]: it changes, or a new one takes its name. *)
let kill f n = if f.facts <> [] then f.facts <- List.filter (fun x -> not (fact_reads n x)) f.facts

(* Checked 64-bit arithmetic on the constants of facts: None on overflow. *)
let add64 a b = let s = Int64.add a b in if (a >= 0L) = (b >= 0L) && (s >= 0L) <> (a >= 0L) then None else Some s
let sub64 a b = if b = Int64.min_int then None else add64 a (Int64.neg b)

(* [e] as a term or a constant, its parameters read as [env] says: the
   arguments of a call, for a callee's conditions *)
let rec side env (e : expr) : (term option * int64) option =
  match e.edesc with
  | EInt c -> Some (None, c)
  | EUn (Neg, { edesc = EInt c; _ }) when c <> Int64.min_int -> Some (None, Int64.neg c)
  | EVar n when List.mem_assoc n env -> side [] (List.assoc n env)
  | _ -> Option.map (fun t -> (Some t, 0L)) (term env e)

and term env (e : expr) : term option =
  match e.edesc with
  | EVar n -> ( match List.assoc_opt n env with Some a -> term [] a | None -> Some (TVar n))
  | EField (r, name, _) -> Option.map (fun t -> TField (t, name)) (term env r)
  | EMethod (r, "len", _, []) -> (
    match Types.repr r.ety with
    | TList _ | TStr | TBytes | TMap _ | TArray _ | TRefined (_, TStr) -> Option.map (fun t -> TLen t) (term env r)
    | _ -> None)
  | _ -> None

(* The facts a condition gives, each of its `&&` parts that compares two
   terms or constants; `==` gives two. *)
let rec facts_of env (c : expr) : fact list =
  match c.edesc with
  | EBin (And, a, b) -> facts_of env a @ facts_of env b
  | EBin (((Lt | Le | Gt | Ge | Eq) as op), a, b) -> (
    match (side env a, side env b) with
    | Some (ta, ca), Some (tb, cb) ->
      (* a <= b + d, as ta - tb <= cb - ca + d *)
      let le p n hi lo d = Option.bind (sub64 hi lo) (fun k -> Option.map (fun k -> { pos = p; neg = n; k }) (add64 k d)) in
      let le_ab d = le ta tb cb ca d and le_ba d = le tb ta ca cb d in
      List.filter_map Fun.id
        (match op with
         | Le -> [ le_ab 0L ]
         | Lt -> [ le_ab (-1L) ]
         | Ge -> [ le_ba 0L ]
         | Gt -> [ le_ba (-1L) ]
         | _ -> [ le_ab 0L; le_ba 0L ])
    | _ -> [])
  | _ -> []

(* Does what is known show [goal]? A goal between two constants is decided;
   otherwise a known fact on the same terms with a bound as tight, or a
   length's being at least 0. *)
let shows facts (goal : fact) =
  match (goal.pos, goal.neg) with
  | None, None -> goal.k >= 0L
  | None, Some (TLen _) when goal.k >= 0L -> true
  | _ -> List.exists (fun x -> x.pos = goal.pos && x.neg = goal.neg && x.k <= goal.k) facts

(* Is condition [c] (one `&&` part or more) sure to hold? Every part must be
   a comparison it can read, and each fact it makes shown. *)
let rec holds facts env (c : expr) =
  match c.edesc with
  | EBin (And, a, b) -> holds facts env a && holds facts env b
  | EBin (op, _, _) when List.mem op [ Lt; Le; Gt; Ge; Eq ] ->
    let goals = facts_of env c in
    goals <> [] && (op <> Eq || List.length goals = 2) && List.for_all (shows facts) goals
  | _ -> false

(* The conditions of a function `f$requires` (Modules.contracts writes each
   part as `if !(c) { return ... }`). *)
let requires_conds (d : fn_decl) =
  List.filter_map (fun s -> match s.sdesc with SExpr { edesc = EIf ({ edesc = EUn (Not, c); _ }, _, None); _ } -> Some c | _ -> None) d.fn_body.stmts

(* The refined types by name (`type Port = Int where 1..=65535`), and what
   one says of a parameter of that type: its value, or its length, in the
   range. *)
let refines : (string, refine) Hashtbl.t = Hashtbl.create 8

let param_facts (p : param) =
  match p.prm_ty.tdesc with
  | TyName (n, []) -> (
    match Hashtbl.find_opt refines n with
    | Some r ->
      let t = if r.rf_len then TLen (TVar p.prm_name) else TVar p.prm_name in
      (match r.rf_lo with Some l when l <> Int64.min_int -> [ { pos = None; neg = Some t; k = Int64.neg l } ] | _ -> [])
      @ (match r.rf_hi with Some h -> [ { pos = Some t; neg = None; k = h } ] | None -> [])
    | None -> [])
  | _ -> []

let bind f n v =
  kill f n;
  Hashtbl.replace (List.hd f.scopes) n v

(* Variables never reassigned that hold a pure function: a pure closure
   literal or a top-level function. A closure that captures one is still
   pure (fusion, below). *)
let pure_fn_vars : (int, unit) Hashtbl.t = Hashtbl.create 16

(* Lower a loop body one loop deeper. *)
let in_loop f k =
  f.loop_depth <- f.loop_depth + 1;
  k ();
  f.loop_depth <- f.loop_depth - 1

(* Run [k] collecting its statements into a separate block with its own scope. *)
let in_block f k =
  let saved = f.buf and saved_dead = f.dead in
  f.buf <- [];
  f.dead <- false;
  f.scopes <- Hashtbl.create 8 :: f.scopes;
  let r = k () in
  let stmts = List.rev f.buf and d = f.dead in
  f.scopes <- List.tl f.scopes;
  f.buf <- saved;
  f.dead <- saved_dead;
  (stmts, r, d)

let rec lookup f n =
  let rec local = function
    | [] -> None
    | s :: rest -> ( match Hashtbl.find_opt s n with Some v -> Some v | None -> local rest)
  in
  match local f.scopes with
  | Some v -> Some v
  | None -> (
    match f.parent with
    | None -> None
    | Some p -> (
      match lookup p n with
      | None -> None
      | Some outer -> (
        match List.find_opt (fun ((o : I.var), _) -> o.id = outer.id) !(f.caps) with
        | Some (_, inner) -> Some inner
        | None ->
          let inner = fresh_var n outer.ty in
          f.caps := !(f.caps) @ [ (outer, inner) ];
          Some inner)))

(* [lookup] without capturing: the variable where it is declared. *)
let rec peek f n =
  match List.find_map (fun s -> Hashtbl.find_opt s n) f.scopes with
  | Some v -> Some v
  | None -> ( match f.parent with Some p -> peek p n | None -> None)

(* One of pure_fn_vars, or a capture of one. *)
let rec pure_fn_var f (v : I.var) =
  Hashtbl.mem pure_fn_vars v.id
  ||
  match (List.find_opt (fun (_, (i : I.var)) -> i.id = v.id) !(f.caps), f.parent) with
  | Some (o, _), Some p -> pure_fn_var p o
  | _ -> false

(* ---------- types ---------- *)

let rec resolve env (te : ty_expr) : ty =
  match te.tdesc with
  | TyUnit -> TUnit
  | TyFn (ps, r) -> TFn (List.map (resolve env) ps, resolve env r)
  | TyMut t -> TMut (resolve env t)
  | TyInt _ -> TUnit
  | TyName ("Array", [ elt; { tdesc = TyInt n; _ } ]) -> TArray (resolve env elt, TLen n)
  | TyName ("Simd", [ elt; { tdesc = TyInt n; _ } ]) -> TSimd (resolve env elt, TLen n)
  | TyName ("Simd", [ elt; { tdesc = TyName (g, []); _ } ]) when List.mem_assoc g env -> TSimd (resolve env elt, List.assoc g env)
  | TyName ("Array", [ elt; { tdesc = TyName (g, []); _ } ]) when List.mem_assoc g env -> TArray (resolve env elt, List.assoc g env)
  | TyName ("dyn", [ { tdesc = TyName (i, args); _ } ]) -> TDyn (i, List.map (resolve env) args)
  | TyName (n, args) -> (
    let a = List.map (resolve env) args in
    match (n, a) with
    | "Int", _ -> TInt
    | "Float", _ -> TFloat
    | "Float32", _ -> TFloat32
    | "Bool", _ -> TBool
    | "Str", _ -> TStr
    | "Bytes", _ -> TBytes
    | "Int64", _ -> TInt
    | ("Int8" | "Int16" | "Int32" | "UInt8" | "UInt16" | "UInt32" | "UInt64"), _ -> Option.get (fixed_of_name n)
    | "List", [ x ] -> TList x
    | "Root", _ -> TCap Root
    | "Net", _ -> TCap Net
    | "Fs", _ -> TCap Fs
    | "Stdout", _ -> TCap Stdout
    | "Stderr", _ -> TCap Stderr
    | "Clock", _ -> TCap Clock
    | "Listen", _ -> TCap Listen
    | "Listener", _ -> TCap Listener
    | "Conn", _ -> TCap Conn
    | "Rand", _ -> TCap Rand
    | "Stdin", _ -> TCap Stdin
    | "Env", _ -> TCap Env
    | "Exec", _ -> TCap Exec
    | "Foreign", _ -> TCap Foreign
    | "Revoker", _ -> TCap Revoker
    | "Signals", _ -> TCap Signals
    | "UdpConn", _ -> TCap UdpConn
    | "UdpListener", _ -> TCap UdpListener
    | "UdpPeer", _ -> TCap UdpPeer
    | "Chan", [ x ] -> TChan x
    | "Atomic", _ -> TAtomic
    | "Shared", [ x ] -> TShared x
    | "Iter", [ x ] -> TDyn ("Iter", [ x ])
    | "Map", [ k; v ] -> TMap (k, v)
    | _ -> (
      match List.assoc_opt n env with
      | Some t -> t
      | None -> ( match Hashtbl.find_opt refined n with Some b -> b | None -> TNamed (n, a))))

let field_types g = function
  | TNamed (n, args) ->
    let s = Hashtbl.find g.structs n in
    let env = List.combine s.st_gen args in
    List.map (fun (f, _, te) -> (f, resolve env te)) s.st_fields
  | _ -> failwith "field_types"

let variants g = function
  | TNamed (n, args) ->
    let e = Hashtbl.find g.enums n in
    let env = List.combine e.en_gen args in
    List.map (fun (v, _, tes) -> (v, List.map (resolve env) tes)) e.en_variants
  | _ -> failwith "variants"

let index_of x l =
  let rec go i = function [] -> failwith ("index_of " ^ x) | y :: r -> if y = x then i else go (i + 1) r in
  go 0 l

let field_index g t name = index_of name (List.map fst (field_types g t))
let tag_of g t v = index_of v (List.map fst (variants g t))
let tyof f (e : expr) = zonk f.genv e.ety
let is_struct g = function TNamed (n, _) -> Hashtbl.mem g.structs n | _ -> false

(* ---------- function instances ---------- *)

(* The C name of function [name]: `wf_NAME` for the main file's, and for
   module M's `wmN_M_NAME` (`wsN_M_NAME` for the standard library's `std/M`),
   N the length of M, so no two modules' names meet in C, whatever
   underscores their names have. A package's module the program shows as
   `P/M`, or a module in the program's directory P, is `wpK_N_P_M_NAME`, K
   the length of P; directories `a/b` are written `1a1b`. *)
let c_name name =
  let safe = String.map (fun ch -> if (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') || ch = '_' then ch else '_') in
  match String.index_opt name '.' with
  | None -> "wf_" ^ safe name
  | Some k ->
    let m = String.sub name 0 k and rest = String.sub name (k + 1) (String.length name - k - 1) in
    match String.rindex_opt m '/' with
    | None -> sprintf "wm%d_%s_%s" (String.length m) m (safe rest)
    | Some k ->
      let p = String.sub m 0 k and m = String.sub m (k + 1) (String.length m - k - 1) in
      (* a module deeper in, `a/b/c`: its directories, each after its
         length (`1a1b`), which no single name can be, since none starts
         with a digit *)
      let p = if String.contains p '/' then String.concat "" (List.map (fun d -> sprintf "%d%s" (String.length d) d) (String.split_on_char '/' p)) else p in
      if p = "std" then sprintf "ws%d_%s_%s" (String.length m) m (safe rest)
      else sprintf "wp%d_%d_%s_%s_%s" (String.length p) (String.length m) (safe p) m (safe rest)

(* An instance's C name: the function's, and a digest of its type
   arguments, so that it stays the same when the program uses another
   instance (a split build then compiles again only the pieces that
   changed, Native.split_program). Two digests the same take a number. *)
let instance_name g base key =
  let d = base ^ "_" ^ String.sub (Digest.to_hex (Digest.string key)) 0 8 in
  let taken n = Hashtbl.mem g.used n in
  let n = if not (taken d) then d else let rec next k = let n = sprintf "%s_%d" d k in if taken n then next (k + 1) else n in next 2 in
  Hashtbl.replace g.used n ();
  n

(* A development build made of units (Native.build_units): the functions
   this unit lowers, by their Limen name, when it is not the whole
   program. Every other function with no type parameters is another
   unit's: a call to it names its C function, declared from its signature
   alone (stub: a function with no body), in [externs]. *)
let unit_of : (string -> bool) option ref = ref None
let roots_of : (string -> bool) option ref = ref None
let externs : I.fn list ref = ref []
let extern_names : string list ref = ref []

(* The shared part of a development build made of units holds every
   generic instance and the prelude's functions: a unit calls them by name
   ([requests]: each one's key, function and type arguments). The shared
   part has them as its own ([shared_part]) and is lowered from [part_roots]. *)
let shared_part = ref false
let part_roots : (string * (string * ty) list) list ref = ref []
let requests : (string * string * (string * ty) list) list ref = ref []
let prelude_names : (string, unit) Hashtbl.t = Hashtbl.create 64

let stub ?(env = []) c (d : fn_decl) =
  let ret = match d.fn_ret with Some te -> resolve env te | None -> TUnit in
  let params = List.mapi (fun i (p : param) -> { I.id = i + 1; name = p.prm_name; ty = resolve env p.prm_ty; by_ref = p.prm_mut }) d.fn_params in
  { I.fname = c; params; captures = []; is_closure = false; borrowed = []; ret; body = [] }

(* An instance's C name in a build made of units: the function's and a
   longer digest of its key, the same in every unit, with no number for a
   clash (64 bits of digest make one unlikely). *)
let unit_instance_name base key = base ^ "_" ^ String.sub (Digest.to_hex (Digest.string key)) 0 16

let instance g name (targs : (string * ty) list) =
  let key = name ^ "[" ^ String.concat "," (List.map (fun (_, t) -> show t) targs) ^ "]" in
  let units = !unit_of <> None in
  match Hashtbl.find_opt g.instances key with
  | Some c -> c
  | None when units && (not !shared_part) && (targs <> [] || Hashtbl.mem prelude_names name) && (Hashtbl.find g.fns name).fn_foreign = None ->
    (* the shared part's *)
    let c = if targs = [] then c_name name else unit_instance_name (c_name name) key in
    Hashtbl.replace g.instances key c;
    externs := stub ~env:targs c (Hashtbl.find g.fns name) :: !externs;
    requests := (key, name, targs) :: !requests;
    c
  | None
    when targs = []
         && (match !unit_of with Some mine -> not (mine name) | None -> false)
         && (Hashtbl.find g.fns name).fn_foreign = None ->
    (* another unit's (a foreign function is each unit's own) *)
    let c = c_name name in
    Hashtbl.replace g.instances key c;
    externs := stub c (Hashtbl.find g.fns name) :: !externs;
    extern_names := name :: !extern_names;
    c
  | None ->
    let c = if targs = [] then c_name name else if units then unit_instance_name (c_name name) key else instance_name g (c_name name) key in
    Hashtbl.replace g.instances key c;
    g.queue <- g.queue @ [ (c, Hashtbl.find g.fns name, targs) ];
    c

let lift g ~params ~ret ~body =
  g.counter <- g.counter + 1;
  let name = sprintf "wl%d_%s" g.counter g.job in
  g.out <- { I.fname = name; params; captures = []; is_closure = true; borrowed = []; ret; body } :: g.out;
  name

(* A top-level function or a variant constructor used as a value. *)
let wrapper g ty make =
  match ty with
  | TFn (ps, r) ->
    let params = List.map (fun t -> fresh_var "a" t) ps in
    let res = fresh_var "r" r in
    let body = [ I.Let (res, make (List.map (fun v -> I.V v) params)); I.Return (I.V res) ] in
    lift g ~params ~ret:r ~body
  | _ -> failwith "wrapper"

(* A top-level function used as a value, whose `mut` parameters are
   pointers to the caller's places, passed on as places. *)
let fn_wrapper g ty c =
  match ty with
  | TFn (ps, r) when List.exists (function TMut _ -> true | _ -> false) ps ->
    let params = List.map (function TMut t -> fresh_var ~by_ref:true "a" t | t -> fresh_var "a" t) ps in
    let res = fresh_var "r" r in
    let args = List.map (fun (v : I.var) -> if v.by_ref then I.ByPlace (v, []) else I.ByValue (I.V v)) params in
    let body = [ I.Let (res, I.CallMut (c, args)); I.Return (I.V res) ] in
    lift g ~params ~ret:r ~body
  | _ -> wrapper g ty (fun args -> I.Call (c, args))

let not_local f n = lookup f n = None
let is_enum_name f n = not_local f n && Hashtbl.mem f.g.enums n

(* ---------- expressions ---------- *)

let rec root_of (e : expr) = match e.edesc with EVar n -> Some n | EField (a, _, _) | EIndex (a, _) | EMut a -> root_of a | _ -> None

(* Does [e] change variable [n] outside closures: assign a place in it,
   pass one as `mut`, or push to or remove from it? *)
let rec changes n (e : expr) =
  match e.edesc with
  | EClosure _ -> false
  | _ ->
    (match e.edesc with
     | EMut p -> root_of p = Some n
     | EMethod (r, m, _, _) -> Check.changes_receiver m r && root_of r = Some n
     | EBlock b | EIf (_, b, _) | EGroup (_, _, _, b) -> List.exists (fun (_, (r, _)) -> r = n) (Check.block_assigns b)
     | _ -> false)
    || List.exists (changes n) (Check.expr_kids e)

(* The facts of [xs] that still hold after [e] runs: those reading no
   variable it changes. *)
let unchanged_by (e : expr) xs = List.filter (fun x -> not (List.exists (fun n -> changes n e) (fact_vars x))) xs

(* The indexes and keys of a place, left to right. *)
let rec place_keys (e : expr) =
  match e.edesc with EField (r, _, _) -> place_keys r | EIndex (r, i) -> place_keys r @ [ i ] | _ -> []

let rec lower f (e : expr) : I.atom =
  if f.dead then I.AUnit
  else
    let ty = tyof f e in
    match e.edesc with
    | EInt n -> I.AInt n
    (* a Float32 literal: a variable of that type, so C rounds it once *)
    | EFloat x when ty = TFloat32 -> tmp f TFloat32 (I.Atom (I.AFloat x))
    | EFloat x -> I.AFloat x
    | EBool b -> I.ABool b
    | EUnit -> I.AUnit
    | EStr [] -> I.AStr ""
    | EStr [ SPLit s ] -> I.AStr s
    | EStr parts ->
      let rec go = function
        | [] -> []
        | SPLit s :: rest -> I.IStr s :: go rest
        | SPExpr x :: rest ->
          let a = lower_arg f x (List.filter_map (function SPExpr y -> Some y | SPLit _ -> None) rest) in
          let p = I.IVal (a, tyof f x) in
          p :: go rest
      in
      tmp f TStr (I.Interp (go parts))
    | EVar n -> ( match lookup f n with Some v -> I.V v | None -> global_value f e n ty)
    | EList es ->
      let xs = lower_args f es in
      tmp f ty (I.MkList (ty, xs))
    | EBin (((And | Or) as op), a, b) ->
      let x = lower f a in
      let r = fresh_var "b" TBool in
      emit f (I.Decl r);
      let rhs_branch, _, _ =
        in_block f (fun () ->
            let y = lower f b in
            emit f (I.Init (r, I.Atom y)))
      in
      let const_branch = [ I.Init (r, I.Atom (I.ABool (op = Or))) ] in
      emit f (if op = And then I.If (x, rhs_branch, const_branch) else I.If (x, const_branch, rhs_branch));
      I.V r
    | EBin (Else, a, b) ->
      (* `a ?? b`: the payload of Some/Ok (tag 0), else b, evaluated only then *)
      let x = lower f a in
      let at = tyof f a in
      let r = fresh_var "v" ty in
      emit f (I.Decl r);
      let has = tmp f TBool (I.IsTag (x, at, 0)) in
      let some_b, _, _ = in_block f (fun () -> emit f (I.Init (r, I.Payload (x, at, 0, 0)))) in
      let none_b, _, _ = in_block f (fun () -> let y = lower f b in emit f (I.Init (r, I.Atom y))) in
      emit f (I.If (has, some_b, none_b));
      I.V r
    | EBin (Range, a, b) ->
      let x = lower_arg f a [ b ] in
      let y = lower f b in
      tmp f ty (I.Prim ("int_range", TInt, [ x; y ], e.espan))
    | EBin (op, a, b) ->
      let x = lower_arg f a [ b ] in
      let y = lower f b in
      (* `v * 2.0`: the scalar goes in every lane first *)
      let y =
        match (tyof f a, tyof f b) with
        | TSimd _, TSimd _ -> y
        | (TSimd _ as st), _ -> tmp f st (I.Prim ("simd_splat", st, [ y ], e.espan))
        | _ -> y
      in
      tmp f ty (I.Bin (op, tyof f a, x, y, e.espan))
    | EUn (Neg, a) ->
      let x = lower f a in
      tmp f ty (I.Neg (ty, x))
    | EUn (Not, a) ->
      let x = lower f a in
      tmp f TBool (I.Not x)
    | EUn (BitNot, a) -> (
      (* `~x` is `x ^ -1`, or x xor every bit of its unsigned type *)
      let x = lower f a in
      match tyof f a with
      | TFixed (true, _) as t -> tmp f t (I.Bin (BitXor, t, x, I.AInt (-1L), e.espan))
      | TFixed (false, n) as t -> tmp f t (I.Bin (BitXor, t, x, I.AInt (if n = 64 then -1L else Int64.sub (Int64.shift_left 1L n) 1L), e.espan))
      | TSimd _ as t -> tmp f t (I.Prim ("simd_bitnot", t, [ x ], e.espan))
      | _ -> tmp f TInt (I.Bin (BitXor, TInt, x, I.AInt (-1L), e.espan)))
    | ECall (callee, args) -> lower_call f e callee args ty
    | ENamed _ -> failwith "internal: the checker puts named arguments in order"
    | EMut _ -> failwith "internal: a mut argument outside a call"
    | EMethod ({ edesc = EVar en; _ }, name, _, args) when is_enum_name f en ->
      let xs = lower_args f args in
      tmp f ty (I.MkEnum (ty, tag_of f.g ty name, xs))
    | EMethod (recv, "remove", _, [ k ]) when (match tyof f recv with TMap _ -> true | _ -> false) ->
      let v, steps = lower_place f recv [ k ] in
      let ka = lower f k in
      emit f (I.Mutate (v, steps, I.MRemove ka));
      I.AUnit
    | EMethod (recv, name, _, args) when tyof f recv = TBytes && List.mem name Check.bytes_mutators ->
      (* the place, then the arguments, as `push` on a list *)
      let v, steps = lower_place f recv args in
      let xs = lower_args f args in
      emit f (I.Mutate (v, steps, I.MBytes (name, xs, e.espan)));
      I.AUnit
    | EMethod (recv, "push", _, [ a ]) when (match tyof f recv with TList _ -> true | _ -> false) ->
      let v, steps = lower_place f recv [ a ] in
      let x = lower f a in
      emit f (I.Mutate (v, steps, I.MPush x));
      I.AUnit
    | EMethod (recv, "truncate", _, [ a ]) when (match tyof f recv with TList _ -> true | _ -> false) ->
      let v, steps = lower_place f recv [ a ] in
      let x = lower f a in
      emit f (I.Mutate (v, steps, I.MTruncate (x, e.espan)));
      I.AUnit
    | EMethod (recv, "put_simd", _, [ a; s ]) when (match tyof f recv with TList _ -> true | _ -> false) ->
      let v, steps = lower_place f recv [ a; s ] in
      let at = lower f a in
      let x = lower f s in
      emit f (I.Mutate (v, steps, I.MSimd (at, x, e.espan)));
      I.AUnit
    | EMethod (recv, (("go" | "#go") as go), _, [ task ]) when (match tyof f recv with TGroup _ -> true | _ -> false) ->
      let g = lower f recv in
      let c = lower f task in
      let keep = go = "go" in
      let t = match tyof f recv with TGroup t when keep -> t | _ -> TUnit in
      ignore (tmp f TUnit (I.Spawn (g, c, t, keep)));
      I.AUnit
    | EMethod (recv, "send", _, [ v ]) when (match tyof f recv with TChan _ -> true | _ -> false) ->
      let c = lower_arg f recv [ v ] in
      let x = lower f v in
      ignore (tmp f TUnit (I.ChanSend (c, x, e.espan)));
      I.AUnit
    | EMethod (recv, name, _, args) -> lower_method f e recv name args ty
    | EField ({ edesc = EVar en; _ }, name, _) when is_enum_name f en -> ctor_value f name ty
    | EField _ | EIndex _ -> (
      let root, rty, steps = access f e [] in
      match steps with [] -> root | _ -> tmp f ty (I.Get (root, rty, steps)))
    | ETry (x, c) -> lower_try f x c
    | EIf (c, b, els) ->
      let ca = lower f c in
      let r = fresh_var "if" ty in
      emit f (I.Decl r);
      lower_if ~cond:c f r ca b els;
      I.V r
    | EMatch (s, arms) -> lower_match f e s arms ty
    | ESelect arms -> lower_select f e arms ty
    | EBlock b -> lower_block f b
    | EClosure (ps, body) -> lower_closure f ps body ty
    | EPipe _ -> failwith "pipes are expanded when modules load"
    | EIfLet _ -> failwith "conditions with a `let` are expanded when modules load"
    | ESafe (base, x, rest, flat) ->
      (* `a?.b`: if a is Some(v), the rest of the chain on v (wrapped in Some
         unless it is an Option already), else None *)
      let a = lower f base in
      let bt = tyof f base in
      let inner = match bt with TNamed ("Option", [ t ]) -> t | _ -> TUnit in
      let r = fresh_var "safe" ty in
      emit f (I.Decl r);
      let has = tmp f TBool (I.IsTag (a, bt, 0)) in
      let some_b, _, d =
        in_block f (fun () ->
            let v = fresh_var x inner in
            emit f (I.Let (v, I.Payload (a, bt, 0, 0)));
            bind f x v;
            let c = lower f rest in
            emit f (I.Init (r, if flat then I.Atom c else I.MkEnum (ty, 0, [ c ]))))
      in
      let none_b, _, _ = in_block f (fun () -> emit f (I.Init (r, I.MkEnum (ty, 1, [])))) in
      emit f (I.If (has, some_b, none_b));
      ignore d;
      I.V r
    | EWith (base, fields) ->
      (* Take the base, then overwrite the fields in place. When the base is
         not used afterwards it is moved, so its storage is reused and the
         unchanged fields are not touched; otherwise the ownership pass
         retains it (a copy) first. A plain variable is read after the new
         values, so `p = { p with x: p.x + 1 }` still moves `p`, as the
         specification says. *)
      let bt = tyof f base in
      let xs = List.map (fun (_, _, x) -> x) fields in
      let early = match base.edesc with EVar _ -> None | _ -> Some (lower f base) in
      let vals = List.combine (List.map (fun (fname, _, _) -> field_index f.g bt fname) fields) (lower_args f xs) in
      let b = match early with Some a -> a | None -> lower f base in
      let v = fresh_var "with" bt in
      emit f (I.Let (v, I.Atom b));
      List.iter (fun (k, a) -> emit f (I.Mutate (v, [ I.PField k ], I.MSet a))) vals;
      I.V v
    | EStruct (name, _, fields) ->
      let vals = List.combine (List.map (fun (fname, _, _) -> fname) fields) (lower_args f (List.map (fun (_, _, x) -> x) fields)) in
      let decl = Hashtbl.find f.g.structs name in
      tmp f ty (I.MkStruct (ty, List.map (fun (fn, _, _) -> List.assoc fn vals) decl.st_fields))
    | EDyn (x, i) ->
      let t = tyof f x in
      let a = lower f x in
      mk_dyn f t (match ty with TDyn (_, args) -> (i, args) | _ -> (i, [])) a
    | EGroup (name, interleaved, until, b) ->
      (* with an `until`, each result is an Option: None for a cancelled task *)
      let t = match (ty, until) with TList (TNamed ("Option", [ t ])), Some _ -> t | TList t, None -> t | _ -> TUnit in
      let dl =
        Option.map
          (function
           | UAfter (clk, ms) -> let c = lower f clk in I.GAfter (c, lower f ms)
           | URecv ch -> I.GRecv (lower f ch))
          until
      in
      let g = fresh_var name (TGroup t) in
      emit f (I.Let (g, I.GroupNew (dl, interleaved)));
      f.scopes <- Hashtbl.create 8 :: f.scopes;
      bind f name g;
      (if until = None then ignore (lower_block f b)
       else
         let body, _, _ = in_block f (fun () -> ignore (lower_block f b)) in
         emit f (I.Scope (I.V g, body)));
      f.scopes <- List.tl f.scopes;
      tmp f ty (I.GroupJoin (I.V g, ty, until <> None))

and global_value f e n ty =
  if Hashtbl.mem f.g.fns n then
    let c = instance f.g n (List.map (fun (k, t) -> (k, zonk f.genv t)) e.einst) in
    let w = fn_wrapper f.g ty c in
    tmp f ty (I.MkClosure (w, ty, []))
  else ctor_value f n ty

and ctor_value f vname ty =
  match ty with
  | TFn (_, rt) ->
    let tag = tag_of f.g rt vname in
    let w = wrapper f.g ty (fun args -> I.MkEnum (rt, tag, args)) in
    tmp f ty (I.MkClosure (w, ty, []))
  | _ -> tmp f ty (I.MkEnum (ty, tag_of f.g ty vname, []))

and lower_call f e callee args ty =
  match callee.edesc with
  | EVar "#refine" -> lower f (List.hd args) (* a refined value is its base *)
  | EVar "assert" when not_local f "assert" && not (Hashtbl.mem f.g.fns "assert") ->
    let c = lower f (List.hd args) in
    let fail, _, _ = in_block f (fun () -> ignore (tmp f TUnit (I.Panic (I.AStr "assertion failed", e.espan))); f.dead <- true) in
    emit f (I.If (c, [], fail));
    I.AUnit
  | EVar "assert_eq" when not_local f "assert_eq" && not (Hashtbl.mem f.g.fns "assert_eq") ->
    let x, y = match lower_args f args with [ x; y ] -> (x, y) | _ -> failwith "assert_eq" in
    let t = tyof f (List.nth args 0) in
    let same = tmp f TBool (I.Bin (Eq, t, x, y, e.espan)) in
    let fail, _, _ =
      in_block f (fun () ->
          let msg = tmp f TStr (I.Interp [ I.IStr "assertion failed: "; I.IValQ (x, t); I.IStr " != "; I.IValQ (y, t) ]) in
          ignore (tmp f TUnit (I.Panic (msg, e.espan)));
          f.dead <- true)
    in
    emit f (I.If (same, [], fail));
    I.AUnit
  | EVar "channel" when not_local f "channel" && not (Hashtbl.mem f.g.fns "channel") ->
    let cap = lower f (List.hd args) in
    tmp f ty (I.ChanNew (ty, cap, e.espan))
  | EVar "atomic" when not_local f "atomic" && not (Hashtbl.mem f.g.fns "atomic") ->
    let x = lower f (List.hd args) in
    tmp f ty (I.Prim ("atomic_new", TAtomic, [ x ], e.espan))
  | EVar "shared" when not_local f "shared" && not (Hashtbl.mem f.g.fns "shared") ->
    let x = lower f (List.hd args) in
    tmp f ty (I.Prim ("shared_new", ty, [ x ], e.espan))
  | EVar "catch" when not_local f "catch" && not (Hashtbl.mem f.g.fns "catch") ->
    let c = lower f (List.hd args) in
    let inner = match tyof f (List.hd args) with TFn (_, r) -> r | _ -> TUnit in
    tmp f ty (I.Catch (c, inner))
  | EVar "keep" when not_local f "keep" && not (Hashtbl.mem f.g.fns "keep") ->
    let x = lower f (List.hd args) in
    tmp f TUnit (I.Prim ("keep", tyof f (List.hd args), [ x ], e.espan))
  | EVar "bytes" when not_local f "bytes" && not (Hashtbl.mem f.g.fns "bytes") ->
    let xs = lower_args f args in
    tmp f ty (I.Prim ("bytes_new", TBytes, xs, e.espan))
  | EVar "bytes_of" when not_local f "bytes_of" && not (Hashtbl.mem f.g.fns "bytes_of") ->
    let xs = lower_args f args in
    tmp f ty (I.Prim ("bytes_of", TBytes, xs, e.espan))
  | EVar "splat" when not_local f "splat" && not (Hashtbl.mem f.g.fns "splat") ->
    let x = lower f (List.hd args) in
    tmp f ty (I.Prim ("simd_splat", ty, [ x ], e.espan))
  | EVar "simd" when not_local f "simd" && not (Hashtbl.mem f.g.fns "simd") -> (
    match args with
    | [ src; at ] ->
      let xs = lower_args f [ src; at ] in
      tmp f ty (I.Prim ((if tyof f src = TBytes then "simd_load_bytes" else "simd_load_list"), ty, xs, e.espan))
    | _ ->
      let x = lower f (List.hd args) in
      tmp f ty (I.Prim ("simd_from_array", ty, [ x ], e.espan)))
  | EVar "map" when not_local f "map" && not (Hashtbl.mem f.g.fns "map") ->
    let xs = lower_args f args in
    tmp f ty (I.Prim ((if xs = [] then "map_new" else "map_from"), ty, xs, e.espan))
  | EVar "default" when not_local f "default" && not (Hashtbl.mem f.g.fns "default") ->
    (* `default()` is pointed at its type's function before a program is
       built (Derive.expand); lowered as it was checked, it only panics, as
       the conversions' declarations do *)
    let r = tmp f ty (I.Panic (I.AStr "default: the compiler writes this for each type", e.espan)) in
    f.dead <- true;
    r
  | EVar "panic" when not_local f "panic" && not (Hashtbl.mem f.g.fns "panic") ->
    let m = lower f (List.hd args) in
    let r = tmp f ty (I.Panic (m, e.espan)) in
    f.dead <- true;
    r
  | EVar n when not_local f n && (match Hashtbl.find_opt f.g.fns n with Some { fn_foreign = Some _; _ } -> true | _ -> false) ->
    let cs =
      match Ffi.of_decl ~structs:(Hashtbl.find_opt f.g.structs) (Hashtbl.find f.g.fns n) with
      | Ok cs -> cs
      | Error _ -> failwith "lower: foreign signature"
    in
    (* a callback is a top-level function (the checker made sure): C calls
       its compiled code through a wrapper, so it is not lowered as a value *)
    let kinds = (if cs.trusted then [] else [ Ffi.Unit ]) @ List.filter_map (fun (p : Ffi.param) -> if p.out then None else Some p.cty) cs.params in
    let xs, cbs, _, given =
      List.fold_left2
        (fun (xs, cbs, rest, given) (a : expr) k ->
          let rest = List.tl rest in
          match (k, a.edesc) with
          | Ffi.Fn (ps, _), EVar m ->
            let d = Hashtbl.find f.g.fns m in
            (xs, cbs @ [ (instance f.g m [], m, d.fn_span, List.length d.fn_params > List.length ps) ], rest, given @ [ (a, None) ])
          | _, EMut p -> let x = mut_arg f p in (xs @ [ x ], cbs, rest, given @ [ (a, Some x) ])
          | _ -> let x = I.ByValue (lower_arg f a rest) in (xs @ [ x ], cbs, rest, given @ [ (a, Some x) ]))
        ([], [], args, []) args kinds
    in
    let rd = Hashtbl.find_opt f.g.fns (n ^ "$requires") and ed = Hashtbl.find_opt f.g.fns (n ^ "$ensures") in
    if rd = None && ed = None then tmp f ty (I.CallC (cs, xs, cbs, e.espan))
    else begin
      (* its contracts (Modules.contracts): `n$requires` on what the call
         passes, before it, reported here; `n$ensures` on that and the
         result after it, reported at the declaration. A `mut` place is
         read before the call and after it. Each takes the declared
         parameters but the `Out`s and callbacks, which the call passes
         in order after the `Foreign` *)
      let decl = Hashtbl.find f.g.fns n in
      let passed = List.filter (fun (p : param) -> match p.prm_ty.tdesc with TyName ("Out", _) -> false | _ -> true) decl.fn_params in
      let given = if cs.trusted then given else List.tl given in
      let kept = List.filter_map (fun ((p : param), (a, x)) -> Option.map (fun x -> (p, (a, x))) x) (List.combine passed given) in
      let read (a : expr) x =
        match (a.edesc, x) with
        | EMut _, I.ByPlace (v, []) -> tmp f v.ty (I.Atom (I.V v))
        | EMut p, I.ByPlace (v, steps) -> tmp f (tyof f p) (I.Get (I.V v, v.ty, steps))
        | _, I.ByValue x -> x
        | _, I.ByPlace (v, _) -> I.V v
      in
      let values () = List.map (fun (_, (a, x)) -> read a x) kept in
      let check helper extra sp =
        let vs = values () in
        let c = instance f.g (n ^ helper) [] in
        let m = tmp f TStr (I.Call (c, vs @ extra)) in
        let bad = tmp f TBool (I.Bin (Ne, TStr, m, I.AStr "", sp)) in
        let fail, _, _ = in_block f (fun () -> ignore (tmp f TUnit (I.Panic (m, sp))); f.dead <- true) in
        emit f (I.If (bad, fail, []))
      in
      (match rd with
       | Some rd ->
         let env = List.map (fun ((p : param), (a, _)) -> (p.prm_name, match a.edesc with EMut x -> x | _ -> a)) kept in
         if !lines || not (List.for_all (holds f.facts env) (requires_conds rd)) then check "$requires" [] e.espan
       | None -> ());
      (* `old(e)`'s values: the `mut` places, before the call *)
      let olds =
        match ed with
        | Some ed ->
          List.filter_map
            (fun (q : param) ->
              if String.starts_with ~prefix:"old$" q.prm_name then
                let name = String.sub q.prm_name 4 (String.length q.prm_name - 4) in
                List.find_map (fun ((p : param), (a, x)) -> if p.prm_name = name then Some (read a x) else None) kept
              else None)
            ed.fn_params
        | None -> []
      in
      let r = tmp f ty (I.CallC (cs, xs, cbs, e.espan)) in
      if ed <> None then check "$ensures" (r :: olds) decl.fn_span;
      r
    end
  | EVar n when not_local f n && Hashtbl.mem f.g.fns n ->
    checked_call f n (List.map (fun (k, t) -> (k, zonk f.genv t)) callee.einst) args e.espan ty
  | EVar n when not_local f n && Hashtbl.mem f.g.ctors n ->
    let xs = lower_args f args in
    tmp f ty (I.MkEnum (ty, tag_of f.g ty n, xs))
  | EField ({ edesc = EVar en; _ }, v, _) when is_enum_name f en ->
    let xs = lower_args f args in
    tmp f ty (I.MkEnum (ty, tag_of f.g ty v, xs))
  | _ ->
    let c = lower_arg f callee args in
    let xs = call_args f args in
    tmp f ty (I.CallClo (c, xs))

(* A call of top-level function or method [key]. One with a `requires`
   (Modules.contracts) is checked here, where it is called, so a failure is
   reported at the call: `key$requires` on the arguments, then a panic with
   its message unless that is "", then `key$post`. The check is left out
   when what is known here shows every condition. A function with a `mut`
   parameter is called as it is and checks on entry. *)
and checked_call f key targs args sp ty =
  let d = Hashtbl.find f.g.fns key in
  match Hashtbl.find_opt f.g.fns (key ^ "$requires") with
  | Some rd when (not (List.exists (fun p -> p.prm_mut) d.fn_params)) && List.length rd.fn_params = List.length args ->
    let env = List.combine (List.map (fun p -> p.prm_name) rd.fn_params) args in
    (* a development build ([lines]) skips proving: the check is always made,
       which the program cannot tell from a proof *)
    let shown = (not !lines) && List.for_all (holds f.facts env) (requires_conds rd) in
    let xs = lower_args f args in
    if not shown then begin
      let rc = instance f.g (key ^ "$requires") (List.filter (fun (k, _) -> List.mem k rd.fn_gen) targs) in
      let m = tmp f TStr (I.Call (rc, xs)) in
      let bad = tmp f TBool (I.Bin (Ne, TStr, m, I.AStr "", sp)) in
      let fail, _, _ = in_block f (fun () -> ignore (tmp f TUnit (I.Panic (m, sp))); f.dead <- true) in
      emit f (I.If (bad, fail, []))
    end;
    tmp f ty (I.Call (instance f.g (key ^ "$post") targs, xs))
  | _ -> call f (instance f.g key targs) args ty

(* Sibling expressions whose values are used together (the arguments of a
   call, the operands of an operator, the parts of a literal or of a string
   with interpolations, a receiver and its arguments), left to right. A
   variable that a later sibling changes is copied where it is written, so
   it is used with the value it had there; any other is read in place. *)
and lower_args f args =
  let rec go = function
    | [] -> []
    | (a : expr) :: rest ->
      let x = lower_arg f a rest in
      x :: go rest
  in
  go args

and lower_arg f (a : expr) rest =
  match (a.edesc, lower f a) with
  | EVar n, (I.V v as x) -> if List.exists (changes n) rest then tmp f v.ty (I.Atom x) else x
  | _, x -> x

(* A call of a top-level function or a method: a plain Call, or with a
   `mut` argument a CallMut, its arguments lowered in order, each `mut`
   place to its variable and steps. *)
and call f c args ty =
  if List.exists (fun (a : expr) -> match a.edesc with EMut _ -> true | _ -> false) args then
    tmp f ty (I.CallMut (c, call_args f args))
  else
    let xs = lower_args f args in
    tmp f ty (I.Call (c, xs))

(* The arguments of a call, in order: each `mut` place a ByPlace, the
   others values. *)
and call_args f args =
  let rec go = function
    | [] -> []
    | (a : expr) :: rest -> (
      match a.edesc with
      | EMut p -> let x = mut_arg f p in x :: go rest
      | _ -> let x = lower_arg f a rest in I.ByValue x :: go rest)
  in
  go args

(* A `mut` place, where it is written: its indexes and keys copied, so a
   later argument cannot move it, and read up to the last of them, so a
   missing element panics there; the pointer to it is taken at the call. *)
and mut_arg f p =
  let v, steps = lower_place f p [] in
  let snap = function I.V w as x -> tmp f w.ty (I.Atom x) | x -> x in
  let steps =
    List.map (function I.PIndex (a, sp) -> I.PIndex (snap a, sp) | I.PKey (a, sp) -> I.PKey (snap a, sp) | s -> s) steps
  in
  (* the innermost index or key of the place, and how many steps lead to it *)
  let rec last (x : expr) =
    match x.edesc with
    | EField (r, _, _) -> last r
    | EIndex _ -> Some (tyof f x, depth x)
    | _ -> None
  and depth (x : expr) = match x.edesc with EField (r, _, _) | EIndex (r, _) -> 1 + depth r | _ -> 0 in
  (match last p with
   | Some (t, n) -> ignore (tmp f t (I.Get (I.V v, v.ty, List.filteri (fun i _ -> i < n) steps)))
   | None -> ());
  I.ByPlace (v, steps)

(* A chain of field and index reads, so `a[i].x` is one Get, not two
   copies. [later] are the indexes after [e] in the chain: a variable they
   change is copied where it is read, as for siblings. *)
and access f e later : I.atom * ty * I.step list =
  match e.edesc with
  | EField (r, name, _) when is_struct f.g (tyof f r) ->
    let a, rt, steps = access f r later in
    (a, rt, steps @ [ I.PField (field_index f.g (tyof f r) name) ])
  | EIndex (r, i) when tyof f r = TBytes ->
    let b = lower_arg f r (i :: later) in
    let ia = lower_arg f i later in
    (tmp f TInt (I.Prim ("bytes_at", TBytes, [ b; ia ], e.espan)), TInt, [])
  | EIndex (r, k) when (match tyof f r with TMap _ -> true | _ -> false) ->
    (* a map lookup starts a new path: the value it finds *)
    let m = lower_arg f r (k :: later) in
    let ka = lower_arg f k later in
    let vt = tyof f e in
    (tmp f vt (I.Prim ("map_at", tyof f r, [ m; ka ], e.espan)), vt, [])
  | EIndex (r, i) ->
    let a, rt, steps = access f r (i :: later) in
    let ia = lower_arg f i later in
    (* in range by what is known here: 0 <= i < r.len() *)
    let len = { e with edesc = EMethod (r, "len", e.espan, []); ety = TInt } in
    let zero = { e with edesc = EInt 0L; ety = TInt } in
    let known =
      f.facts <> []
      && (match tyof f r with TList _ | TArray _ -> true | _ -> false)
      && holds f.facts [] { e with edesc = EBin (And, { e with edesc = EBin (Le, zero, i) }, { e with edesc = EBin (Lt, i, len) }); ety = TBool }
    in
    (a, rt, steps @ [ (if known then I.PIndexU ia else I.PIndex (ia, e.espan)) ])
  | EField (r, name, _) when tyof f r = TCap Root ->
    let a = lower f r in
    (tmp f (tyof f e) (I.RootField (a, name)), tyof f e, [])
  | _ -> (lower_arg f e later, tyof f e, [])

(* The variable at the root of an assignable path, and the steps to the
   place, its indexes and keys lowered left to right. [later] are what
   comes after the place (an argument): a variable they or a later index
   change is copied where it is written, as for reads. *)
and lower_place f e later : I.var * I.step list =
  match e.edesc with
  | EVar n -> ( match lookup f n with Some v -> (v, []) | None -> failwith ("place " ^ n))
  | EField (r, name, _) ->
    let v, s = lower_place f r later in
    (v, s @ [ I.PField (field_index f.g (tyof f r) name) ])
  | EIndex (r, k) when (match tyof f r with TMap _ -> true | _ -> false) ->
    (* `m[k].x = v`: the entry, changed in place *)
    let v, s = lower_place f r (k :: later) in
    let ka = lower_arg f k later in
    (v, s @ [ I.PKey (ka, e.espan) ])
  | EIndex (r, i) ->
    let v, s = lower_place f r (i :: later) in
    let ia = lower_arg f i later in
    (v, s @ [ I.PIndex (ia, e.espan) ])
  | _ -> failwith "place"

(* Box [a] of type [t] as `dyn i`: a vtable of t's methods. *)
and mk_dyn f t (i, args) a =
  let ms = Check.iface_methods (i, args) in
  let entries =
    List.map
      (fun (m, (ps, r)) ->
        ((if (not (own_method f t m)) && Hashtbl.mem f.g.fns (Check.default_of i m) then default_fn f t (i, args) m else method_fn f t m ps), ps, r))
      ms
  in
  (* the vtable is per interface and arguments *)
  let key = if args = [] then i else show (TDyn (i, args)) in
  tmp f (TDyn (i, args)) (I.MkDyn (t, key, a, entries))

(* Does [t] have a method [m] of its own, written or built in? *)
and own_method f t m =
  (match t with TNamed (n, _) -> Hashtbl.mem f.g.fns (n ^ "::" ^ m) | _ -> false) || List.mem_assoc m (Check.methods t)

(* Interface [i]'s default method [m] for type [t]: `I$m` with `Self` = t. *)
and default_fn f t (i, args) m =
  let gen = Option.value ~default:[] (Hashtbl.find_opt Check.iface_gen i) in
  let targs = ("Self", t) :: (if List.length gen = List.length args then List.combine gen args else []) in
  instance f.g (Check.default_of i m) targs

(* The function that is method [m] of type [t], receiver first. *)
and method_fn f t m ps =
  let key =
    match t with
    | TNamed (n, _) when Hashtbl.mem f.g.fns (n ^ "::" ^ m) -> n ^ "::" ^ m
    | TStr when m = "message" -> "$Str::message"
    | TNamed ("IoError", _) when m = "message" -> "$IoError::message"
    | _ when m = "cause" -> "$no_cause" (* `cause` is optional in `Error` *)
    | _ -> failwith ("no method " ^ m)
  in
  let d = Hashtbl.find f.g.fns key in
  instance f.g key (derive_targs d (t :: List.map (function TMut t -> t | t -> t) ps))

and lower_try f x context =
  let a = lower f x in
  let xt = tyof f x in
  let fn_err = match f.ret with TNamed ("Result", [ _; e ]) -> Some e | _ -> None in
  (* the error the function returns: converted to `dyn Error` if it returns
     one, and wrapped with the context if there is one *)
  let to_ret_err ev et =
    let ev = match (fn_err, et) with Some (TDyn ("Error", [])), TDyn ("Error", []) -> ev | Some (TDyn ("Error", [])), _ -> mk_dyn f et ("Error", []) ev | _ -> ev in
    match context with
    | None -> ev
    | Some c ->
      let ca = lower f c in
      let wt = TNamed ("WrappedError", []) in
      mk_dyn f wt ("Error", []) (tmp f wt (I.MkStruct (wt, [ ca; ev ])))
  in
  let ok_ty, fail =
    match xt with
    | TNamed ("Result", [ t; et ]) ->
      ( t,
        fun () ->
          let ev = tmp f et (I.Payload (a, xt, 1, 0)) in
          tmp f f.ret (I.MkEnum (f.ret, 1, [ to_ret_err ev et ])) )
    | TNamed ("Option", [ t ]) when context <> None ->
      (* `opt? "context"`: the context is the error *)
      let c = Option.get context in
      (t, fun () -> let ca = lower f c in tmp f f.ret (I.MkEnum (f.ret, 1, [ mk_dyn f TStr ("Error", []) ca ])))
    | TNamed ("Option", [ t ]) -> (t, fun () -> tmp f f.ret (I.MkEnum (f.ret, 1, [])))
    | _ -> failwith "try"
  in
  let ok = tmp f TBool (I.IsTag (a, xt, 0)) in
  let fail_block, _, _ =
    in_block f (fun () ->
        let r = fail () in
        run_defers f f.defers;
        emit f (I.Return r);
        f.dead <- true)
  in
  emit f (I.If (ok, [], fail_block));
  tmp f ok_ty (I.Payload (a, xt, 0, 0))

and lower_match f e s arms ty =
  let sa = lower f s in
  let st = tyof f s in
  let r = fresh_var "m" ty in
  emit f (I.Decl r);
  let rec chain = function
    | [] ->
      ignore (tmp f TUnit (I.Panic (I.AStr "no `match` arm matched", e.espan)));
      f.dead <- true
    | arm :: rest ->
      let body () =
        bind_pat f sa st arm.apat;
        let a = lower f arm.abody in
        emit f (I.Init (r, I.Atom a))
      in
      if irrefutable arm.apat then begin
        let b, _, d = in_block f body in
        List.iter (emit f) b;
        if d then f.dead <- true
      end
      else begin
        let t = tmp f TBool (I.PatTest (sa, st, arm.apat)) in
        let b1, _, d1 = in_block f body in
        let b2, _, d2 = in_block f (fun () -> chain rest) in
        emit f (I.If (t, b1, b2));
        if d1 && d2 then f.dead <- true
      end
  in
  if List.for_all (fun a -> a.aguard = None) arms then chain arms
  else begin
    (* With guards, first find the arm: [k] is the index of the first arm
       whose pattern matches and whose guard holds (-1 for none), trying
       each arm only while none has been found. Then run that arm's body.
       Each arm's bindings are made again for its body; this keeps the
       code linear in the number of arms. *)
    let k = fresh_var "arm" TInt in
    emit f (I.Let (k, I.Atom (I.AInt (-1L))));
    List.iteri
      (fun i arm ->
        let set () = emit f (I.Set (k, I.Atom (I.AInt (Int64.of_int i)), ref false)) in
        let applies () =
          match arm.aguard with
          | None -> set ()
          | Some g ->
            bind_pat f sa st arm.apat;
            let ga = lower f g in
            let yes, _, _ = in_block f set in
            emit f (I.If (ga, yes, []))
        in
        let try_arm () =
          let b, _, _ = in_block f applies in
          if irrefutable arm.apat then List.iter (emit f) b
          else
            let t = tmp f TBool (I.PatTest (sa, st, arm.apat)) in
            emit f (I.If (t, b, []))
        in
        if i = 0 then try_arm ()
        else
          let pending = tmp f TBool (I.Bin (Eq, TInt, I.V k, I.AInt (-1L), e.espan)) in
          let b, _, _ = in_block f try_arm in
          emit f (I.If (pending, b, [])))
      arms;
    let rec dispatch i = function
      | [] ->
        ignore (tmp f TUnit (I.Panic (I.AStr "no `match` arm matched", e.espan)));
        f.dead <- true
      | arm :: rest ->
        let t = tmp f TBool (I.Bin (Eq, TInt, I.V k, I.AInt (Int64.of_int i), e.espan)) in
        let b1, _, d1 =
          in_block f (fun () ->
              bind_pat f sa st arm.apat;
              let a = lower f arm.abody in
              emit f (I.Init (r, I.Atom a)))
        in
        let b2, _, d2 = in_block f (fun () -> dispatch (i + 1) rest) in
        emit f (I.If (t, b1, b2));
        if d1 && d2 then f.dead <- true
    in
    dispatch 0 arms
  end;
  I.V r

and lower_select f e arms ty =
  f.g.counter <- f.g.counter + 1;
  let id = f.g.counter in
  (* channels and send values first, in order, each arm's guard before
     them; a variable a later one changes is copied where it is written *)
  let parts a =
    (match a.sguard with Some g -> [ g ] | None -> [])
    @ match a.sop with SelRecv (_, ch) -> [ ch ] | SelSend (ch, v) -> [ ch; v ] | SelAfter (clk, ms) -> [ clk; ms ] | SelDefault -> []
  in
  let rec go = function
    | [] -> []
    | a :: rest ->
      let later = List.concat_map parts rest in
      let on = match a.sguard with Some g -> lower f g | None -> I.ABool true in
      let op =
        match a.sop with
        | SelRecv (_, ch) ->
          let el = match tyof f ch with TChan t -> t | _ -> TUnit in
          Some (I.SRecv (lower_arg f ch later, el, on))
        | SelSend (ch, v) ->
          let el = match tyof f ch with TChan t -> t | _ -> TUnit in
          let ca = lower_arg f ch (v :: later) in
          let va = lower_arg f v later in
          Some (I.SSend (ca, va, el, on))
        | SelAfter (clk, ms) ->
          let ca = lower_arg f clk (ms :: later) in
          let ma = lower_arg f ms later in
          Some (I.SAfter (ca, ma, on))
        | SelDefault -> None
      in
      (match op with Some o -> [ o ] | None -> []) @ go rest
  in
  let ops = go arms in
  let has_default = List.exists (fun a -> a.sop = SelDefault) arms in
  let k = tmp f TInt (I.Select (id, ops, has_default, e.espan)) in
  let r = fresh_var "s" ty in
  emit f (I.Decl r);
  (* number the channel arms; `_` is -1 *)
  let numbered =
    let n = ref 0 in
    List.map (fun a -> if a.sop = SelDefault then (-1, a) else (let i = !n in incr n; (i, a))) arms
  in
  let rec chain = function
    | [] -> ()
    | (i, a) :: rest ->
      let body () =
        (match a.sop with
         | SelRecv (b, ch) ->
           (* always take the value out, so an unnamed one is released *)
           let el = match tyof f ch with TChan t -> t | _ -> TUnit in
           let ot = TNamed ("Option", [ el ]) in
           let v = fresh_var (match b with Some (n, _) -> n | None -> "got") ot in
           emit f (I.Let (v, I.SelGot (id, i, ot)));
           Option.iter (fun (name, _) -> bind f name v) b
         | _ -> ());
        let x = lower f a.sbody in
        emit f (I.Init (r, I.Atom x))
      in
      if rest = [] then begin
        let b, _, d = in_block f body in
        List.iter (emit f) b;
        if d then f.dead <- true
      end
      else begin
        let t = tmp f TBool (I.Bin (Eq, TInt, k, I.AInt (Int64.of_int i), e.espan)) in
        let b1, _, d1 = in_block f body in
        let b2, _, d2 = in_block f (fun () -> chain rest) in
        emit f (I.If (t, b1, b2));
        if d1 && d2 then f.dead <- true
      end
  in
  chain numbered;
  I.V r

(* Bind the names in [p], which matches [a] of type [t]. *)
and bind_pat f a t (p : pat) =
  let has_bind p = Free.pat_binds p [] <> [] in
  match p.pdesc with
  | PBind n ->
    let v = fresh_var n t in
    emit f (I.Let (v, I.Atom a));
    bind f n v
  | PVariant (_, vn, args) ->
    let tag = tag_of f.g t vn in
    let ptys = List.assoc vn (variants f.g t) in
    List.iteri
      (fun i (sub, pt) ->
        if has_bind sub then
          let pv = tmp f pt (I.Payload (a, t, tag, i)) in
          bind_pat f pv pt sub)
      (List.combine (fill_rest args (List.length ptys)) ptys)
  | PTuple [] -> () (* `()` binds nothing *)
  | PTuple ps ->
    let fts = field_types f.g t in
    List.iteri
      (fun i (sub, (_, ft)) ->
        if has_bind sub then
          let pv = tmp f ft (I.Get (a, t, [ I.PField i ])) in
          bind_pat f pv ft sub)
      (List.combine (fill_rest ps (List.length fts)) fts)
  | PStruct (_, _, fs, _) ->
    let fts = field_types f.g t in
    List.iteri
      (fun i (sub, (_, ft)) ->
        if has_bind sub then
          let pv = tmp f ft (I.Get (a, t, [ I.PField i ])) in
          bind_pat f pv ft sub)
      (List.combine (struct_items fs (List.map fst fts) p.pspan) fts)
  | PAs (q, n, _) ->
    let v = fresh_var n t in
    emit f (I.Let (v, I.Atom a));
    bind f n v;
    bind_pat f a t q
  | PList ps when has_bind p ->
    let el = match t with TList el -> el | _ -> failwith "bind_pat: list" in
    let before, rest, after = list_parts ps in
    let item i sub = if has_bind sub then bind_pat f (tmp f el (I.Get (a, t, [ I.PIndexU i ]))) el sub in
    List.iteri (fun i sub -> item (I.AInt (Int64.of_int i)) sub) before;
    if rest <> None || after <> [] then begin
      let n = tmp f TInt (I.Prim ("list_len", t, [ a ], p.pspan)) in
      let j = List.length after in
      List.iteri (fun i sub -> if has_bind sub then item (tmp f TInt (I.Bin (Sub, TInt, n, I.AInt (Int64.of_int (j - i)), p.pspan))) sub) after;
      match rest with
      | Some (Some name) ->
        let hi = tmp f TInt (I.Bin (Sub, TInt, n, I.AInt (Int64.of_int j), p.pspan)) in
        let v = fresh_var name t in
        emit f (I.Let (v, I.Prim ("list_slice", t, [ a; I.AInt (Int64.of_int (List.length before)); hi ], p.pspan)));
        bind f name v
      | _ -> ()
    end
  | POr alts when has_bind p ->
    (* the names come from whichever alternative matched: each gets a
       variable declared here, set in the branch for that alternative *)
    let names = List.sort_uniq compare (Free.pat_binds p []) in
    let outs = Hashtbl.create 4 in
    let branch alt =
      let b, _, _ =
        in_block f (fun () ->
            bind_pat f a t alt;
            List.iter
              (fun n ->
                let v = Hashtbl.find (List.hd f.scopes) n in
                let o = match Hashtbl.find_opt outs n with Some o -> o | None -> let o = fresh_var n v.I.ty in Hashtbl.replace outs n o; o in
                emit f (I.Init (o, I.Atom (I.V v))))
              names)
      in
      (alt, b)
    in
    let branches = List.map branch alts in
    List.iter (fun n -> emit f (I.Decl (Hashtbl.find outs n))) names;
    let rec chain = function
      | [] -> ()
      | [ (_, b) ] -> List.iter (emit f) b
      | (alt, b) :: rest ->
        let c = tmp f TBool (I.PatTest (a, t, alt)) in
        let other, _, _ = in_block f (fun () -> chain rest) in
        emit f (I.If (c, b, other))
    in
    chain branches;
    List.iter (fun n -> bind f n (Hashtbl.find outs n)) names
  | _ -> ()

(* The type arguments of generic function [d] called with arguments of the
   given concrete types. *)
and derive_targs d act =
  let found = ref [] in
  let rec m decl act =
    match (decl, act) with
    | TParam g, t -> if not (List.mem_assoc g !found) then found := (g, t) :: !found
    | TList a, TList b | TChan a, TChan b | TShared a, TShared b -> m a b
    | TArray (a, n), TArray (b, k) | TSimd (a, n), TSimd (b, k) -> m a b; m n k
    | TNamed (_, xs), TNamed (_, ys) when List.length xs = List.length ys -> List.iter2 m xs ys
    | TFn (xs, r1), TFn (ys, r2) when List.length xs = List.length ys -> List.iter2 m xs ys; m r1 r2
    | _ -> ()
  in
  let genv = List.map (fun g -> (g, TParam g)) d.fn_gen in
  let decl = List.map (fun p -> resolve genv p.prm_ty) d.fn_params in
  if List.length decl = List.length act then List.iter2 m decl act;
  List.map (fun g -> (g, Option.value ~default:TUnit (List.assoc_opt g !found))) d.fn_gen

and lower_method f e recv name args ty =
  let rt = tyof f recv in
  match rt with
  | _ when (match e.edesc with EMethod (_, _, nsp, _) -> Hashtbl.mem Check.iface_calls nsp | _ -> false) ->
    (* through an interface whose method has contracts: a call of its
       `I$m$via` (Modules.expand_table), which checks them around the
       method, the `requires` here at the call. A `mut self` receiver is
       already the `mut` place the checker made it. *)
    let nsp = match e.edesc with EMethod (_, _, nsp, _) -> nsp | _ -> assert false in
    let i, bargs = Hashtbl.find Check.iface_calls nsp in
    let gen = Option.value ~default:[] (Hashtbl.find_opt Check.iface_gen i) in
    let bargs = List.map (zonk f.genv) bargs in
    let targs = ("Self", rt) :: (if List.length gen = List.length bargs then List.combine gen bargs else []) in
    checked_call f (Check.via_of i name) targs (recv :: args) e.espan ty
  | TDyn (i, targs) ->
    (* through the vtable *)
    let ms = Check.iface_methods (i, targs) in
    let rec index k = function [] -> failwith "dyn method" | (m, sg) :: rest -> if m = name then (k, sg) else index (k + 1) rest in
    let k, (ps, r) = index 0 ms in
    (* a `mut self` method's receiver is a place, as a `mut` argument is *)
    let ra, xs = match call_args f (recv :: args) with ra :: xs -> (ra, xs) | [] -> failwith "dyn method" in
    tmp f ty (I.CallDyn (k, ps, r, ra, xs))
  | (TStr | TNamed ("IoError", _)) when name = "message" ->
    let c = method_fn f rt name [] in
    tmp f ty (I.Call (c, [ lower f recv ]))
  | (TStr | TNamed _) when name = "cause" && args = [] && (match rt with TNamed (n, _) -> not (Hashtbl.mem f.g.fns (n ^ "::cause")) | _ -> true) ->
    (* reached through an `Error` bound on a type without a `cause` *)
    let c = method_fn f rt name [] in
    tmp f ty (I.Call (c, [ lower f recv ]))
  | _ when (match e.edesc with EMethod (_, _, nsp, _) -> Hashtbl.mem Check.default_calls nsp | _ -> false) && not (own_method f rt name) ->
    (* through a bound whose interface has a default, on a type without its own *)
    let nsp = match e.edesc with EMethod (_, _, nsp, _) -> nsp | _ -> assert false in
    let i, bargs = Hashtbl.find Check.default_calls nsp in
    let c = default_fn f rt (i, List.map (zonk f.genv) bargs) name in
    call f c (recv :: args) ty
  | TNamed (n, _) when Hashtbl.mem f.g.fns (n ^ "::" ^ name) ->
    (* a method on a user type: a call with the receiver first *)
    let key = n ^ "::" ^ name in
    let d = Hashtbl.find f.g.fns key in
    let env = List.map (fun (k, t) -> (k, zonk f.genv t)) e.einst in
    let targs =
      if List.for_all (fun g -> List.mem_assoc g env) d.fn_gen then env
      else begin
        (* reached through an interface bound, where the checker only knew a
           type parameter: read the instantiation off the actual types *)
        derive_targs d (List.map (tyof f) (recv :: args))
      end
    in
    checked_call f key targs (recv :: args) e.espan ty
  | _ ->
  let sp = e.espan in
  let branch_init r cond then_ else_ =
    let s1, _, _ = in_block f (fun () -> emit f (I.Init (r, then_ ()))) in
    let s2, _, _ = in_block f (fun () -> emit f (I.Init (r, else_ ()))) in
    emit f (I.If (cond, s1, s2));
    I.V r
  in
  match (rt, name, args) with
  | TNamed ("Option", _), "is_some", [] -> tmp f TBool (I.IsTag (lower f recv, rt, 0))
  | TNamed ("Option", _), "is_none", [] -> tmp f TBool (I.IsTag (lower f recv, rt, 1))
  | TNamed ("Result", _), "is_ok", [] -> tmp f TBool (I.IsTag (lower f recv, rt, 0))
  | TNamed ("Result", _), "is_err", [] -> tmp f TBool (I.IsTag (lower f recv, rt, 1))
  | TNamed ("Option", [ _ ]), "map", [ fn ] ->
    let ra = lower_arg f recv [ fn ] in
    let ca = lower f fn in
    let c = tmp f TBool (I.IsTag (ra, rt, 0)) in
    let r = fresh_var "u" ty in
    emit f (I.Decl r);
    let ut = match ty with TNamed (_, [ u ]) -> u | _ -> TUnit in
    let xt = match rt with TNamed (_, [ x ]) -> x | _ -> TUnit in
    branch_init r c
      (fun () ->
        let p = tmp f xt (I.Payload (ra, rt, 0, 0)) in
        let y = tmp f ut (I.CallClo (ca, [ I.ByValue p ])) in
        I.MkEnum (ty, 0, [ y ]))
      (fun () -> I.MkEnum (ty, 1, []))
  | TNamed ("Result", [ at; et ]), "map_error", [ fn ] ->
    let ra = lower_arg f recv [ fn ] in
    let ca = lower f fn in
    let c = tmp f TBool (I.IsTag (ra, rt, 1)) in
    let r = fresh_var "u" ty in
    emit f (I.Decl r);
    let ut = match ty with TNamed (_, [ _; u ]) -> u | _ -> TUnit in
    branch_init r c
      (fun () ->
        let p = tmp f et (I.Payload (ra, rt, 1, 0)) in
        let y = tmp f ut (I.CallClo (ca, [ I.ByValue p ])) in
        I.MkEnum (ty, 1, [ y ]))
      (fun () ->
        let p = tmp f at (I.Payload (ra, rt, 0, 0)) in
        I.MkEnum (ty, 0, [ p ]))
  | TList _, ("map" | "filter" | "fold"), _ ->
    (* Fuse a chain like xs.filter(p).map(g).fold(z, h) into one loop. Only
       pure closure literals are fused into earlier stages: they capture no
       capability and no function, so running them interleaved instead of
       stage by stage cannot be observed (except which panic comes first). *)
    let src_e, stages = stages_of f recv in
    let src = lower_arg f src_e args in
    let stages = List.map (fun (k, fn, t) -> (k, prepare f fn, t)) stages in
    let elem = function TList t -> t | _ -> TUnit in
    let run_stages x terminal =
      let rec go (v : I.atom) vty = function
        | [] -> terminal v vty
        | ("map", p, t) :: rest ->
          let y = apply f p [ v ] (elem t) in
          go y (elem t) rest
        | (_, p, _) :: rest ->
          let keep = apply f p [ v ] TBool in
          let blk, _, _ = in_block f (fun () -> go v vty rest) in
          emit f (I.If (keep, blk, []))
      in
      go (I.V x) (elem (tyof f src_e)) stages
    in
    (match (name, args) with
     | "fold", [ init; fn ] ->
       let ia = lower f init in
       let p = prepare f fn in
       let acc = fresh_var "acc" ty in
       emit f (I.Let (acc, I.Atom ia));
       emit_for f src (tyof f src_e) sp (fun x ->
           run_stages x (fun v _ ->
               let r = apply f p [ I.V acc; v ] ty in
               emit f (I.Set (acc, I.Atom r, ref false))));
       I.V acc
     | _, [ fn ] ->
       let p = prepare f fn in
       let out = fresh_var "out" ty in
       emit f (I.Let (out, I.MkList (ty, [])));
       emit_for f src (tyof f src_e) sp (fun x ->
           run_stages x (fun v _ ->
               if name = "map" then begin
                 let y = apply f p [ v ] (elem ty) in
                 emit f (I.Mutate (out, [], I.MPush y))
               end
               else begin
                 let keep = apply f p [ v ] TBool in
                 let push, _, _ = in_block f (fun () -> emit f (I.Mutate (out, [], I.MPush v))) in
                 emit f (I.If (keep, push, []))
               end));
       I.V out
     | _ -> failwith "list method arity")
  | _ ->
    let ra, xs = match lower_args f (recv :: args) with ra :: xs -> (ra, xs) | [] -> failwith "method" in
    let prefix =
      match rt with
      | TStr -> "str_"
      | TBytes -> "bytes_"
      | TFixed _ -> "fixed_"
      | TInt -> "int_"
      | TFloat -> "float_"
      | TFloat32 -> "float32_"
      | TBool -> "bool_"
      | TList _ -> "list_"
      | TMap _ -> "map_"
      | TArray _ -> "array_"
      | TSimd _ -> "simd_"
      | TChan _ -> "chan_"
      | TAtomic -> "atomic_"
      | TShared _ -> "shared_"
      | TCap _ -> "cap_"
      | _ -> failwith ("method on " ^ show rt)
    in
    tmp f ty (I.Prim (prefix ^ name, rt, ra :: xs, sp))

(* Split `src.filter(a).map(b)` into the source and its fusable stages. *)
and stages_of f e =
  match e.edesc with
  | EMethod (r, (("map" | "filter") as k), _, [ fn ])
    when (match tyof f r with TList _ -> true | _ -> false) && pure_closure f fn ->
    let src, st = stages_of f r in
    (src, st @ [ (k, fn, tyof f e) ])
  | _ -> (e, [])

(* A closure literal is inlined where it is applied (no closure object, no
   indirect call) unless its body can return early from itself. *)
and prepare f fn =
  match fn.edesc with
  | EClosure (ps, body) when not (has_escape body) -> `Inline (List.map (fun (n, _, _) -> n) ps, body)
  | _ -> `Value (lower f fn)

and apply f prep args ret_ty =
  match prep with
  | `Value c -> tmp f ret_ty (I.CallClo (c, List.map (fun a -> I.ByValue a) args))
  | `Inline (ps, body) ->
    f.scopes <- Hashtbl.create 8 :: f.scopes;
    List.iter2
      (fun n a ->
        let ty = match a with I.V v | I.VDup v | I.VB v -> v.ty | I.AInt _ -> TInt | I.AFloat _ -> TFloat | I.ABool _ -> TBool | I.AUnit -> TUnit | I.AStr _ -> TStr in
        let v = fresh_var n ty in
        emit f (I.Let (v, I.Atom a));
        bind f n v)
      ps args;
    let r = lower f body in
    f.scopes <- List.tl f.scopes;
    r

(* Pure: a closure literal whose free variables hold no capability, no
   channel and no function value but a pure one (pure_fn_vars). It can then
   only compute, which is what fusion needs. *)
and pure_closure ?(look = lookup) f fn =
  match fn.edesc with
  | EClosure (ps, body) when not (has_escape body) ->
    let free = Free.expr (List.map (fun (n, _, _) -> n) ps) body in
    List.for_all
      (fun n ->
        match look f n with
        | Some (v : I.var) -> caps_in v.ty [] = [] && ((not (has_fn v.ty)) || pure_fn_var f v) && not (has_chan v.ty)
        | None -> true (* top-level function or constructor *))
      free
  | _ -> false

and has_escape body = Free.has_escape body

(* for x in list: iterate over a snapshot of the list by index. *)
and emit_for f la lty sp body =
  let elt = match lty with TList t | TArray (t, _) -> t | _ -> TUnit in
  let it = fresh_var "it" lty in
  emit f (I.Let (it, I.Atom la));
  let i = fresh_var "i" TInt in
  emit f (I.Let (i, I.Atom (I.AInt 0L)));
  let stmts, _, _ =
    in_block f (fun () ->
        let n = tmp f TInt (I.Prim ("list_len", lty, [ I.V it ], sp)) in
        let c = tmp f TBool (I.Bin (Ge, TInt, I.V i, n, sp)) in
        let brk, _, _ = in_block f (fun () -> emit f I.Break; f.dead <- true) in
        emit f (I.If (c, brk, []));
        let x = fresh_var "x" elt in
        (* i < len was checked just above, on a snapshot nothing else can change *)
        emit f (I.Let (x, I.Get (I.V it, lty, [ I.PIndexU (I.V i) ])));
        emit f (I.Set (i, I.Bin (Add, TInt, I.V i, I.AInt 1L, sp), ref false));
        body x)
  in
  emit f (I.Loop stmts)

and lower_closure f ps body ty =
  let pts, rt = match ty with TFn (a, b) -> (a, b) | _ -> failwith "closure type" in
  let cf = new_fctx f.g f.genv rt (Some f) in
  let params =
    List.map2
      (fun (n, _, _) t ->
        (* a `mut` parameter is a pointer to the caller's place *)
        let v = match t with TMut t -> fresh_var ~by_ref:true n t | t -> fresh_var n t in
        bind cf n v;
        v)
      ps pts
  in
  let a = lower cf body in
  emit cf (I.Return a);
  f.g.counter <- f.g.counter + 1;
  let name = sprintf "wc%d_%s" f.g.counter f.g.job in
  let caps = !(cf.caps) in
  f.g.out <-
    { I.fname = name; params; captures = List.map snd caps; is_closure = true; borrowed = []; ret = rt; body = List.rev cf.buf }
    :: f.g.out;
  tmp f ty (I.MkClosure (name, ty, List.map (fun ((o : I.var), _) -> I.V o) caps))

and lower_block f b =
  f.scopes <- Hashtbl.create 8 :: f.scopes;
  let a = lower_block_inner f b in
  f.scopes <- List.tl f.scopes;
  a

(* The rest of an `if` whose test is [ca], into [r]. An `else if` of the
   same type writes [r] too, rather than a variable of its own copied into
   [r] after it, so its `else` ends with its `if` and the chain's C stays
   flat (Cgen.else_chain). *)
and lower_if ?cond f r ca b els =
  let saved = f.facts in
  let s1, _, d1 =
    in_block f (fun () ->
        (* the condition holds in the `then` branch, unless it changed what it read *)
        (match cond with
         | Some c -> f.facts <- unchanged_by c (facts_of [] c) @ f.facts
         | None -> ());
        let a = lower_block_inner f b in
        emit f (I.Init (r, I.Atom a)))
  in
  f.facts <- saved;
  let s2, _, d2 =
    in_block f (fun () ->
        match els with
        | Some ({ edesc = EIf (c, b, els); _ } as x) when tyof f x = r.ty ->
          let ca = lower f c in
          lower_if ~cond:c f r ca b els
        | Some x ->
          let a = lower f x in
          emit f (I.Init (r, I.Atom a))
        | None -> emit f (I.Init (r, I.Atom I.AUnit)))
  in
  emit f (I.If (ca, s1, s2));
  if d1 && d2 then f.dead <- true

and lower_block_inner f b = lower_stmts f b.stmts b.tail

and lower_stmts f ss tail =
  match ss with
  | [] -> ( match tail with Some e -> mark f e.espan; forget_changed f e; lower f e | None -> I.AUnit)
  | { sdesc = SDefer d; _ } :: rest when not f.dead -> lower_defer f d rest tail
  | s :: rest ->
    mark f s.sspan;
    forget_changed f { edesc = EBlock { stmts = [ s ]; tail = None; bspan = s.sspan }; espan = s.sspan; ety = TUnit; einst = []; ecallee = None };
    lower_stmt f s;
    lower_stmts f rest tail

(* Before a statement, or a block's last expression, drop what is known
   about the variables it changes anywhere in it (a loop's body included),
   so what is known holds wherever it is used inside. *)
and forget_changed f (e : expr) = if f.facts <> [] then List.iter (fun n -> if changes n e then kill f n) (fact_names f)

(* Where the next statement starts, in a development build. *)
and mark f sp = if !lines then emit f (I.Line sp)

(* `defer d` followed by [rest]: the rest runs under a guard whose handler is
   [d] (for panics and cancellations); every normal way out of the rest runs
   [d] itself after popping the guard: the end of the block here, and
   return, `?`, break and continue through run_defers. *)
and lower_defer f d rest tail =
  incr guard_counter;
  let fr = { dbody = d; dscopes = List.map Hashtbl.copy f.scopes; dloop = f.loop_depth; did = !guard_counter; douter = f.defers } in
  let r = fresh_var "dr" (match tail with Some e -> tyof f e | None -> TUnit) in
  emit f (I.Decl r);
  let handler, _, _ = in_block f (fun () -> lower_defer_body f fr) in
  let body, _, dead =
    in_block f (fun () ->
        f.defers <- fr :: f.defers;
        let a = lower_stmts f rest tail in
        f.defers <- fr.douter;
        if not f.dead then begin
          emit f (I.GuardEnd fr.did);
          lower_defer_body f fr;
          emit f (I.Init (r, I.Atom a))
        end)
  in
  emit f (I.Guard (fr.did, handler, body));
  if dead then f.dead <- true;
  I.V r

(* The deferred body, in the scope of its defer, with only the defers
   around it still pending. *)
and lower_defer_body f fr =
  let saved_scopes = f.scopes and saved_defers = f.defers and saved_facts = f.facts in
  f.scopes <- fr.dscopes;
  f.defers <- fr.douter;
  (* it runs on the way out, where nothing known here need hold *)
  f.facts <- [];
  ignore (lower_block f fr.dbody);
  f.scopes <- saved_scopes;
  f.defers <- saved_defers;
  f.facts <- saved_facts

(* Leaving the given defers' blocks normally: innermost first, pop each
   guard and run its body. *)
and run_defers f frames =
  List.iter
    (fun fr ->
      emit f (I.GuardEnd fr.did);
      lower_defer_body f fr)
    frames

(* the defers inside the innermost loop, which break and continue leave *)
and loop_defers f = List.filter (fun fr -> fr.dloop >= f.loop_depth) f.defers

and lower_stmt f s =
  if not f.dead then
    match s.sdesc with
    | SLetPat _ | SForPat _ | SLetElse _ | SWhileLet _ -> failwith "destructuring is expanded when modules load"
    | SLabelled _ | SBreakTo _ | SContinueTo _ -> failwith "labels are expanded when modules load"
    | SLet (m, n, _, _, e) ->
      let pure =
        (not m)
        && match e.edesc with EClosure _ -> pure_closure ~look:peek f e | EVar g -> peek f g = None | _ -> false
      in
      let a = lower f e in
      let v = fresh_var n (tyof f e) in
      if pure && (match v.ty with TFn _ -> true | _ -> false) then Hashtbl.replace pure_fn_vars v.id ();
      emit f (I.Let (v, I.Atom a));
      bind f n v
    | SAssign ({ edesc = EVar n; _ }, rhs) ->
      let a = lower f rhs in
      let v = match lookup f n with Some v -> v | None -> failwith "assign" in
      emit f (I.Set (v, I.Atom a, ref false))
    | SAssign (({ edesc = EIndex (m, k); _ } as lhs), rhs) when (match tyof f m with TMap _ -> true | _ -> false) ->
      (* `m[k] = v` inserts or replaces: the value first, then the place's
         indexes and keys, left to right *)
      let a = lower_arg f rhs (place_keys lhs) in
      let v, steps = lower_place f m [ k ] in
      let ka = lower f k in
      emit f (I.Mutate (v, steps, I.MPut (ka, a)))
    | SAssign (({ edesc = EIndex (b, k); _ } as lhs), rhs) when tyof f b = TBytes ->
      (* `b[i] = x`: the value first, then the place's indexes and keys *)
      let a = lower_arg f rhs (place_keys lhs) in
      let v, steps = lower_place f b [ k ] in
      let ka = lower f k in
      emit f (I.Mutate (v, steps, I.MBytes ("set", [ ka; a ], lhs.espan)))
    | SAssign (lhs, rhs) ->
      let a = lower_arg f rhs (place_keys lhs) in
      let v, steps = lower_place f lhs [] in
      emit f (I.Mutate (v, steps, I.MSet a))
    | SExpr e -> ignore (lower f e)
    | SReturn eo ->
      let a = match eo with Some e -> lower f e | None -> I.AUnit in
      run_defers f f.defers;
      emit f (I.Return a);
      f.dead <- true
    | SWhile (c, b) ->
      let body, _, _ =
        in_block f (fun () ->
            let ca = lower f c in
            let brk, _, _ = in_block f (fun () -> emit f I.Break; f.dead <- true) in
            emit f (I.If (ca, [], brk));
            in_loop f (fun () -> ignore (lower_block f b)))
      in
      emit f (I.Loop body)
    | SFor (n, _, { edesc = EBin (Range, lo, hi); espan; _ }, b) ->
      (* count from lo while below hi; the list is never built *)
      let la = lower_arg f lo [ hi ] in
      let ha = lower f hi in
      let i = fresh_var "i" TInt in
      emit f (I.Let (i, I.Atom la));
      let h = fresh_var "hi" TInt in
      emit f (I.Let (h, I.Atom ha));
      let stmts, _, _ =
        in_block f (fun () ->
            let c = tmp f TBool (I.Bin (Ge, TInt, I.V i, I.V h, espan)) in
            let brk, _, _ = in_block f (fun () -> emit f I.Break; f.dead <- true) in
            emit f (I.If (c, brk, []));
            let x = fresh_var n TInt in
            emit f (I.Let (x, I.Atom (I.V i)));
            (* i < hi, so i + 1 cannot overflow *)
            emit f (I.Set (i, I.Bin (Add, TInt, I.V i, I.AInt 1L, espan), ref false));
            bind f n x;
            (* lo <= n < hi in the body, unless the body changes what they read *)
            let saved = f.facts in
            let body = { edesc = EBlock b; espan; ety = TUnit; einst = []; ecallee = None } in
            let var = { lo with edesc = EVar n; ety = TInt } in
            let bounds = facts_of [] { lo with edesc = EBin (And, { lo with edesc = EBin (Le, lo, var) }, { lo with edesc = EBin (Lt, var, hi) }) } in
            f.facts <- unchanged_by body bounds @ f.facts;
            in_loop f (fun () -> ignore (lower_block f b));
            f.facts <- saved)
      in
      emit f (I.Loop stmts)
    | SFor (n, _, e, b) when (match tyof f e with TDyn ("Iter", _) -> true | _ -> false) ->
      (* `next` until it says None, on a copy of the iterator *)
      let la = lower f e in
      let lty = tyof f e in
      let elt = match lty with TDyn (_, [ t ]) -> t | _ -> TUnit in
      let it = fresh_var "it" lty in
      emit f (I.Let (it, I.Atom la));
      let stmts, _, _ =
        in_block f (fun () ->
            let o = tmp f (TNamed ("Option", [ elt ])) (I.CallDyn (0, [], TNamed ("Option", [ elt ]), I.ByPlace (it, []), [])) in
            let c = tmp f TBool (I.IsTag (o, TNamed ("Option", [ elt ]), 1)) in
            let brk, _, _ = in_block f (fun () -> emit f I.Break; f.dead <- true) in
            emit f (I.If (c, brk, []));
            let x = fresh_var n elt in
            emit f (I.Let (x, I.Payload (o, TNamed ("Option", [ elt ]), 0, 0)));
            bind f n x;
            in_loop f (fun () -> ignore (lower_block f b)))
      in
      emit f (I.Loop stmts)
    | SFor (n, _, e, b) ->
      let la = lower f e in
      emit_for f la (tyof f e) e.espan (fun x ->
          bind f n x;
          in_loop f (fun () -> ignore (lower_block f b)))
    | SBreak -> run_defers f (loop_defers f); emit f I.Break; f.dead <- true
    | SContinue -> run_defers f (loop_defers f); emit f I.Continue; f.dead <- true
    | SDefer _ -> failwith "defer is lowered with its block"
    | SYield e ->
      (* a mark Gen splits the function at; it never reaches ownership *)
      let a = lower f e in
      let v = fresh_var "yielded" TUnit in
      emit f (I.Let (v, I.Prim ("$yield", tyof f e, [ a ], s.sspan)))

let lower_fn g c (d : fn_decl) env =
  let ret = match d.fn_ret with Some te -> resolve env te | None -> TUnit in
  let f = new_fctx g env ret None in
  let params =
    List.map
      (fun p ->
        let v = fresh_var ~by_ref:p.prm_mut p.prm_name (resolve env p.prm_ty) in
        bind f p.prm_name v;
        v)
      d.fn_params
  in
  (* the body of a function with a `requires` (Modules.contracts) starts
     knowing its conditions *)
  let base suffix = if String.ends_with ~suffix d.fn_name then Some (String.sub d.fn_name 0 (String.length d.fn_name - String.length suffix)) else None in
  let owner =
    match (base "$body", base "$post") with
    | Some b, _ -> Some b
    | None, Some b when not (Hashtbl.mem g.fns (b ^ "$body")) -> Some b
    | _ -> None
  in
  (* and its parameters' refined types *)
  f.facts <- List.concat_map param_facts d.fn_params;
  (match Option.bind owner (fun b -> Hashtbl.find_opt g.fns (b ^ "$requires")) with
   | Some rd -> f.facts <- f.facts @ List.concat_map (facts_of []) (requires_conds rd)
   | None -> ());
  let a = lower_block_inner f d.fn_body in
  emit f (I.Return a);
  { I.fname = c; params; captures = []; is_closure = false; borrowed = []; ret; body = List.rev f.buf }

let lower_program ?(tests = false) (user_items : item list) : I.program * gctx =
  Hashtbl.reset pure_fn_vars;
  let g =
    { fns = Hashtbl.create 16; structs = Hashtbl.create 16; enums = Hashtbl.create 16;
      ctors = Hashtbl.create 16; instances = Hashtbl.create 16; queue = []; out = []; counter = 0; job = ""; used = Hashtbl.create 16 }
  in
  let owners = Hashtbl.create 16 in
  Hashtbl.reset refines;
  List.iter
    (function
      | IType { ty_name; ty_where = Some r; _ } -> Hashtbl.replace refines ty_name r
      | IIface _ | IType _ -> ()
      | IFn d -> Hashtbl.replace g.fns d.fn_name d
      | IStruct s -> Hashtbl.replace g.structs s.st_name s
      | IEnum e ->
        Hashtbl.replace g.enums e.en_name e;
        List.iter
          (fun (v, _, _) -> Hashtbl.replace owners v (e.en_name :: Option.value ~default:[] (Hashtbl.find_opt owners v)))
          e.en_variants)
    (Prelude.items () @ user_items);
  Hashtbl.iter (fun v ens -> match ens with [ en ] -> Hashtbl.replace g.ctors v en | _ -> ()) owners;
  let test_names =
    let field (p : param) = match p.prm_ty.tdesc with TyName ("Fs", _) -> "fs" | TyName ("Rand", _) -> "rand" | _ -> "clock" in
    if tests then
      List.filter_map
        (function
          | IFn ({ fn_test = Some _; fn_bench = false; _ } as d) ->
            Some (instance g d.fn_name [], List.map field d.fn_params, d.fn_virtual)
          | _ -> None)
        user_items
    else []
  in
  let bench_names =
    let field (p : param) = match p.prm_ty.tdesc with TyName ("Fs", _) -> "fs" | TyName ("Rand", _) -> "rand" | _ -> "clock" in
    if tests then
      List.filter_map
        (function
          | IFn ({ fn_test = Some _; fn_bench = true; _ } as d) -> Some (instance g d.fn_name [], List.map field d.fn_params)
          | _ -> None)
        user_items
    else []
  in
  let main_decl =
    match Hashtbl.find_opt g.fns "main" with
    | Some d when not tests -> Some d
    | _ -> None
  in
  externs := [];
  extern_names := [];
  requests := [];
  Hashtbl.reset prelude_names;
  List.iter (function IFn d -> Hashtbl.replace prelude_names d.fn_name () | _ -> ()) (Prelude.items ());
  List.iter (fun (n, t) -> ignore (instance g n t)) !part_roots;
  let main = match main_decl with Some _ when (match !unit_of with Some mine -> mine "main" | None -> true) -> instance g "main" [] | _ -> "" in
  (* a unit: each of its functions with no type parameters, as written *)
  (match !roots_of with
   | Some mine ->
     List.iter
       (function
         | IFn d when d.fn_gen = [] && d.fn_test = None && d.fn_foreign = None && mine d.fn_name && d.fn_name <> "main" -> ignore (instance g d.fn_name [])
         | _ -> ())
       user_items
   | None -> ());
  let rec drain () =
    match g.queue with
    | (c, d, env) :: rest ->
      g.queue <- rest;
      (* numbers start again in each function, so that a change to one
         leaves the C of the others as it was *)
      g.job <- c;
      g.counter <- 0;
      var_counter := 0;
      guard_counter := 0;
      Hashtbl.reset pure_fn_vars;
      let f = try lower_fn g c d env with Failure m when !unit_of <> None -> failwith (m ^ " in " ^ d.fn_name) in
      (* lowering may have added lifted closures to g.out; read it afterwards *)
      (if Gen.is_generator f then begin
         let elt = match f.ret with TDyn ("Iter", [ t ]) -> t | _ -> failwith "generator result" in
         let frame_name = "#gen_" ^ c in
         let f', next, fields = Gen.transform ~fresh:(fun n t -> fresh_var n t) ~frame_name f elt in
         Hashtbl.replace g.structs frame_name (Prelude.numbered frame_name (List.length fields));
         g.out <- f' :: next :: g.out
       end
       else g.out <- f :: g.out);
      drain ()
    | [] -> ()
  in
  drain ();
  (* a unit without `main` names nothing of it (as the compiler in Limen) *)
  let main_ret = match main_decl with Some { fn_ret = Some te; _ } when main <> "" -> resolve [] te | _ -> TUnit in
  let takes_root = match main_decl with Some d -> d.fn_params <> [] | None -> false in
  ({ I.fns = List.rev g.out; main; main_takes_root = takes_root; main_ret; tests = test_names; benches = bench_names }, g)
