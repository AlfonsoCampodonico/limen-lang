(* Type checker. Collects every error instead of stopping at the first, and
   enforces the capability rules:
   - there is no ambient I/O (E0302),
   - capabilities and functions held through struct/enum fields are tracked
     (Types.authority, Types.fn_holders),
   - main receives the root capability (E0303). *)
open Ast
open Types

let sprintf = Printf.sprintf

(* Interfaces: name -> methods (parameter types without `self`, result). *)
let ifaces : (string, (string * (ty list * ty)) list) Hashtbl.t = Hashtbl.create 8

(* The interface methods declared `fn m(mut self, ...)`, keyed `I::m`. *)
let iface_mut_self : (string, unit) Hashtbl.t = Hashtbl.create 8

let iface_takes_mut_self i m = Hashtbl.mem iface_mut_self (i ^ "::" ^ m)

(* The interfaces whose contracts (SPEC 4) read `self`, so call the
   methods of the value they are checked on: a type that holds a
   capability, a function or a channel cannot be used for one (E0142),
   since its methods could then act on the world from a check. *)
let iface_self_contracts : (string, unit) Hashtbl.t = Hashtbl.create 8

(* A function type's parameters without their `mut` marks, and the marks. *)
let unmut ps = List.map (fun p -> match repr p with TMut t -> t | _ -> p) ps
let mut_flags ps = List.map (fun p -> match repr p with TMut _ -> true | _ -> false) ps

(* Built-in bounds with no methods: `Ordered` (the type has `<`) and `Key`
   (the type can be a map key; keys are ordered too). *)
let builtin_bounds = [ "Ordered"; "Key" ]

(* The type parameters of generic interfaces, `interface Container[T]`; the
   methods in [ifaces] mention them as TParam. *)
let iface_gen : (string, string list) Hashtbl.t = Hashtbl.create 8

(* The refinement of each refined type, by qualified name; its base is in
   [Types.refined]. *)
let refines : (string, Ast.refine) Hashtbl.t = Hashtbl.create 8

(* [t] with a refined type replaced by its base, as operators see it. *)
let unrefined t = match repr t with TRefined (_, b) -> b | t -> t

(* [got] as it goes where [want] is expected: a refined value where its
   base is expected is the base. *)
let widened got want = match (repr got, repr want) with TRefined (_, b), (TInt | TStr | TFixed _) -> b | _ -> got

(* Does integer [v] lie in refinement [r]'s range? *)
let in_range (r : Ast.refine) v =
  (match r.rf_lo with Some l -> Int64.compare v l >= 0 | None -> true) && match r.rf_hi with Some h -> Int64.compare v h <= 0 | None -> true

(* The values a refined type holds, for messages: "1 to 65535", "at least 0",
   "lengths from 1 to 63". *)
let range_words (r : Ast.refine) =
  let s = Int64.to_string in
  let core =
    match (r.rf_lo, r.rf_hi) with
    | Some l, Some h -> sprintf "%s to %s" (s l) (s h)
    | Some l, None -> sprintf "at least %s" (s l)
    | None, Some h -> sprintf "at most %s" (s h)
    | None, None -> "any"
  in
  if r.rf_len then "lengths " ^ core else core

(* The calls `x.m()` through a bound whose interface has a default `m`, by
   the span of `m`: that interface and its arguments. Lowering calls the
   default, `I$m`, for a type without a method `m` of its own. *)
let default_calls : (Span.t, string * ty list) Hashtbl.t = Hashtbl.create 8

(* The calls through an interface bound or a `dyn` value of a method the
   interface gives contracts (SPEC 4), by the span of the method's name:
   the interface and its arguments. Lowering calls the method's
   `I$m$via` (Modules.expand_table) there, which checks them. *)
let iface_calls : (Span.t, string * ty list) Hashtbl.t = Hashtbl.create 8

let via_of i m = i ^ "$" ^ m ^ "$via"

(* Inside `I$m$via` and its parts the method is called as it is. *)
let in_via name =
  let rec go i = i + 4 <= String.length name && (String.sub name i 4 = "$via" || go (i + 1)) in
  go 0

(* The function that is interface [i]'s default method [m], if it has one. *)
let default_of i m = i ^ "$" ^ m

(* A bound: an interface and its type arguments, `Container[Int]`. *)
type bound = string * ty list

let show_bound ((i, args) : bound) = if args = [] then i else i ^ "[" ^ String.concat ", " (List.map show args) ^ "]"
let dyn_of ((i, a) : bound) = TDyn (i, a)
let subst_bound env ((i, args) : bound) : bound = (i, List.map (subst env) args)

(* The methods of an interface, its parameters replaced by the bound's arguments. *)
let iface_methods ((i, args) : bound) =
  let ms = Option.value ~default:[] (Hashtbl.find_opt ifaces i) in
  match Hashtbl.find_opt iface_gen i with
  | Some gs when gs <> [] && List.length gs = List.length args ->
    let env = List.combine gs args in
    List.map (fun (m, (ps, r)) -> (m, (List.map (subst env) ps, subst env r))) ms
  | _ -> ms

(* Bounds on the type parameters of structs and enums, `struct Sorted[T: Ordered]`:
   type -> its parameters, and each parameter's bounds in terms of them. *)
let type_bounds : (string, string list * (string * bound list) list) Hashtbl.t = Hashtbl.create 8

(* Instantiations to check against their bounds once the body's types are
   known: (where, the type used, the bound, the type parameter). *)
let pending : (Span.t * ty * bound * string) list ref = ref []

(* Bounds of generic interfaces at calls: their arguments that are type
   parameters of the callee are inferred from the type's methods as soon as
   the type is known (see [infer_pending]). *)
let to_infer : (ty * bound) list ref = ref []

(* Struct and enum types made or written with type arguments, in the
   function or signature being checked: the arguments are what their fields
   hold, so the rules of fields apply to them (see [check_stored]). *)
let stored : (Span.t * ty) list ref = ref []

(* A use of struct or enum [n] with these type arguments: its bounds apply. *)
let add_type_bounds n args sp =
  if args <> [] then stored := (sp, TNamed (n, args)) :: !stored;
  match Hashtbl.find_opt type_bounds n with
  | Some (gen, bs) when List.length gen = List.length args ->
    let env = List.combine gen args in
    List.iter (fun (g, ifs) -> let t = List.assoc g env in List.iter (fun b -> pending := (sp, t, subst_bound env b, g) :: !pending) ifs) bs
  | _ -> ()

(* Type parameters of the declaration being resolved, used as an array's
   length (true) or as a type (false). One cannot be both. *)
let param_kinds : (string, bool) Hashtbl.t = Hashtbl.create 8

(* Type parameters of the function being resolved used as a `Simd`'s
   number of lanes, each with the bytes of the widest lane its signature
   gives them: a call checks that so many lanes of that width fit in 64
   bytes, and the body cannot make a wider `Simd` of them. *)
let param_lanes : (string, int) Hashtbl.t = Hashtbl.create 8

(* Set while a body is checked: a `Simd[T, N]` written there must fit the
   signature's (see [param_lanes]). *)
let lanes_frozen = ref false

(* [param_lanes] of each generic function, after its signature. *)
let fn_lanes : (string, (string * int) list) Hashtbl.t = Hashtbl.create 8

(* Calls of functions generic over a `Simd`'s lanes, to check once the
   types are known: (where, the length passed, the widest lane's bytes,
   the function, its parameter). *)
let lanes_pending : (Span.t * ty * int * string * string) list ref = ref []



type var_kind = KLet | KParam | KPat | KGroup
type var_info = { vty : ty; vmut : bool; vspan : Span.t; vkind : var_kind }
type fsig = { gen : string list; ps : ty list; ret : ty }
type scope = { mutable vars : (string, var_info) Hashtbl.t; barrier : bool }

(* The variables of a scope that has none yet; [bind] gives the scope a
   table of its own, so the many blocks that bind nothing allocate none. *)
let no_vars : (string, var_info) Hashtbl.t = Hashtbl.create 1

type ctx = {
  structs : (string, struct_decl) Hashtbl.t;
  enums : (string, enum_decl) Hashtbl.t;
  sfields : (string, (string * ty) list) Hashtbl.t; (* field types use TParam *)
  variants : (string, (string * ty list) list) Hashtbl.t;
  owners : (string, string list) Hashtbl.t; (* variant -> enums defining it *)
  fns : (string, fsig) Hashtbl.t;
  mutable diags : Diag.t list;
}

type fctx = {
  ret_ty : ty;
  mutable scopes : scope list;
  mutable loops : int;
  genv : (string * ty) list;
  mutable in_group : int; (* inside a group body: no return, no `?` *)
  mutable in_defer : int; (* inside a deferred body: nothing may leave it *)
  ret_te : ty_expr option; (* the declared result type, for fix-its *)
  yield_ty : ty option; (* a generator: the type of what it yields (its result is `Iter` of it) *)
}

(* [via]: for each capability not written in the parameters' types, the
   path through the struct or enum that holds it, `Client.net`. *)
type fn_info = {
  name : string;
  span : Span.t;
  caps : cap list;
  via : (cap * string) list;
  callbacks : bool;
  callbacks_via : string option; (* the path to the function a parameter holds through a field, `Handlers.on_get` *)
  shares : bool; (* it takes a channel, Atomic or Shared: state tasks share, so it is not pure *)
  libs : string list;
      (* the C libraries it reaches with a Foreign: its own when it is a
         foreign function, and those of the functions it uses that take a
         Foreign, sorted *)
  pure_if : string list;
      (* its parameters of function type, when it only calls them or passes
         them on to a function that is pure if they are: it is pure when
         the functions it is given are *)
}

(* The capabilities values of these types hold, in [all_caps] order, each
   with where it comes from when no type writes it: the first type's path. *)
let authority_of ts =
  let found = List.fold_left (fun acc t -> caps_in t acc) [] ts in
  let written = List.fold_left (fun acc t -> caps_written t acc) [] ts in
  List.filter_map
    (fun c ->
      if not (List.mem c found) then None
      else if List.mem c written then Some (c, None)
      else Some (c, List.find_map (fun t -> via t c) ts))
    all_caps

(* The types a function reaches through the methods of its type
   parameters' bounds, with the methods' paths: `x.give()` in
   `fn f[T: Giver](x: T)` gets what `Giver.give`'s parameter and result
   types hold. Followed through bounds of bounds: the interface of each
   `dyn` type a method's signature mentions is a bound on the value inside,
   so its methods are reached too, with the path through them,
   `Outer.get, Inner.give`. Breadth first, so the shortest path comes
   first, and the outermost `dyn` first: in `dyn Box[dyn Leaf]`, `Leaf` is
   reached through `Box`'s methods, and only through its arguments
   directly when they do not reach it. Each interface is entered once
   whatever its arguments, so one that mentions itself, even with growing
   arguments (`dyn Grow[Option[T]]`), ends; what a later mention's
   arguments hold is already counted by the method that mentions it, and
   the `dyn` types inside them are followed. *)
let rec outer_dyns t = match repr t with TDyn (j, ja) -> [ (j, ja) ] | _ -> List.concat_map outer_dyns (children t)

let reached_types bounds =
  let seen = Hashtbl.create 8 and out = ref [] and q = Queue.create () in
  let rec visit pre ((j, ja) as b) =
    if not (Hashtbl.mem seen j) then begin
      Hashtbl.replace seen j ();
      Queue.push (pre, b) q
    end
    else List.iter (visit pre) (List.concat_map outer_dyns ja)
  in
  List.iter (fun (_, bs) -> List.iter (visit "") bs) bounds;
  while not (Queue.is_empty q) do
    let pre, ((i, args) as b) = Queue.pop q in
    List.iter
      (fun (m, (ps, r)) ->
        let path = pre ^ i ^ "." ^ m in
        let ts = ps @ [ r ] in
        out := (path, ts) :: !out;
        List.iter (visit (path ^ ", ")) (List.concat_map outer_dyns ts))
      (iface_methods b);
    List.iter (visit pre) (List.concat_map outer_dyns args)
  done;
  List.rev !out

(* The capabilities a function with parameter types [ps] and these bounds
   holds, in [all_caps] order: those of [authority_of ps], then those only
   its bounds' methods reach, and the methods of the bounds they mention
   ([reached_types], given as [through]), each with the first method's
   path. *)
let fn_authority ps through =
  let held = authority_of ps in
  List.filter_map
    (fun c ->
      match List.assoc_opt c held with
      | Some p -> Some (c, p)
      | None -> List.find_map (fun (path, ts) -> if List.exists (fun t -> List.mem c (caps_in t [])) ts then Some (c, Some path) else None) through)
    all_caps

(* "`T` holds capability `C`", and through which field when T does not
   write it, for the messages that refuse a type holding authority. *)
let held t =
  match authority_of [ t ] with
  | (c, Some path) :: _ -> Some (sprintf "`%s` holds capability `%s` through `%s`" (show t) (cap_name c) path)
  | (c, None) :: _ -> Some (sprintf "`%s` holds capability `%s`" (show t) (cap_name c))
  | [] -> None

let err ctx ?notes ?fix code span msg = ctx.diags <- Diag.make ?notes ?fix code span msg :: ctx.diags

(* W0003. The items written `@deprecated("msg")`, by key: a function's or
   type's qualified name (`m.load`, `Config`), a method `Type::name`, a field
   `Struct.field`, a variant `Enum.Variant`; each to its message and the file
   that declares it. *)
let deprecated : (string, string * string) Hashtbl.t = Hashtbl.create 8

(* the uses reported, so a use the checker reaches twice warns once *)
let deprecated_seen : (string * Span.t, unit) Hashtbl.t = Hashtbl.create 8

(* A use of [key] at [sp], named [what]: W0003 when [key] is deprecated and
   the use is in another file than its declaration. *)
(* the function being checked ("" for declarations) *)
let cur_fn = ref ""

let deprecated_use ctx ~what ~key (sp : Span.t) =
  match Hashtbl.find_opt deprecated key with
  (* the conversions json, yaml and sql derive (`json.to$N`) are not uses
     anyone wrote *)
  | Some (msg, file) when sp.file <> file && not (String.contains !cur_fn '$') && not (Hashtbl.mem deprecated_seen (key, sp)) ->
    Hashtbl.replace deprecated_seen (key, sp) ();
    ctx.diags <- Diag.make ~severity:Diag.Warning "W0003" sp (sprintf "`%s` is deprecated: %s" what msg) :: ctx.diags
  | _ -> ()

(* an item's name without its module: `load` for `m.load` *)
let short n = match String.rindex_opt n '.' with Some i -> String.sub n (i + 1) (String.length n - i - 1) | None -> n

(* How deep each rule looks into a type (Types.refused). Equality refuses
   shared state, functions and `dyn` values anywhere in the type, and a
   capability written at its top (one held anywhere is [held]'s). Printing
   refuses shared state anywhere, and a function or capability at the top:
   inside a value they print as `<fn>` and `<Net>`. A struct or enum field,
   and so a type argument of a struct or enum, refuses shared state
   anywhere; functions can be stored, and a type holding one through its
   fields is refused wherever a function is (Types.fn_holders). *)
let equality = { state = Deep; fns = Deep; dyns = Deep; caps = Top }
let printing = { state = Deep; fns = Top; dyns = Never; caps = Top }
let storing = { state = Deep; fns = Never; dyns = Never; caps = Never }

let holds_uncomparable t u = sprintf "`%s` holds `%s`, which cannot be compared" (show t) (show u)

(* "`T` holds a function through `App.routes.run`", for a type that holds
   one only through a struct's or enum's fields. *)
let holds_fn_through t = Option.map (fun p -> sprintf "`%s` holds a function through `%s`" (show t) p) (fn_via t)

(* Why [t], which [refused] found refuses at [found], cannot be compared. *)
let uncomparable t found =
  match found with
  | Itself -> (match (kind t, holds_fn_through t) with Named _, Some h -> Some h | _ -> None)
  | Inside u -> (match (kind u, holds_fn_through t) with Named _, Some h -> Some h | _ -> Some (holds_uncomparable t u))

(* E0201 when built-in [name] compares values of type [t] that have no
   equality: functions, channels, `dyn` values, capabilities, and values
   holding one of them, as `==` refuses them. *)
let refuse_compare ctx sp name t =
  match refused equality t with
  | Some found -> (
    match uncomparable t found with
    | Some why -> err ctx "E0201" sp (sprintf "`%s` compares values, and %s" name why)
    | None -> err ctx "E0201" sp (sprintf "`%s` compares values, and values of type `%s` cannot be compared" name (show t)))
  | None -> (
    match held t with
    | Some h ->
      err ctx "E0201" sp (sprintf "`%s` compares values, and %s" name h)
        ~notes:[ "capabilities have no equality, so neither has a value holding one; compare something it holds that is not a capability, as in `xs.any(|x| x.name == name)`" ]
    | None -> ())
let plural n = if n = 1 then "" else "s"

(* "its first parameter", for a callee whose parameters have no names. *)
let ordinal_param k =
  match List.nth_opt [ "first"; "second"; "third"; "fourth"; "fifth"; "sixth"; "seventh"; "eighth"; "ninth"; "tenth" ] k with
  | Some w -> sprintf "its %s parameter" w
  | None -> sprintf "its parameter %d" (k + 1)

let lev a b =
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

let suggest name cands =
  let limit = if String.length name <= 3 then 1 else max 2 (String.length name / 3) in
  List.fold_left
    (fun best c ->
      if c = name then best
      else
        let d = lev name c in
        match best with
        | Some (_, bd) when bd <= d -> best
        | _ -> if d <= limit then Some (c, d) else best)
    None cands
  |> Option.map fst

let did_you_mean ctx ?(notes = []) code span msg name cands =
  match suggest name cands with
  | Some s ->
    err ctx ~notes
      ~fix:{ Diag.fmsg = sprintf "did you mean `%s`?" s; edits = [ { Diag.at = span; replacement = s } ] }
      code span msg
  | None -> err ctx ~notes code span msg

let param_kind ctx g len sp =
  match Hashtbl.find_opt param_kinds g with
  | Some k when k <> len ->
    err ctx "E0102" sp (sprintf "`%s` is used both as a type and as an array length" g)
      ~notes:[ "a type parameter in an array's size stands for a length, as in `fn sum[N](xs: Array[Int, N])`; use another parameter for the type" ]
  | Some _ -> ()
  | None -> Hashtbl.replace param_kinds g len

(* Between integer types, the conversion that would make [got] a [want]. *)
let int_conversion want got =
  match (repr want, repr got) with
  | (TFixed _ as w), (TInt | TFixed _) -> [ sprintf "convert it with `.to_%s()`" (String.lowercase_ascii (show w)) ]
  | TInt, TFixed _ -> [ "convert it with `.to_int()`" ]
  | TFloat32, TFloat -> [ "convert it with `.to_float32()`" ]
  | TFloat, TFloat32 -> [ "convert it with `.to_float()`" ]
  | _ -> []

let unify_at ctx span want got =
  try unify want got
  with Mismatch -> err ctx "E0201" span (sprintf "expected `%s`, found `%s`" (show want) (show got)) ~notes:(int_conversion want got)

(* Does [v] fit in the fixed-size type of [bits], signed when [s]? *)
let fixed_fits s bits v =
  if s then Int64.compare v (Int64.neg (Int64.shift_left 1L (bits - 1))) >= 0 && Int64.compare v (Int64.shift_left 1L (bits - 1)) < 0
  else Int64.compare v 0L >= 0 && (bits = 64 || Int64.compare v (Int64.shift_left 1L bits) < 0)

let does_not_fit v s bits =
  let lo, hi = fixed_range s bits in
  sprintf "%s does not fit in %s `%s`, which holds %s to %s" v (if s then "an" else "a") (show (TFixed (s, bits))) lo hi

(* The bytes a `Simd` lane of type [t] takes, if [t] can be one. *)
let simd_lane_bytes t =
  match repr t with
  | TInt | TFloat -> Some 8
  | TFloat32 -> Some 4
  | TFixed (_, bits) -> Some (bits / 8)
  | TBool -> Some 1
  | _ -> None

let simd_counts = [ 2; 4; 8; 16; 32; 64 ]

(* Why `Simd[lane, n]` cannot be, if it cannot: a message and its notes.
   [n] is a number, or a type parameter of the function, which fits when
   its signature has a `Simd` of as many lanes at least as wide. *)
let simd_unfit lane n =
  match (simd_lane_bytes lane, repr n) with
  | Some bytes, TLen n ->
    if not (List.mem n simd_counts) then Some (sprintf "a `Simd` has 2, 4, 8, 16, 32 or 64 lanes, not %d" n, [])
    else if n * bytes > 64 then
      Some
        ( sprintf "`Simd[%s, %d]` is %d bytes, more than the 64 of the widest vector register" (show lane) n (n * bytes),
          [ sprintf "`Simd[%s, %d]` is the widest" (show lane) (64 / bytes) ] )
    else None
  | Some bytes, TParam g -> (
    let note = sprintf "a call checks that `%s` lanes of the signature's widest fit in 64 bytes: give the signature a `Simd[%s, %s]`" g (show lane) g in
    match Hashtbl.find_opt param_lanes g with
    | Some b when bytes <= b -> None
    | Some b ->
      Some (sprintf "`Simd[%s, %s]` could be more than 64 bytes: the signature's `Simd`s of `%s` lanes have lanes of %d byte%s" (show lane) g g b (if b = 1 then "" else "s"), [ note ])
    | None -> Some (sprintf "`Simd[%s, %s]` needs a `Simd` of `%s` lanes in the signature, which says how many `%s` can be" (show lane) g g g, [ note ]))
  | _ -> None

(* Do two numbers of lanes say the same? *)
let same_lanes a b = match (repr a, repr b) with TLen x, TLen y -> x = y | TParam x, TParam y -> x = y | x, y -> x == y

let builtin_types = [ "Int"; "Float"; "Float32"; "Bool"; "Str"; "Bytes"; "List"; "Array"; "Simd"; "Chan"; "Atomic"; "Shared"; "Root"; "Net"; "Fs"; "Stdout"; "Stderr"; "Clock"; "Listen"; "Listener"; "Conn"; "Rand"; "Stdin"; "Env"; "Exec"; "Foreign"; "Revoker"; "Signals"; "UdpConn"; "UdpListener"; "UdpPeer"; "Map" ]

(* Names other languages use for ambient I/O, mapped to the capability way. *)
let ambient =
  [ ("print", "Stdout", "out.print(...)"); ("println", "Stdout", "out.print(...)");
    ("eprint", "Stderr", "stderr.print(...)"); ("puts", "Stdout", "out.print(...)");
    ("open", "Fs", "fs.read(path)"); ("read_file", "Fs", "fs.read(path)");
    ("write_file", "Fs", "fs.write(path, text)"); ("fetch", "Net", "net.get(url)");
    ("http_get", "Net", "net.get(url)"); ("now", "Clock", "clock.now_ms()");
    ("time", "Clock", "clock.now_ms()"); ("sleep", "Clock", "clock.sleep(ms)"); ("random", "Rand", "rand.int(lo, hi)");
    ("rand", "Rand", "rand.int(lo, hi)"); ("input", "Stdin", "stdin.read_line()");
    ("read_line", "Stdin", "stdin.read_line()"); ("getenv", "Env", "env.get(name)");
    ("system", "Exec", "exec.run(program, args)"); ("spawn", "Exec", "exec.run(program, args)");
    ("popen", "Exec", "exec.run(program, args)") ]

(* ---------- type expressions ---------- *)

let rec resolve ctx env (te : ty_expr) : ty =
  let iface_note n =
    let gs = Option.value ~default:[] (Hashtbl.find_opt iface_gen n) in
    if gs = [] then sprintf "take a type parameter bounded by it: `fn f[T: %s](x: T)`" n
    else
      let gs = String.concat ", " gs in
      sprintf "take a type parameter bounded by it: `fn f[C: %s[%s], %s](x: C)`" n gs gs
  in
  match te.tdesc with
  | TyUnit -> TUnit
  | TyFn (ps, r) -> TFn (List.map (resolve ctx env) ps, resolve ctx env r)
  | TyMut t -> TMut (resolve ctx env t)
  | TyInt _ ->
    err ctx "E0102" te.tspan "a number is only allowed as the size of an `Array`, as in `Array[Int, 3]`";
    TErr
  | TyName ("Array", [ elt; { tdesc = TyInt n; _ } ]) ->
    if n < 0 then (err ctx "E0102" te.tspan "an array size cannot be negative"; TErr)
    else TArray (resolve ctx env elt, TLen n)
  | TyName ("Array", [ elt; { tdesc = TyName (g, []); tspan } ]) when List.mem_assoc g env ->
    (* generic over the length: `fn sum[N](xs: Array[Int, N])` *)
    param_kind ctx g true tspan;
    TArray (resolve ctx env elt, List.assoc g env)
  | TyName ("Simd", [ elt; ({ tdesc = TyInt _ | TyName (_, []); _ } as size) ])
    when (match size.tdesc with TyInt _ -> true | TyName (g, _) -> List.mem_assoc g env | _ -> false) -> (
    let lane = resolve ctx env elt in
    let n =
      match size.tdesc with
      | TyName (g, _) ->
        (* generic over the lanes: `fn sum[N](v: Simd[Float32, N])` *)
        param_kind ctx g true size.tspan;
        List.assoc g env
      | TyInt n -> TLen n
      | _ -> TErr
    in
    match simd_lane_bytes lane with
    | None when repr lane = TErr -> TErr
    | None ->
      err ctx "E0102" elt.tspan (sprintf "a `Simd` lane is a number type or Bool, not `%s`" (show lane))
        ~notes:[ "Int, Int8 to Int32, UInt8 to UInt64, Float, Float32 or Bool" ];
      TErr
    | Some bytes -> (
      (match repr n with
       | TParam g when not !lanes_frozen ->
         (* the signature: say how wide its lanes are *)
         Hashtbl.replace param_lanes g (max bytes (Option.value ~default:0 (Hashtbl.find_opt param_lanes g)))
       | _ -> ());
      match simd_unfit lane n with
      | Some (msg, notes) -> err ctx "E0102" te.tspan msg ~notes; TErr
      | None -> TSimd (repr lane, n)))
  | TyName ("Simd", _) ->
    err ctx "E0109" te.tspan "`Simd` takes a lane type and a number of lanes, as in `Simd[Float32, 8]`";
    TErr
  | TyName ("Array", _) ->
    err ctx "E0109" te.tspan "`Array` takes an element type and a size, as in `Array[Float, 4]`"
      ~notes:[ "the size is a number, or a type parameter that stands for one: `fn sum[N](xs: Array[Int, N])`" ];
    TErr
  | TyName ("Iter", [ a ]) -> TDyn ("Iter", [ resolve ctx env a ])
  | TyName ("Iter", args) ->
    err ctx "E0109" te.tspan (sprintf "`Iter` takes 1 type argument, found %d" (List.length args))
      ~notes:[ "write the type of the values it hands out: `Iter[Int]`" ];
    TErr
  | TyName ("dyn", [ { tdesc = TyName (i, _); tspan } ]) when List.mem i builtin_bounds ->
    err ctx "E0102" tspan (sprintf "`%s` is a built-in bound, not an interface with methods; it cannot be `dyn`" i)
      ~notes:[ sprintf "use it on a type parameter: `fn f[T: %s](x: T)`" i ];
    TErr
  | TyName ("dyn", [ { tdesc = TyName (i, args); tspan } ]) ->
    deprecated_use ctx ~what:(short i) ~key:i tspan;
    if Hashtbl.mem ifaces i then (match bound_args ctx env i args tspan with Some a -> TDyn (i, a) | None -> TErr)
    else begin
      did_you_mean ctx "E0102" tspan (sprintf "unknown interface `%s`" i) i (List.of_seq (Hashtbl.to_seq_keys ifaces));
      TErr
    end
  | TyName (n, args) -> (
    let args' = List.map (resolve ctx env) args in
    let want k =
      if List.length args <> k then begin
        err ctx "E0109" te.tspan
          (sprintf "`%s` takes %d type argument%s, found %d" n k (plural k) (List.length args));
        false
      end
      else true
    in
    let simple t = if want 0 then t else TErr in
    match n with
    | "Int" -> simple TInt
    | "Float" -> simple TFloat
    | "Float32" -> simple TFloat32
    | "Bool" -> simple TBool
    | "Str" -> simple TStr
    | "Bytes" -> simple TBytes
    | "Int64" -> simple TInt
    | "Int8" | "Int16" | "Int32" | "UInt8" | "UInt16" | "UInt32" | "UInt64" -> simple (Option.get (fixed_of_name n))
    | "List" -> if want 1 then TList (List.hd args') else TErr
    | "Root" -> simple (TCap Root)
    | "Net" -> simple (TCap Net)
    | "Fs" -> simple (TCap Fs)
    | "Stdout" -> simple (TCap Stdout)
    | "Stderr" -> simple (TCap Stderr)
    | "Clock" -> simple (TCap Clock)
    | "Listen" -> simple (TCap Listen)
    | "Listener" -> simple (TCap Listener)
    | "Conn" -> simple (TCap Conn)
    | "Rand" -> simple (TCap Rand)
    | "Stdin" -> simple (TCap Stdin)
    | "Env" -> simple (TCap Env)
    | "Exec" -> simple (TCap Exec)
    | "Foreign" -> simple (TCap Foreign)
    | "Revoker" -> simple (TCap Revoker)
    | "Signals" -> simple (TCap Signals)
    | "UdpConn" -> simple (TCap UdpConn)
    | "UdpListener" -> simple (TCap UdpListener)
    | "UdpPeer" -> simple (TCap UdpPeer)
    | "Chan" -> if want 1 then TChan (List.hd args') else TErr
    | "Atomic" -> simple TAtomic
    | "Shared" -> if want 1 then TShared (List.hd args') else TErr
    | "Map" -> if want 2 then TMap (List.nth args' 0, List.nth args' 1) else TErr
    | _ when (not (List.mem_assoc n env)) && Hashtbl.mem Types.refined n ->
      deprecated_use ctx ~what:(short n) ~key:n te.tspan;
      simple (TRefined (n, Hashtbl.find Types.refined n))
    | _ -> (
      match List.assoc_opt n env with
      | Some t -> param_kind ctx n false te.tspan; simple t
      | None -> (
        let gen =
          match Hashtbl.find_opt ctx.structs n with
          | Some s -> Some s.st_gen
          | None -> Option.map (fun e -> e.en_gen) (Hashtbl.find_opt ctx.enums n)
        in
        match gen with
        | Some g ->
          deprecated_use ctx ~what:(short n) ~key:n te.tspan;
          if want (List.length g) then begin
            add_type_bounds n args' te.tspan;
            TNamed (n, args')
          end
          else TErr
        | None ->
          let cands =
            builtin_types
            @ List.of_seq (Hashtbl.to_seq_keys ctx.structs)
            @ List.of_seq (Hashtbl.to_seq_keys ctx.enums)
            @ List.map fst env
          in
          if Hashtbl.mem ifaces n then
            err ctx "E0102" te.tspan (sprintf "`%s` is an interface, not a type" n) ~notes:[ iface_note n ]
          else did_you_mean ctx "E0102" te.tspan (sprintf "unknown type `%s`" n) n cands;
          TErr)))

(* The type arguments of interface [i], written [args]: exactly as many as it has parameters. *)
and bound_args ctx env i args sp =
  let gs = Option.value ~default:[] (Hashtbl.find_opt iface_gen i) in
  if List.length gs = List.length args then Some (List.map (resolve ctx env) args)
  else begin
    let k = List.length gs in
    err ctx "E0109" sp (sprintf "interface `%s` takes %d type argument%s, found %d" i k (plural k) (List.length args))
      ~notes:
        [ (if k = 0 then sprintf "write it without arguments: `%s`" i
           else sprintf "write it with its type argument%s: `%s[%s]`" (plural k) i (String.concat ", " gs)) ];
    None
  end

(* A bound on a type parameter: `Shape`, `Ordered`, `Container[Int]`. *)
and resolve_bound ctx env (b : ty_expr) : bound option =
  match b.tdesc with
  | TyName (i, args) when Hashtbl.mem ifaces i ->
    deprecated_use ctx ~what:(short i) ~key:i b.tspan;
    Option.map (fun a -> (i, a)) (bound_args ctx env i args b.tspan)
  | TyName (i, _) ->
    did_you_mean ctx "E0102" b.tspan (sprintf "unknown interface `%s`" i) i (List.of_seq (Hashtbl.to_seq_keys ifaces));
    None
  | _ -> err ctx "E0102" b.tspan "a bound is an interface"; None

(* Channels cannot hide in a struct or enum; capabilities and functions can,
   and the types holding them are tracked (Types.authority,
   Types.fn_holders). *)
let check_storable ctx span t =
  match refused storing t with
  | None -> ()
  | Some found -> (
    match kind (match found with Itself -> t | Inside u -> u) with
    | State "channel" ->
      err ctx "E0305" span
        (sprintf "channel type `%s` cannot be stored in a struct or enum field" (show t))
        ~notes:[ "pass the channel as a parameter or capture it in a task's closure instead" ]
    | State _ ->
      err ctx "E0305" span
        (sprintf "an `Atomic` or `Shared` value cannot be stored in a struct or enum field, and `%s` holds one" (show t))
        ~notes:[ "like a channel, pass it as a parameter or capture it in a closure instead" ]
    | Func | Plain | Cap _ | Dyn | Named _ -> (* [storing] refuses only shared state *) ())

(* A struct or enum of the program's own, not a tuple or one of the
   prelude's (Option and Result hold values as a List does). *)
let own_type ctx n =
  (not (is_tuple_name n))
  &&
  match Hashtbl.find_opt ctx.structs n with
  | Some s -> s.st_span.file <> Prelude.file
  | None -> ( match Hashtbl.find_opt ctx.enums n with Some e -> e.en_span.file <> Prelude.file | None -> false)

(* The struct and enum types made or written with type arguments since the
   last call: an argument is what a field holds, so it cannot be or hold a
   channel, Atomic or Shared (E0305), however deep. *)
let check_stored ctx =
  let ts = List.rev !stored in
  stored := [];
  List.iter (fun (sp, t) -> match repr t with TNamed (n, _) when own_type ctx n -> check_storable ctx sp t | _ -> ()) ts

(* ---------- scopes ---------- *)

let push f = f.scopes <- { vars = no_vars; barrier = false } :: f.scopes
let pop f = f.scopes <- List.tl f.scopes
let bind f name info =
  let s = List.hd f.scopes in
  if s.vars == no_vars then s.vars <- Hashtbl.create 8;
  Hashtbl.replace s.vars name info

(* Returns the variable and whether the lookup crossed a closure boundary. *)
let rec lookup_in name crossed = function
  | [] -> None
  | s :: rest -> (
    match if s.vars == no_vars then None else Hashtbl.find_opt s.vars name with
    | Some v -> Some (v, crossed)
    | None -> lookup_in name (crossed || s.barrier) rest)

let lookup f name = lookup_in name false f.scopes

(* [lookup] for when whether it crossed a closure does not matter *)
let rec find_in name = function
  | [] -> None
  | s :: rest -> ( match if s.vars == no_vars then None else Hashtbl.find_opt s.vars name with None -> find_in name rest | found -> found)

let find_var f name = find_in name f.scopes
let rec bound_in name = function [] -> false | s :: rest -> (s.vars != no_vars && Hashtbl.mem s.vars name) || bound_in name rest
let is_local f name = bound_in name f.scopes

(* The Foreign values of the function being checked narrowed to known
   libraries with `only("lib")`: by variable (name and where it is bound). *)
let foreign_known : ((string * Span.t) * string list) list ref = ref []

(* The libraries a Foreign expression is known to be narrowed to: a variable
   bound to one, or `x.only("lib")`. None when it is not known here. *)
let rec known_foreign f (e : expr) =
  match e.edesc with
  | EVar m -> ( match find_var f m with Some v -> List.assoc_opt (m, v.vspan) !foreign_known | None -> None)
  | EMethod (r, "only", _, [ { edesc = EStr [ SPLit lib ]; _ } ]) when (match repr r.ety with TCap Foreign -> true | _ -> false) -> (
    match known_foreign f r with
    | Some s -> Some (if lib = "*" then s else if List.mem lib s || List.mem "*" s then [ lib ] else [])
    | None -> if lib = "*" then None else Some [ lib ])
  | _ -> None

let visible_names ctx f =
  List.concat_map (fun s -> List.of_seq (Hashtbl.to_seq_keys s.vars)) f.scopes
  @ List.of_seq (Hashtbl.to_seq_keys ctx.fns)
  @ List.of_seq (Hashtbl.to_seq_keys ctx.owners)
  @ [ "panic"; "channel"; "atomic"; "shared"; "assert"; "assert_eq"; "map"; "catch"; "bytes"; "bytes_of"; "keep"; "embed"; "embed_bytes"; "embed_dir"; "default"; "splat"; "simd" ]

(* Generic functions' bounds: function -> type parameter -> interfaces. *)
let fn_bounds : (string, (string * bound list) list) Hashtbl.t = Hashtbl.create 8

(* Every function's bounds as seen inside it, declared and implied, and its
   type parameters that stand for array lengths. *)
let fn_cur_bounds : (string, (string * bound list) list) Hashtbl.t = Hashtbl.create 8
let fn_kinds : (string, (string * bool) list) Hashtbl.t = Hashtbl.create 8

(* Bounds of the type parameters of the function being checked: the ones
   it declares, and the ones its parameter types imply (`self: Sorted[T]`
   gives T the bounds of `Sorted`'s parameter). *)
let cur_bounds : (string * bound list) list ref = ref []

let bounds_of g = Option.value ~default:[] (List.assoc_opt g !cur_bounds)

(* Whether type parameter [g] of the function being checked has bound [b]. *)
let bounded g b =
  let bs = List.map fst (bounds_of g) in
  List.mem b bs || (b = "Ordered" && List.mem "Key" bs)

(* Key types of maps created in the function being checked: they must end
   up Int, Str or Bool. *)
let map_keys : (Span.t * ty) list ref = ref []

(* Values compared by a built-in method or standard library function in
   the function being checked, with the method's name: they must not hold
   authority, as with `==`. *)
let compared : (Span.t * ty * string) list ref = ref []

(* Which type parameters each generic function compares (`==`, `!=`, and
   the built-ins that compare), found from the bodies: the types compared
   in the function being checked, the generic functions it uses with their
   type arguments, and, once every body is checked, the parameters each
   function compares itself and through the generic functions it calls. A
   use whose type argument has no equality is then refused (E0201).
   [cur_fn], the function being checked, is declared above, by W0003. *)
let eq_types : ty list ref = ref []
let uses_here : (Span.t * string * (string * ty) list) list ref = ref []
let compares_direct : (string, string list) Hashtbl.t = Hashtbl.create 16
let generic_uses : (string * Span.t * string * (string * ty) list) list ref = ref []

(* A use whose name starts with this is `x.m(...)` on a value of a bounded
   type parameter, `"?m"`, with the receiver's type as `self`: the method
   that runs is chosen by the type argument, so E0118 links it to each
   method `m` whose receiver could be that type. *)
let dispatch_mark = "?"

(* How the function being checked uses its parameters of function type:
   called, passed on to a function at a parameter (`passes`), or anything
   else (`escaped`: stored, returned, captured by a closure, sent). *)
let cb_params : (string * Span.t) list ref = ref []
let cb_escaped = ref false
let cb_passes : (string * int) list ref = ref []
let arg_of : (string * int) option ref = ref None
let cb_uses : (string, bool * (string * int) list) Hashtbl.t = Hashtbl.create 16

(* The functions each function uses by name (calls, methods, values), for
   the C libraries it reaches; the library of each foreign function; and
   (foreign_known, above) the Foreign values narrowed to known libraries. *)
let refs_here : string list ref = ref []
let fn_refs : (string, string list) Hashtbl.t = Hashtbl.create 16
let foreign_libs : (string, string) Hashtbl.t = Hashtbl.create 8

(* pairs, as long as the shorter list *)
let rec zip a b = match (a, b) with x :: a, y :: b -> (x, y) :: zip a b | _ -> []

let rec params_in acc t =
  match repr t with
  | TParam g -> if List.mem g acc then acc else acc @ [ g ]
  | TList a | TChan a | TGroup a -> params_in acc a
  | TArray (a, n) | TSimd (a, n) -> params_in (params_in acc a) n
  | TMap (k, v) -> params_in (params_in acc k) v
  | TFn (ps, r) -> params_in (List.fold_left params_in acc ps) r
  | TMut a -> params_in acc a
  | TNamed (_, xs) | TDyn (_, xs) -> List.fold_left params_in acc xs
  | _ -> acc

let rec resolved t =
  match repr t with
  | TList a -> TList (resolved a)
  | TChan a -> TChan (resolved a)
  | TGroup a -> TGroup (resolved a)
  | TArray (a, n) -> TArray (resolved a, resolved n)
  | TSimd (a, n) -> TSimd (resolved a, resolved n)
  | TMap (k, v) -> TMap (resolved k, resolved v)
  | TFn (ps, r) -> TFn (List.map resolved ps, resolved r)
  | TMut a -> TMut (resolved a)
  | TNamed (n, xs) -> TNamed (n, List.map resolved xs)
  | TDyn (i, xs) -> TDyn (i, List.map resolved xs)
  | t -> t

let add_bounds fname env sp =
  if env <> [] then uses_here := (sp, fname, env) :: !uses_here;
  (match Hashtbl.find_opt fn_lanes fname with
   | Some ls -> List.iter (fun (g, b) -> match List.assoc_opt g env with Some t -> lanes_pending := (sp, t, b, fname, g) :: !lanes_pending | None -> ()) ls
   | None -> ());
  if !cur_fn <> "" && not (List.mem fname !refs_here) then refs_here := fname :: !refs_here;
  match Hashtbl.find_opt fn_bounds fname with
  | None -> ()
  | Some bs ->
    List.iter
      (fun (g, ifs) ->
        match List.assoc_opt g env with
        | Some t ->
          List.iter
            (fun b ->
              let b = subst_bound env b in
              pending := (sp, t, b, g) :: !pending;
              if snd b <> [] then to_infer := (t, b) :: !to_infer)
            ifs
        | None -> ())
      bs

(* The built-in methods written in Limen that the program calls: only their
   bodies are checked (and only they are compiled). *)
let used_methods : (string, unit) Hashtbl.t = Hashtbl.create 16

(* The built-in methods and the interface default methods the function being
   checked calls, for incremental checking (check_incremental), which replays
   them when it does not check the body again. *)
let methods_here : string list ref = ref []
let defaults_here : (Span.t * (string * ty list)) list ref = ref []
let ifaces_here : (Span.t * (string * ty list)) list ref = ref []

(* Methods by `Type::name`: whether they are `pub`, and the file (module)
   that defines them. A private method can only be called from its own file. *)
let method_owner : (string, bool * string) Hashtbl.t = Hashtbl.create 16

(* ---------- private fields ---------- *)

(* The modules of the program's dependencies, set when it is loaded: a fix is
   never offered in their files, nor in the standard library's. *)
let outside : string list ref = ref []

let module_of n = match String.rindex_opt n '.' with Some i -> String.sub n 0 i | None -> ""
let outside_file n (sp : Span.t) = String.starts_with ~prefix:"<std>/" sp.file || List.mem (module_of n) !outside

(* Whether code of another file than [s]'s is held to what [s] shows: not
   what the compiler wrote, the conversions (`json.to$N`) and the methods
   that forward to an embedded struct's. *)
let from_outside (s : struct_decl) file =
  s.st_span.file <> file && not (is_tuple_name s.st_name) && not (String.contains !cur_fn '$') && not (Embed.is_forwarder !cur_fn)

let shows (s : struct_decl) file f = (not (from_outside s file)) || Embed.shows s file f

(* The fields of struct [n] that the code of [file] may name, among [fs]. *)
let shown_fields ctx n file fs =
  match Hashtbl.find_opt ctx.structs n with
  | Some s when from_outside s file -> List.filter (fun (f, _) -> shows s file f) fs
  | _ -> fs

(* E0402: [sp] names field [f] of struct [n], which is private to another
   file. [via]: the member found through it, when [f] is embedded. *)
let private_field ?via ctx n f (sp : Span.t) =
  let s = Hashtbl.find ctx.structs n in
  let fix =
    match List.find_opt (fun (n, _, _) -> n = f) s.st_fields with
    | Some (_, fsp, _) when not (outside_file n s.st_span) ->
      Some { Diag.fmsg = sprintf "mark `%s` `pub`" f; edits = [ { Diag.at = Span.at_start fsp; replacement = "pub " } ] }
    | _ -> None
  in
  let through = match via with Some m -> [ sprintf "`%s` is reached through it" m ] | None -> [] in
  err ?fix ctx "E0402" sp (sprintf "field `%s` of `%s` is private" f n)
    ~notes:(through @ [ sprintf "only code in %s can use it" s.st_span.file ])

(* The file of the `match` whose arms are being counted, or "" to leave out
   the variants that enums may gain: there are none to see in what the
   compiler wrote. *)
let match_file = ref ""

(* Whether enum [n] may have variants that the `match` cannot name: it ends
   with `..` and another module declares it. *)
let may_gain ctx n =
  !match_file <> "" && (match Hashtbl.find_opt ctx.enums n with Some e -> e.en_grows <> None && e.en_span.file <> !match_file | None -> false)

(* The first enum inside [t] that [may_gain]. *)
let gains_inside ctx t =
  let seen = Hashtbl.create 8 in
  let rec go t =
    match repr t with
    | TNamed (n, _) when may_gain ctx n -> Some n
    | TNamed (n, args) when not (Hashtbl.mem seen n) ->
      if not (is_tuple_name n) then Hashtbl.replace seen n ();
      let held =
        match (Hashtbl.find_opt ctx.sfields n, Hashtbl.find_opt ctx.variants n) with
        | Some fs, _ when not (is_tuple_name n) -> List.map snd fs
        | _, Some vs -> List.concat_map snd vs
        | _ -> []
      in
      List.find_map go (args @ held)
    | TList a -> go a
    | _ -> None
  in
  go t

(* The `pub` functions that make each struct, in the order their module
   declares them: a type with private fields is built by calling one. *)
let makers : (string, string list) Hashtbl.t = Hashtbl.create 16

let list_names l =
  match List.rev (List.map (fun n -> "`" ^ n ^ "`") l) with
  | [] -> ""
  | [ a ] -> a
  | last :: rest -> String.concat ", " (List.rev rest) ^ " and " ^ last

(* Whether a literal of struct [n] at [sp] may be written there; an error
   when its private fields, or the ones it may gain, rule it out. *)
let buildable ctx n written (sp : Span.t) =
  let s = Hashtbl.find ctx.structs n in
  if not (from_outside s sp.file) then true
  else
    let made = Option.value ~default:(if Deriving.has "default" s.st_derive then [ "default()" ] else []) (Hashtbl.find_opt makers n) in
    match List.filter (fun (f, _, _) -> not (shows s sp.file f)) s.st_fields with
    | _ :: _ as hidden ->
      let names = List.map (fun (f, _, _) -> f) hidden in
      let made = List.filteri (fun i _ -> i < 3) made in
      err ctx "E0402" sp
        (match names with
         | [ f ] -> sprintf "`%s` cannot be built here: its field `%s` is private" n f
         | _ -> sprintf "`%s` cannot be built here: its fields %s are private" n (list_names names))
        ~notes:(match made with [] -> [] | [ _ ] -> [ list_names made ^ " makes one" ] | _ -> [ list_names made ^ " make one" ]);
      false
    | [] when s.st_grows <> None ->
      let v = String.lowercase_ascii (String.sub (short n) 0 1) in
      let copy = match written with (f, _, _) :: _ -> sprintf "change a copy: `{ %s with %s: ... }`" v f | [] -> "change a copy of one" in
      err ctx "E0406" sp (sprintf "`%s` may gain fields, so another module cannot build it with a literal" n)
        ~notes:
          [ (match made with
             | m :: _ -> sprintf "call a function that makes one, such as `%s`, or %s" m copy
             | [] -> sprintf "call a function that makes one, or %s" copy) ];
      false
    | [] -> true

(* The source text of an insertion before the `}` that ends at [sp]: `..`
   after the last of [items], which end at [hi] (none: [hi] is the `{`'s end). *)
let end_with_rest (sp : Span.t) ~empty hi =
  let src = Option.value ~default:"" (Source.text sp.file) in
  let close = { sp with lo = sp.hi - 1; hi = sp.hi - 1 } in
  let between = if hi <= close.lo && close.lo <= String.length src then String.sub src hi (close.lo - hi) else "" in
  if empty then { Diag.at = close; replacement = " .. " }
  else if String.contains between ',' then { Diag.at = close; replacement = ".. " }
  else { Diag.at = { sp with lo = hi; hi }; replacement = ", .." }

(* Foreign functions can only be called directly, not used as values. *)
let foreign_fns : (string, unit) Hashtbl.t = Hashtbl.create 8

(* The names of the parameters a call of a foreign function with a `mut`
   parameter passes, for its messages (it takes them by position). *)
let foreign_names : (string, string list) Hashtbl.t = Hashtbl.create 8

(* Parameter names, for calls with named arguments: declared functions and
   methods (keyed like [ctx.fns], `self` included) and interface methods
   (keyed `Interface::method`, without `self`). *)
let param_names : (string, string list) Hashtbl.t = Hashtbl.create 64

(* The default values of a function's parameters, keyed like [param_names]
   and in the same order: `None` for a parameter that must be passed. A call
   that leaves an argument out gets the default itself, checked once where
   the function is declared. *)
let param_defaults : (string, expr option list) Hashtbl.t = Hashtbl.create 64

(* Which parameters are `mut`, keyed like [param_names] and in the same
   order: only for the functions and methods with at least one. *)
let param_muts : (string, bool list) Hashtbl.t = Hashtbl.create 16

(* A method [key] whose receiver is `mut self`. *)
let mut_self key = match Hashtbl.find_opt param_muts key with Some (true :: _) -> true | _ -> false

(* The type [t] of function [key] with `TMut` on its `mut` parameters. *)
let with_muts key t =
  match (repr t, Hashtbl.find_opt param_muts key) with
  | TFn (ps, r), Some ms when List.length ms = List.length ps -> TFn (List.map2 (fun p m -> if m then TMut p else p) ps ms, r)
  | _ -> t

(* The text at [sp]. *)
let source_of (sp : Span.t) =
  match Source.text sp.file with
  | Some src when sp.hi <= String.length src -> String.sub src sp.lo (sp.hi - sp.lo)
  | _ -> ""

(* The integer in `@field(n)`, whose span is [asp]: where a number out of
   range is reported. *)
let field_literal (asp : Span.t) =
  let s = source_of asp in
  match String.index_opt s '(' with
  | None -> asp
  | Some i ->
    let n = String.length s in
    let lo = ref (i + 1) in
    while !lo < n && (s.[!lo] = ' ' || s.[!lo] = '\t' || s.[!lo] = '\n' || s.[!lo] = '\r') do incr lo done;
    let hi = ref !lo in
    while !hi < n && (match s.[!hi] with 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' | '_' -> true | _ -> false) do incr hi done;
    { asp with lo = asp.lo + !lo; hi = asp.lo + !hi }

(* The numbers `@field(n)` gives ([nums], each with the attribute's span),
   or for an enum its variants' numbers, [index] standing for a variant
   without `@field`: each in range, a field's 1 to 536870911 and not 19000
   to 19999, which protobuf keeps for itself, a variant's 0 to 2147483647;
   and no two the same, E0124 at the second. *)
let check_field_numbers ctx ~variant ?(oneof = false) names (nums : (string * (int * Span.t)) list) index =
  List.iter
    (fun (_, (n, asp)) ->
      let ok = if variant && not oneof then n >= 0 && n <= 2147483647 else n >= 1 && n <= 536870911 && not (n >= 19000 && n <= 19999) in
      if not ok then
        err ctx "E0128" (field_literal asp)
          (if variant && not oneof then "a variant's number is 0 to 2147483647"
           else "a field number is 1 to 536870911, and not 19000 to 19999, which protobuf keeps for itself"))
    nums;
  if nums <> [] then begin
    let what, note =
      if oneof then ("variants", "each variant of a oneof is a field, read and written by its number")
      else if variant then ("variants", "protobuf reads each variant by its number, and a variant without `@field` has its index")
      else ("fields", "protobuf reads and writes each field by its number, so the numbers must differ")
    in
    let seen = Hashtbl.create 8 in
    List.iteri
      (fun i (x, xsp) ->
        let numbered = match List.assoc_opt x nums with Some n -> Some n | None -> index i xsp in
        match numbered with
        | None -> ()
        | Some (n, sp) -> (
          match Hashtbl.find_opt seen n with
          | Some y -> err ctx "E0124" sp ~notes:[ note ] (sprintf "%s `%s` and `%s` both have the number %d" what y x n)
          | None -> Hashtbl.replace seen n x))
      names
  end

(* The fix that takes the `mut` off argument [a], `mut x`. *)
let remove_mut (a : expr) (x : expr) =
  { Diag.fmsg = "remove `mut`"; edits = [ { Diag.at = { a.espan with hi = x.espan.lo }; replacement = "" } ] }

let is_named (a : expr) = match a.edesc with ENamed _ -> true | _ -> false

let unlabel (a : expr) = match a.edesc with ENamed (_, _, v) -> v | _ -> a

let arg_counter = ref 0
let calling = ref false

(* The methods defined on user type [n], by name. *)
let user_methods ctx n =
  let pre = n ^ "::" in
  Hashtbl.fold
    (fun k _ acc ->
      if String.starts_with ~prefix:pre k then String.sub k (String.length pre) (String.length k - String.length pre) :: acc else acc)
    ctx.fns []
  |> List.sort compare

let instantiate s =
  let env = List.map (fun g -> (g, fresh ())) s.gen in
  (env, TFn (List.map (subst env) s.ps, subst env s.ret))

(* The enums a bare variant name can mean in [file]: the file's own enums
   shadow the prelude's, which shadow other modules'. More than one at the
   nearest level is ambiguous. *)
let variant_scope ctx v file =
  let ens = Option.value ~default:[] (Hashtbl.find_opt ctx.owners v) in
  let from fl = List.filter (fun en -> (Hashtbl.find ctx.enums en).en_span.file = fl) ens in
  match from file with
  | [] -> ( match from Prelude.file with [] -> ens | p -> p)
  | own -> own

let ctor_ty ctx en v sp =
  let e = Hashtbl.find ctx.enums en in
  let targs = List.map (fun _ -> fresh ()) e.en_gen in
  add_type_bounds en targs sp;
  let env = List.combine e.en_gen targs in
  let payload = List.assoc v (Hashtbl.find ctx.variants en) in
  let result = TNamed (en, targs) in
  match payload with [] -> result | ps -> TFn (List.map (subst env) ps, result)

let struct_fields ctx n args =
  let s = Hashtbl.find ctx.structs n in
  let env = List.combine s.st_gen args in
  List.map (fun (f, t) -> (f, subst env t)) (Hashtbl.find ctx.sfields n)

(* ---------- builtin methods ---------- *)

(* The name a built-in type's methods are keyed by (`Str::shout`), if a
   program can add methods to it. *)
let builtin_tname t =
  match repr t with
  | TInt -> Some "Int"
  | TFloat -> Some "Float"
  | TFloat32 -> Some "Float32"
  | TBool -> Some "Bool"
  | TStr -> Some "Str"
  | TBytes -> Some "Bytes"
  | TFixed _ as t -> Some (show t)
  | TList _ -> Some "List"
  | TMap _ -> Some "Map"
  | TNamed (("Option" | "Result" | "IoError") as n, _) -> Some n
  | TDyn ("Iter", _) -> Some "Iter"
  | _ -> None

(* The fixed-size integers Bytes reads and writes at an offset, by method
   name (`u32_be`, and `put_u32_be` to write), with their types; 64-bit
   signed is Int. *)
let bytes_fixed =
  List.concat_map
    (fun (s, bits) ->
      let t = if s && bits = 64 then TInt else TFixed (s, bits) in
      let n = sprintf "%s%d" (if s then "i" else "u") bits in
      if bits = 8 then [ (n, t) ] else [ (n ^ "_be", t); (n ^ "_le", t) ])
    [ (false, 8); (true, 8); (false, 16); (true, 16); (false, 32); (true, 32); (false, 64); (true, 64) ]

(* The methods of Bytes that change it in place, as `push` changes a list. *)
let bytes_mutators = [ "push"; "push_all"; "truncate"; "clear"; "reserve"; "put_simd" ] @ List.map (fun (n, _) -> "put_" ^ n) bytes_fixed

(* Whether built-in method [m] of a value of type [t] changes its receiver. *)
let mutator m t =
  match (m, t) with
  | ("push" | "truncate" | "put_simd"), TList _ | "remove", TMap _ -> true
  | m, TBytes -> List.mem m bytes_mutators
  | _ -> false

(* The conversions of a `Simd`'s number lanes, by method name. *)
let simd_conversions =
  [ ("to_int", TInt); ("to_int8", TFixed (true, 8)); ("to_int16", TFixed (true, 16)); ("to_int32", TFixed (true, 32));
    ("to_uint8", TFixed (false, 8)); ("to_uint16", TFixed (false, 16)); ("to_uint32", TFixed (false, 32)); ("to_uint64", TFixed (false, 64));
    ("to_float", TFloat); ("to_float32", TFloat32) ]

(* `v.shuffle(idx)`: lane i is v's lane idx[i], so the result has as many
   lanes as idx has items; `a.shuffle_with(b, idx)` picks from a's lanes
   then b's. The call checks the result's lanes. *)
let simd_shuffles t lane =
  [ ("shuffle", fun () -> let k = fresh () in ([ TArray (TInt, k) ], TSimd (lane, k)));
    ("shuffle_with", fun () -> let k = fresh () in ([ t; TArray (TInt, k) ], TSimd (lane, k))) ]

let build_methods (t : ty) : (string * (unit -> ty list * ty)) list =
  let m name ps r = (name, fun () -> (ps, r)) in
  (* `fs.revocable()`: the same authority, and a switch that withdraws it *)
  let revocable c = m "revocable" [] (TNamed (Ast.tuple_name 2, [ TCap c; TCap Revoker ])) in
  match t with
  | TStr ->
    [ m "len" [] TInt; m "is_empty" [] TBool; m "lines" [] (TList TStr);
      m "split" [ TStr ] (TList TStr); m "trim" [] TStr; m "contains" [ TStr ] TBool;
      m "starts_with" [ TStr ] TBool; m "ends_with" [ TStr ] TBool; m "to_upper" [] TStr;
      m "to_lower" [] TStr; m "replace" [ TStr; TStr ] TStr; m "parse_int" [] (opt TInt);
      m "parse_float" [] (opt TFloat); m "slice" [ TInt; TInt ] TStr; m "index_of" [ TStr ] (opt TInt);
      m "last_index_of" [ TStr ] (opt TInt);
      m "bytes" [] (TList TInt); m "chars" [] (TList TStr); m "to_bytes" [] TBytes; m "message" [] TStr ]
  | TBytes ->
    [ m "len" [] TInt; m "is_empty" [] TBool; m "get" [ TInt ] (opt TInt); m "slice" [ TInt; TInt ] TBytes;
      m "to_list" [] (TList TInt); m "to_str" [] TStr;
      (* these change the receiver (bytes_mutators) *)
      m "push" [ TInt ] TUnit; m "push_all" [ TBytes ] TUnit; m "truncate" [ TInt ] TUnit; m "clear" [] TUnit;
      m "reserve" [ TInt ] TUnit ]
    @ List.concat_map (fun (n, t) -> [ m n [ TInt ] t; m ("put_" ^ n) [ TInt; t ] TUnit ]) bytes_fixed
    (* `b.put_simd(at, v)`: the call checks that v is a `Simd` *)
    @ [ ("put_simd", fun () -> let u = fresh () in ([ TInt; u ], TUnit)) ]
  | TInt ->
    [ m "to_str" [] TStr; m "to_float" [] TFloat; m "to_float32" [] TFloat32; m "abs" [] TInt; m "to_char" [] TStr; m "min" [ TInt ] TInt;
      m "max" [ TInt ] TInt; m "shift_right_unsigned" [ TInt ] TInt;
      (* to a fixed-size type, keeping the low bits: wraps *)
      m "to_int8" [] (TFixed (true, 8)); m "to_int16" [] (TFixed (true, 16)); m "to_int32" [] (TFixed (true, 32));
      m "to_uint8" [] (TFixed (false, 8)); m "to_uint16" [] (TFixed (false, 16)); m "to_uint32" [] (TFixed (false, 32));
      m "to_uint64" [] (TFixed (false, 64)) ]
  | TFixed (s, _) ->
    [ m "to_int" [] TInt; m "to_str" [] TStr; m "to_float" [] TFloat; m "to_float32" [] TFloat32; m "min" [ t ] t; m "max" [ t ] t;
      m "to_int8" [] (TFixed (true, 8)); m "to_int16" [] (TFixed (true, 16)); m "to_int32" [] (TFixed (true, 32));
      m "to_uint8" [] (TFixed (false, 8)); m "to_uint16" [] (TFixed (false, 16)); m "to_uint32" [] (TFixed (false, 32));
      m "to_uint64" [] (TFixed (false, 64)); m "rotate_left" [ TInt ] t; m "rotate_right" [ TInt ] t ]
    @ if s then [ m "abs" [] t ] else []
  | TFloat -> [ m "to_str" [] TStr; m "to_int" [] TInt; m "abs" [] TFloat; m "sqrt" [] TFloat;
      m "to_fixed" [ TInt ] TStr; m "to_float32" [] TFloat32 ]
  | TFloat32 -> [ m "to_str" [] TStr; m "to_int" [] TInt; m "to_float" [] TFloat; m "abs" [] TFloat32; m "sqrt" [] TFloat32 ]
  | TBool -> [ m "to_str" [] TStr ]
  (* the types of a type with parameters are built only for the method asked for *)
  | TList a ->
    [ ("len", fun () -> ([], TInt)); ("is_empty", fun () -> ([], TBool)); ("get", fun () -> ([ TInt ], opt a)); ("first", fun () -> ([], opt a));
      ("last", fun () -> ([], opt a)); ("push", fun () -> ([ a ], TUnit)); ("truncate", fun () -> ([ TInt ], TUnit));
      (* `xs.put_simd(at, v)`: v is a `Simd` of the list's items *)
      ("put_simd", fun () -> ([ TInt; TSimd (a, fresh ()) ], TUnit)); ("contains", fun () -> ([ a ], TBool));
      ("reverse", fun () -> ([], TList a)); ("sort", fun () -> ([], TList a)); ("take", fun () -> ([ TInt ], TList a));
      ("skip", fun () -> ([ TInt ], TList a)); ("filter", fun () -> ([ TFn ([ a ], TBool) ], TList a));
      ("map", fun () -> let u = fresh () in ([ TFn ([ a ], u) ], TList u));
      ("fold", fun () -> let u = fresh () in ([ u; TFn ([ u; a ], u) ], u));
      ("join", fun () -> ([ TStr ], TStr)); ("sum", fun () -> ([], TInt)) ]
  | TMap (k, v) ->
    [ ("len", fun () -> ([], TInt)); ("is_empty", fun () -> ([], TBool)); ("get", fun () -> ([ k ], opt v)); ("contains", fun () -> ([ k ], TBool));
      ("remove", fun () -> ([ k ], TUnit)); ("keys", fun () -> ([], TList k)); ("values", fun () -> ([], TList v));
      ("entries", fun () -> ([], TList (TNamed (Ast.tuple_name 2, [ k; v ])))) ]
  | TArray (a, _) ->
    [ ("len", fun () -> ([], TInt)); ("get", fun () -> ([ TInt ], opt a)); ("to_list", fun () -> ([], TList a)); ("contains", fun () -> ([ a ], TBool)) ]
  | TSimd (TBool, n) ->
    let mask = TSimd (TBool, n) in
    [ m "len" [] TInt; m "to_array" [] (TArray (TBool, n)); m "any" [] TBool; m "all" [] TBool; m "count" [] TInt;
      m "not" [] mask; m "eq" [ mask ] mask; m "ne" [ mask ] mask;
      (* `mask.choose(a, b)`: a's lane where the mask is true, else b's;
         the call checks that a and b have the mask's lanes *)
      ("choose", fun () -> let u = fresh () in ([ u; u ], u)) ]
    @ simd_shuffles t TBool
  | TSimd (a, n) ->
    let mask = TSimd (TBool, n) in
    [ m "len" [] TInt; m "to_array" [] (TArray (a, n));
      m "eq" [ t ] mask; m "ne" [ t ] mask; m "lt" [ t ] mask; m "le" [ t ] mask; m "gt" [ t ] mask; m "ge" [ t ] mask;
      m "min" [ t ] t; m "max" [ t ] t; m "sum" [] a; m "min_lane" [] a; m "max_lane" [] a ]
    @ (match a with TFloat | TFloat32 -> [ m "sqrt" [] t ] | _ -> [])
    @ simd_shuffles t a
    (* lane by lane, each lane what the scalar conversion gives it *)
    @ List.filter_map (fun (name, u) -> if u = a then None else Some (m name [] (TSimd (u, n)))) simd_conversions
  | TNamed ("Option", [ a ]) ->
    [ ("is_some", fun () -> ([], TBool)); ("is_none", fun () -> ([], TBool));
      ("map", fun () -> let u = fresh () in ([ TFn ([ a ], u) ], opt u)) ]
  | TNamed ("IoError", []) -> [ m "message" [] TStr ]
  | TNamed ("Result", [ a; e ]) ->
    [ m "is_ok" [] TBool; m "is_err" [] TBool;
      ("map_error", fun () -> let u = fresh () in ([ TFn ([ e ], u) ], res a u)) ]
  | TCap Net -> [ m "get" [ TStr ] (res (TNamed ("HttpResponse", [])) io_err); m "only" [ TStr ] (TCap Net); m "connect" [ TStr ] (res (TCap Conn) io_err); m "connect_tls" [ TStr ] (res (TCap Conn) io_err); m "trusting" [ TStr ] (res (TCap Net) io_err); m "presenting" [ TStr; TStr ] (res (TCap Net) io_err); m "offering" [ TList TStr ] (res (TCap Net) io_err); m "udp" [ TStr ] (res (TCap UdpConn) io_err); revocable Net ]
  | TCap Listen -> [ m "on" [ TStr ] (res (TCap Listener) io_err); m "on_tls" [ TStr; TStr; TStr ] (res (TCap Listener) io_err); m "offering" [ TList TStr ] (res (TCap Listen) io_err); m "udp" [ TStr ] (res (TCap UdpListener) io_err); revocable Listen ]
  | TCap Listener -> [ m "accept" [] (res (TCap Conn) io_err); m "port" [] TInt; m "close" [] TUnit ]
  | TCap Conn ->
    [ m "read" [] (res TStr io_err); m "write" [ TStr ] (res TUnit io_err);
      m "read_within" [ TCap Clock; TInt ] (res TStr io_err); m "write_within" [ TCap Clock; TInt; TStr ] (res TUnit io_err);
      m "start_tls" [ TStr ] (res TUnit io_err); m "protocol" [] TStr;
      m "close" [] TUnit ]
  | TCap UdpConn ->
    [ m "send" [ TBytes ] (res TUnit io_err); m "recv" [] (res TBytes io_err);
      m "recv_within" [ TCap Clock; TInt ] (res TBytes io_err); m "close" [] TUnit ]
  | TCap UdpListener ->
    (* a datagram and its sender, whom it can be answered through *)
    let from = TNamed (Ast.tuple_name 2, [ TBytes; TCap UdpPeer ]) in
    [ m "recv" [] (res from io_err); m "recv_within" [ TCap Clock; TInt ] (res from io_err);
      m "port" [] TInt; m "close" [] TUnit ]
  | TCap UdpPeer -> [ m "send" [ TBytes ] (res TUnit io_err); m "address" [] TStr ]
  | TCap Fs ->
    [ m "read" [ TStr ] (res TStr io_err); m "read_at" [ TStr; TInt; TInt ] (res TBytes io_err); m "write" [ TStr; TStr ] (res TUnit io_err);
      m "append" [ TStr; TStr ] (res TUnit io_err); m "list" [ TStr ] (res (TList TStr) io_err);
      m "remove" [ TStr ] (res TUnit io_err); m "make_dir" [ TStr ] (res TUnit io_err);
      m "is_dir" [ TStr ] TBool; m "full_path" [ TStr ] (res TStr io_err); m "is_read_only" [] TBool;
      m "exists" [ TStr ] TBool; m "under" [ TStr ] (TCap Fs); m "read_only" [] (TCap Fs);
      m "rename" [ TStr; TStr ] (res TUnit io_err); m "info" [ TStr ] (res (TNamed ("FileInfo", [])) io_err);
      m "copy" [ TStr; TStr ] (res TUnit io_err); m "touch" [ TStr ] (res TUnit io_err);
      m "set_executable" [ TStr; TBool ] (res TUnit io_err); m "read_link" [ TStr ] (res TStr io_err); revocable Fs ]
  | TCap (Stdout | Stderr) -> [ m "print" [ TStr ] TUnit; m "write" [ TStr ] TUnit ]
  | TCap Clock -> [ m "now_ms" [] TInt; m "now_ns" [] TInt; m "sleep" [ TInt ] TUnit; m "zone_name" [] TStr; m "zone_data" [ TStr ] (res TBytes io_err) ]
  | TCap Rand -> [ m "int" [ TInt; TInt ] TInt; m "float" [] TFloat; m "bytes" [ TInt ] TBytes ]
  | TCap Stdin -> [ m "read_line" [] (opt TStr); m "read_all" [] TStr; m "read" [ TInt ] TBytes; m "ready" [] TBool ]
  | TCap Env -> [ m "get" [ TStr ] (opt TStr); revocable Env ]
  | TCap Exec ->
    [ m "run" [ TStr; TList TStr ] (res (TNamed ("ProcessOutput", [])) io_err); m "replace" [ TStr; TList TStr ] (res TUnit io_err);
      m "only" [ TStr ] (TCap Exec);
      m "only_args" [ TStr; TList TStr ] (TCap Exec); revocable Exec ]
  | TCap Foreign ->
    [ m "only" [ TStr ] (TCap Foreign); m "allows" [ TStr ] TBool; m "copy" [ TNamed ("Handle", []); TInt ] TBytes; revocable Foreign ]
  | TCap Revoker -> [ m "revoke" [] TUnit; m "is_revoked" [] TBool ]
  | TCap Signals -> [ m "stop_requested" [] (TChan TUnit); m "on" [ TStr ] (TChan TUnit) ]
  | TCap Root -> [ m "args" [] (TList TStr) ]
  | TChan a -> [ ("send", fun () -> ([ a ], TUnit)); ("recv", fun () -> ([], opt a)); ("close", fun () -> ([], TUnit)) ]
  | TAtomic -> [ m "get" [] TInt; m "set" [ TInt ] TUnit; m "add" [ TInt ] TInt; m "swap" [ TInt ] TInt; m "compare_and_set" [ TInt; TInt ] TBool ]
  | TShared a -> [ ("get", fun () -> ([], a)); ("set", fun () -> ([ a ], TUnit)); ("update", fun () -> ([ TFn ([ a ], a) ], a)) ]
  | _ -> []

(* The methods of a built-in type, by name. Checking asks for them at every
   method call, so the lists of the types without parameters are built once. *)
let str_methods = build_methods TStr
let bytes_methods = build_methods TBytes
let int_methods = build_methods TInt
let float_methods = build_methods TFloat
let bool_methods = build_methods TBool

let rec methods (t : ty) =
  match t with
  | TRefined (_, b) -> methods b (* a refined value has its base's methods *)
  | TStr -> str_methods
  | TBytes -> bytes_methods
  | TInt -> int_methods
  | TFloat -> float_methods
  | TBool -> bool_methods
  | _ -> build_methods t

(* Types with an order, for `<` and `sort()`: numbers, strings (bytes),
   Bool (false first), (), and lists, arrays, tuples, structs and enums of
   ordered types, compared item by item (enum variants in declaration order).
   Returns the first type in the way, if any. *)
let unordered ctx t : ty option =
  let seen = Hashtbl.create 8 in
  let rec go t =
    match repr t with
    | TInt | TFloat | TFloat32 | TStr | TBytes | TBool | TUnit | TFixed _ | TVar _ | TErr -> None
    | TParam g when bounded g "Ordered" -> None
    | TList a | TArray (a, _) -> go a
    | TNamed (n, args) as nt -> (
      let key = show nt in
      if Hashtbl.mem seen key then None
      else begin
        Hashtbl.replace seen key ();
        match Hashtbl.find_opt ctx.structs n with
        | Some s ->
          let env = List.combine s.st_gen args in
          List.find_map (fun (_, ft) -> go (subst env ft)) (Option.value ~default:[] (Hashtbl.find_opt ctx.sfields n))
        | None -> (
          match Hashtbl.find_opt ctx.enums n with
          | Some e ->
            let env = List.combine e.en_gen args in
            List.find_map (fun (_, ps) -> List.find_map (fun p -> go (subst env p)) ps) (Option.value ~default:[] (Hashtbl.find_opt ctx.variants n))
          | None -> Some nt)
      end)
    | t -> Some t
  in
  go t

(* E0312: inside a closure literal given to `Shared.update`, which runs
   holding the value's lock (natively a task must never wait holding it).
   [no_wait] counts the enclosing such closures. What else waits (a call of
   a function that waits) is a panic when it happens: "update must not wait". *)
let no_wait = ref 0

let waits rt name =
  match (rt, name) with
  | TChan _, ("send" | "recv") -> Some "can wait"
  | TShared _, _ -> Some "takes a lock another task can hold"
  | TCap Clock, "sleep" | TCap Stdin, _ | TCap Listener, "accept" | TCap Conn, ("read" | "write" | "read_within" | "write_within" | "start_tls") | TCap Exec, "run" -> Some "can wait"
  | TCap (UdpConn | UdpListener | UdpPeer), ("send" | "recv" | "recv_within") -> Some "can wait"
  | TCap Net, ("get" | "connect" | "connect_tls" | "udp") -> Some "can wait"
  | _ -> None

let update_waits ctx sp what =
  err ctx "E0312" sp (sprintf "the function given to `update` must not wait: %s" what)
    ~notes:[ "`update` holds the Shared value's lock while its function runs; wait before or after it, and only compute the new value inside" ]

let root_fields = [ ("net", TCap Net); ("fs", TCap Fs); ("stdout", TCap Stdout); ("stderr", TCap Stderr); ("clock", TCap Clock); ("listen", TCap Listen);
    ("rand", TCap Rand); ("stdin", TCap Stdin); ("env", TCap Env); ("exec", TCap Exec);
    ("foreign", TCap Foreign); ("signals", TCap Signals) ]

(* ---------- expressions ---------- *)

(* ---------- struct embedding (see embed.ml) ---------- *)

(* A method struct [t] declares itself, not one forwarded from an embedded struct. *)
let own_method ctx t name = Hashtbl.mem ctx.fns (t ^ "::" ^ name) && not (Embed.is_forwarder (t ^ "::" ^ name))

(* Where member [name] of struct [n] lives. A field access (`x.name`) looks
   for fields and methods; a call (`x.name()`) for methods only. *)
let lookup_member ctx ~through ~shown ~fields n name =
  Embed.lookup ~through ~structs:(Hashtbl.find_opt ctx.structs)
    ~has:(fun t -> (fields && List.mem_assoc name (shown t (Option.value ~default:[] (Hashtbl.find_opt ctx.sfields t)))) || own_method ctx t name)
    n

(* The same, for the code of [file]: a field private to another module is
   passed over, as if it were not there. *)
let promote ctx ~file ~fields n name =
  lookup_member ctx ~fields n name ~through:(fun s f -> shows s file f) ~shown:(fun t fs -> shown_fields ctx t file fs)

let ambiguity n name paths =
  sprintf "`%s` is ambiguous in `%s`: it is reached through %s, at the same depth" name n
    (String.concat " and " (List.map (fun p -> "`" ^ String.concat "." (p @ [ name ]) ^ "`") paths))

(* What [promote] passed over: the private field that [name] is, or is
   reached through, with the struct that declares it. *)
let hidden ctx ~file ~fields n name =
  (* [name] in struct [n]: a method, when looking at fields too, is no
     private field *)
  let at n = if fields && not (List.mem_assoc name (Option.value ~default:[] (Hashtbl.find_opt ctx.sfields n))) then None else Some (n, name) in
  match lookup_member ctx ~fields n name ~through:(fun _ _ -> true) ~shown:(fun _ fs -> fs) with
  | Embed.Own -> at n
  | Embed.Path (path, _) | Embed.Ambiguous (path :: _) ->
    let rec go n = function
      | [] -> at n
      | f :: rest -> (
        match Hashtbl.find_opt ctx.structs n with
        | Some s when shows s file f -> (match Embed.embed_type s f with Some (t, _) -> go t rest | None -> None)
        | _ -> Some (n, f))
    in
    go n path
  | _ -> None

(* Why the code of [file] cannot use the method [m] that struct [n], of type
   [t], gets from an embedded one: a private field is on the way, or it would
   find another than [n]'s own module does. None when it can, or when [n]
   has no such method at all. *)
let out_of_reach ctx ~file t n m =
  match Hashtbl.find_opt ctx.structs n with
  | Some s when not (own_method ctx n m) -> (
    let view = promote ctx ~file ~fields:false n m in
    if view <> Embed.Missing && view = promote ctx ~file:s.st_span.file ~fields:false n m then None
    else
      match view with
      | Embed.Ambiguous ps -> Some (ambiguity n m ps)
      | _ ->
        Option.map
          (fun (s, f) -> sprintf "`%s` has no method `%s` here: it is reached through field `%s` of `%s`, which is private" (show t) m f s)
          (hidden ctx ~file ~fields:false n m))
  | _ -> None

let hidden_use ctx n name ~fields (sp : Span.t) =
  match hidden ctx ~file:sp.file ~fields n name with
  | Some (s, f) -> private_field ?via:(if f = name then None else Some name) ctx s f sp; true
  | None -> false

(* [recv] (of type [rt], already checked) followed by the embedded fields of
   [path]: the explicit form of a promoted access, `admin.User`. The added
   field names get an empty span, so tools see only what was written. *)
let embed_path ctx (recv : expr) rt path =
  List.fold_left
    (fun ((x : expr), t) fld ->
      let ft =
        match repr t with
        | TNamed (n, args) when Hashtbl.mem ctx.sfields n -> Option.value ~default:TErr (List.assoc_opt fld (struct_fields ctx n args))
        | _ -> TErr
      in
      ({ edesc = EField (x, fld, { x.espan with lo = x.espan.hi }); espan = x.espan; ety = ft; einst = []; ecallee = None }, ft))
    (recv, rt) path

let ambiguous ctx sp n name paths =
  err ctx "E0120" sp (ambiguity n name paths)
    ~notes:[ sprintf "name the embedded struct you mean: %s" (String.concat " or " (List.map (fun p -> "`." ^ String.concat "." (p @ [ name ]) ^ "`") paths)) ]

(* Does [t] have every method of bound [b], with the same types? Unifying
   the method types infers the bound's arguments where they are unknown. *)
let satisfies ctx ~file t ((i, args) as b : bound) : string option =
  let ms = iface_methods b in
  let t = repr t in
  let name = show_bound b in
  let same_args a = List.length a = List.length args && (try List.iter2 unify args a; true with Mismatch -> false) in
  let check (m, (ps, r)) =
    let want = TFn (ps, r) in
    let trial got = try unify want got; None with Mismatch -> Some (sprintf "its `%s` has type `%s`, but `%s` needs `%s`" m (show got) name (show want)) in
    (* the receiver's `mut` must match too, and is checked first *)
    let wants_mut = iface_takes_mut_self i m in
    let receiver got_mut got =
      if got_mut = wants_mut then trial got
      else if got_mut then Some (sprintf "its `%s` takes `mut self`, but `%s` declares `self`" m name)
      else Some (sprintf "its `%s` takes `self`, but `%s` declares `mut self`" m name)
    in
    match t with
    | TVar _ | TErr -> None
    | TDyn (j, ja) -> (
      match List.assoc_opt m (iface_methods (j, ja)) with
      | Some (ps', r') -> receiver (iface_takes_mut_self j m) (TFn (ps', r'))
      | None -> Some (sprintf "`%s` has no method `%s`" (show t) m))
    | TParam g -> (
      match List.find_map (fun ((j, _) as b') -> Option.map (fun x -> (j, x)) (List.assoc_opt m (iface_methods b'))) (bounds_of g) with
      | Some (j, (ps', r')) -> receiver (iface_takes_mut_self j m) (TFn (ps', r'))
      | None -> Some (sprintf "type parameter `%s` is not bounded by `%s`; add it: `[%s: %s]`" g name g name))
    | TNamed (n, _) when out_of_reach ctx ~file t n m <> None -> out_of_reach ctx ~file t n m
    | TNamed (n, _) when Hashtbl.mem ctx.fns (n ^ "::" ^ m) -> (
      let key = n ^ "::" ^ m in
      let _, ft = instantiate (Hashtbl.find ctx.fns key) in
      match ft with
      | TFn (p0 :: rest, r') ->
        (* its `mut` parameters other than `self` are part of its type *)
        let rest = match Hashtbl.find_opt param_muts key with Some (_ :: ms) when List.length ms = List.length rest -> List.map2 (fun p mt -> if mt then TMut p else p) rest ms | _ -> rest in
        (try unify p0 t with Mismatch -> ());
        receiver (mut_self key) (TFn (rest, r'))
      | _ -> Some (sprintf "its `%s` is not a method" m))
    | TNamed (n, _) when (match promote ctx ~file ~fields:false n m with Embed.Ambiguous _ -> true | _ -> false) -> (
      match promote ctx ~file ~fields:false n m with Embed.Ambiguous ps -> Some (ambiguity n m ps) | _ -> None)
    | _ -> (
      match List.assoc_opt m (methods t) with
      | Some mk -> let ps', r' = mk () in receiver false (TFn (ps', r'))
      | None -> Some (sprintf "`%s` has no method `%s`" (show t) m))
  in
  (* `cause` is optional in `Error`: a type without one has no cause *)
  let check (m, sg) =
    let own = match t with TNamed (n, _) -> Hashtbl.mem ctx.fns (n ^ "::" ^ m) || List.mem_assoc m (methods t) | TParam _ | TDyn _ -> true | _ -> List.mem_assoc m (methods t) in
    if i = "Error" && m = "cause" && not own then None
    else if (not own) && Hashtbl.mem ctx.fns (default_of i m) then None (* the default stands in *)
    else check (m, sg)
  in
  match t with
  | TDyn (j, ja) when j = i && same_args ja -> None
  | TParam g when List.exists (fun (j, ja) -> j = i && same_args ja) (bounds_of g) -> None
  | _ -> List.find_map check ms

(* Infer the arguments of the generic-interface bounds of the calls made so
   far whose type is now known, so `first(xs)` has its result type at once. *)
let infer_pending ctx =
  if !to_infer <> [] then
    to_infer := List.filter (fun (t, b) -> match repr t with TVar _ -> true | _ -> ignore (satisfies ctx ~file:"" t b); false) !to_infer


(* The functions `Type::name` and `module.Type::name` by their `Type::name`
   part, so finding a method a file added to a built-in type is a lookup, not
   a scan of every function (which made checking quadratic). Rebuilt when the
   set of functions has changed. *)
let methods_index : (string, string) Hashtbl.t = Hashtbl.create 64
let methods_index_of = ref None (* the table indexed, and its size then *)

let methods_named ctx suffix =
  let fresh = match !methods_index_of with Some (t, n) -> t == ctx.fns && n = Hashtbl.length ctx.fns | None -> false in
  if not fresh then begin
    Hashtbl.reset methods_index;
    Hashtbl.iter
      (fun k _ ->
        match Interp_util.find_sub k "::" 0 with
        | Some i ->
          let ty = String.sub k 0 i in
          let base = match String.rindex_opt ty '.' with Some d -> String.sub ty (d + 1) (String.length ty - d - 1) | None -> ty in
          Hashtbl.add methods_index (base ^ String.sub k i (String.length k - i)) k
        | None -> ())
      ctx.fns;
    methods_index_of := Some (ctx.fns, Hashtbl.length ctx.fns)
  end;
  Hashtbl.find_all methods_index suffix

(* The path of a `mut` place: its root variable, then each field or tuple
   item by name; any index of a list, array or map is [PAny], since its
   value is not known when checking. *)
type pstep = PName of string | PAny

let rec place_path (e : expr) =
  match e.edesc with
  | EVar n -> Some (n, [])
  | EField (a, n, _) -> Option.map (fun (r, ss) -> (r, ss @ [ PName n ])) (place_path a)
  | EIndex (a, _) -> Option.map (fun (r, ss) -> (r, ss @ [ PAny ])) (place_path a)
  | EMut x -> place_path x
  | _ -> None

(* Two places overlap when they share a root and, walked together, never
   name two different fields before one of them ends. Roots are compared
   by name, so this is conservative under shadowing: a `mut` place on a
   name a nested block shadows can be refused although it is another
   variable. *)
let overlaps (ra, sa) (rb, sb) =
  let rec go = function
    | PName x :: xs, PName y :: ys -> x = y && go (xs, ys)
    | _ :: xs, _ :: ys -> go (xs, ys)
    | _ -> true
  in
  ra = rb && go (sa, sb)

(* The expressions directly inside [e]. *)
let rec expr_kids (e : expr) =
  match e.edesc with
  | EInt _ | EFloat _ | EBool _ | EUnit | EVar _ | EClosure _ -> []
  | EStr parts -> List.filter_map (function SPExpr x -> Some x | SPLit _ -> None) parts
  | EList es -> es
  | EBin (_, a, b) | EIndex (a, b) | EPipe (a, b) | ESafe (a, _, b, _) -> [ a; b ]
  | EUn (_, a) | EField (a, _, _) | EDyn (a, _) | ENamed (_, _, a) | EMut a -> [ a ]
  | ECall (c, args) -> c :: args
  | EMethod (r, _, _, args) -> r :: args
  | ETry (a, c) -> a :: Option.to_list c
  | EIf (c, b, els) -> (c :: block_kids b) @ Option.to_list els
  | EIfLet _ -> [] (* expanded when modules load *)
  | EMatch (x, arms) -> x :: List.concat_map (fun a -> Option.to_list a.aguard @ [ a.abody ]) arms
  | EBlock b -> block_kids b
  | EStruct (_, _, fs) -> List.map (fun (_, _, x) -> x) fs
  | EWith (b, fs) -> b :: List.map (fun (_, _, x) -> x) fs
  | EGroup (_, _, d, b) -> until_exprs d @ block_kids b
  | ESelect arms ->
    List.concat_map
      (fun a ->
        (match a.sop with
         | SelRecv (_, c) -> [ c ]
         | SelSend (c, x) | SelAfter (c, x) -> [ c; x ]
         | SelDefault -> [])
        @ Option.to_list a.sguard @ [ a.sbody ])
      arms

and block_kids (b : block) =
  List.concat_map
    (fun s ->
      match s.sdesc with
      | SLet (_, _, _, _, x) | SExpr x | SLetPat (_, x) | SYield x -> [ x ]
      | SAssign (a, x) -> [ a; x ]
      | SReturn x -> Option.to_list x
      | SWhile (c, b) | SFor (_, _, c, b) | SForPat (_, c, b) -> c :: block_kids b
      | SBreak | SContinue | SLetElse _ | SWhileLet _ | SLabelled _ | SBreakTo _ | SContinueTo _ -> []
      | SDefer b -> block_kids b)
    b.stmts
  @ Option.to_list b.tail

(* A place a call changes is (where it is written, its path, whether it is
   written `mut`): a `mut` argument or receiver is, the receiver of `push`
   or `remove` is not. Two such places clash when they overlap and at least
   one is written `mut`, so code without `mut` is never refused. *)
let clash (_, p, w) (_, q, v) = (w || v) && overlaps p q

let changes_receiver m (r : expr) = mutator m (repr r.ety)

(* The places call [e] changes itself, in written order. *)
let own_places (e : expr) =
  let at w (x : expr) = Option.map (fun p -> (x.espan, p, w)) (place_path x) in
  let muts xs = List.filter_map (fun (x : expr) -> match x.edesc with EMut _ -> at true x | _ -> None) xs in
  match e.edesc with
  | ECall (_, args) -> muts args
  | EMethod (r, m, _, args) when changes_receiver m r -> Option.to_list (at false r) @ muts args
  | EMethod (r, _, _, args) -> muts (r :: args)
  | _ -> []

(* What is inside the parts of a call: the indexes of a `mut` place, the
   whole of anything else. *)
let inside_parts xs = List.concat_map (fun (x : expr) -> match x.edesc with EMut p -> expr_kids p | _ -> [ x ]) xs

(* The places that calls inside [e] change, outside closures, leaving out
   those a call between [e] and them already refuses, [above] being the
   places those calls change themselves. *)
let rec changed_in above (e : expr) =
  match e.edesc with
  | EClosure _ -> []
  | ECall _ | EMethod _ ->
    let own = own_places e in
    List.filter (fun c -> not (List.exists (clash c) above)) own
    @ List.concat_map (changed_in (own @ above)) (inside_parts (expr_kids e))
  | _ -> List.concat_map (changed_in above) (expr_kids e)

(* What a `match` stands for. The loader writes conditions with a `let` and
   `let ... else` as `match`es (Modules.if_let); what it makes up has the
   span [Prelude.made]. *)
type match_form =
  | Written
  | Condition of bool (* `let P = e` in a condition; true: no `else`, so the value is `()` *)
  | Chain (* the `match` around several parts with an `else` *)
  | LetElse (* `let P = e else { ... }` *)
  | LetOnly (* `let P = e` *)

let made_enum () = { edesc = EVar "Option"; espan = Prelude.made; ety = TErr; einst = []; ecallee = None }

let match_form arms =
  let made (sp : Span.t) = sp = Prelude.made in
  match arms with
  | { apat = { pdesc = PVariant (_, _, [ { pdesc = PBind n; pspan } ]); _ }; _ } :: _ when made pspan && String.contains n '$' -> Chain
  | { abody = { edesc = EBlock { bspan; _ }; _ }; _ } :: rest when made bspan -> if rest = [] then LetOnly else LetElse
  | [ _; { apat = { pdesc = PWild; pspan }; abody; _ } ] when made pspan -> Condition (abody.edesc = EUnit && made abody.espan)
  | _ -> Written

(* Does [e], the `else` of a `let`, leave the block for sure? Asked of the
   code as written, not of its type: a type still unknown does not mean the
   code leaves. *)
let rec leaves (e : expr) =
  match e.edesc with
  | EBlock b -> block_leaves b
  | EIf (_, b, Some els) -> block_leaves b && leaves els
  | EMatch (s, ([ _; other ] as arms)) when match_form arms = Chain -> chain_leaves s && leaves other.abody
  | EMatch (_, arms) -> arms <> [] && List.for_all (fun a -> leaves a.abody) arms
  | ECall ({ edesc = EVar "panic"; _ }, _) -> true
  | _ -> false

and block_leaves (b : block) =
  List.exists (fun s -> match s.sdesc with SReturn _ | SBreak | SContinue -> true | SExpr e -> leaves e | _ -> false) b.stmts
  || match b.tail with Some e -> leaves e | None -> false

(* The body of a chain, inside the `Some(...)` its parts lead to. *)
and chain_leaves (e : expr) =
  match e.edesc with
  | ECall (_, [ body ]) -> leaves body
  | EIf (_, { tail = Some x; _ }, _) | EMatch (_, { abody = x; _ } :: _) -> chain_leaves x
  | _ -> false

(* The places assigned (`p = v`) inside [e], outside closures, with where
   each is written: a block's statements and those of the blocks they
   hold, then the expressions inside [e]. *)
let rec block_assigns (b : block) =
  List.concat_map
    (fun s ->
      match s.sdesc with
      | SAssign (a, _) -> Option.to_list (Option.map (fun p -> (a.espan, p)) (place_path a))
      | SWhile (_, b) | SFor (_, _, _, b) | SForPat (_, _, b) | SDefer b -> block_assigns b
      | SLet _ | SExpr _ | SLetPat _ | SLetElse _ | SWhileLet _ | SReturn _ | SBreak | SContinue | SLabelled _ | SBreakTo _ | SContinueTo _ | SYield _ -> [])
    b.stmts

let rec assigned_in (e : expr) =
  match e.edesc with
  | EClosure _ -> []
  | _ ->
    (match e.edesc with EBlock b | EIf (_, b, _) | EGroup (_, _, _, b) -> block_assigns b | _ -> [])
    @ List.concat_map assigned_in (expr_kids e)

(* The indexes and keys of a place, in written order. *)
let rec place_indexes (e : expr) =
  match e.edesc with
  | EField (a, _, _) | EMut a -> place_indexes a
  | EIndex (a, i) -> place_indexes a @ [ i ]
  | _ -> []

(* Does [e] read variable [n] outside closures? *)
let rec reads n (e : expr) = (match e.edesc with EVar m -> m = n | _ -> false) || List.exists (reads n) (expr_kids e)

(* ---------- operators on a program's own types ---------- *)

(* The method an operator calls on a struct or enum of the program's own. *)
let op_method = function
  | Add -> Some "add" | Sub -> Some "sub" | Mul -> Some "mul" | Div -> Some "div" | Mod -> Some "rem"
  | Eq | Ne -> Some "eq" | Lt | Le | Gt | Ge -> Some "lt"
  | And | Or | Else | Range | BitAnd | BitOr | BitXor | Shl | Shr -> None

let op_symbol = function
  | Add -> "+" | Sub -> "-" | Mul -> "*" | Div -> "/" | Mod -> "%" | Eq -> "==" | Ne -> "!="
  | Lt -> "<" | Le -> "<=" | Gt -> ">" | Ge -> ">=" | And -> "&&" | Or -> "||" | Else -> "??" | Range -> "..<"
  | BitAnd -> "&" | BitOr -> "|" | BitXor -> "^" | Shl -> "<<" | Shr -> ">>"

(* Whether [t] is a struct or enum of the program's own with a method [m],
   which an operator then calls. *)
let user_op ctx t m =
  match repr t with
  | TNamed (n, _) -> builtin_tname t = None && Hashtbl.mem ctx.fns (n ^ "::" ^ m)
  | _ -> false

(* What keeps method [key] ([m] of a value of type [rt]) from being one an
   operator calls: it must take one value besides `self` (none for `neg`),
   `eq` and `lt` another of its type and give a `Bool`, and it must be
   pure, so `a + b` can never use a capability: nothing it takes, the
   value included, holds a capability, a function, a channel, an `Atomic`
   or a `Shared`, no parameter is `mut`, and no type parameter has a bound
   but `Ordered` or `Key`, whose methods it could call. *)
let op_problem ctx key m rt =
  match Hashtbl.find_opt ctx.fns key with
  | None -> None
  | Some s ->
    let ps = s.ps in
    let want = if m = "neg" then 0 else 1 in
    let bounds = List.concat_map snd (Option.value ~default:[] (Hashtbl.find_opt fn_cur_bounds key)) in
    let ts = rt :: ps in
    if List.length ps <> want + 1 then
      Some (sprintf "takes %d argument%s besides `self`, not %d" (List.length ps - 1) (plural (List.length ps - 1)) want)
    else if List.mem true (Option.value ~default:[] (Hashtbl.find_opt param_muts key)) then Some "has a `mut` parameter"
    else if (m = "eq" || m = "lt") && not (show (List.nth ps 0) = show (List.nth ps 1) && repr s.ret = TBool) then
      Some (sprintf "does not take another `%s` and give a `Bool`" (show (List.nth ps 0)))
    else
      match authority_of ts with
      | (c, _) :: _ -> Some (sprintf "is not pure: it holds capability `%s`" (cap_name c))
      | [] ->
        if List.exists has_fn ts then Some "is not pure: it takes a function"
        else if List.exists has_chan ts then Some "is not pure: it takes a channel, an `Atomic` or a `Shared`"
        else if List.exists (fun (i, _) -> i <> "Ordered" && i <> "Key") bounds then
          Some "is not pure: a type parameter has an interface bound, whose methods it may call"
        else None

(* The shape an operator's method has. *)
let op_shape_short n m =
  match m with
  | "neg" -> sprintf "`fn neg(self: %s) -> %s`" n n
  | "eq" | "lt" -> sprintf "`fn %s(self: %s, other: %s) -> Bool`" m n n
  | _ -> sprintf "`fn %s(self: %s, other: %s) -> %s`" m n n n

let op_shape n m =
  let shape = op_shape_short n m in
  let others = match m with "neg" | "eq" | "lt" -> "" | _ -> " (the other operand and the result may have other types)" in
  sprintf "the operator calls %s%s, which must be pure: no `mut` parameter, and nothing it takes holds a capability, a function or a channel" shape others

(* ---------- tagged strings ---------- *)

(* The tagged strings checked whose call has not yet said what `V` their
   values become: the `lit.template$()` the parser wrote, and its `V`. *)
let pending_templates : (expr * ty * int) list ref = ref []

(* [e], the parser's `lit.template$()` for `t"text {x} more"`, as the
   `Template[V]` it stands for, `Template { parts: ["text ", " more"],
   values: [x as a V] }`. A value of type `T` is a `V`
   - as it is when `T` is `V`;
   - as its text, `"{x}"`, when `V` is `Str`;
   - wrapped in `V`'s one variant that holds just a `T`, when `V` is an enum;
   - and for an `Option[U]`, `None` as `V`'s one variant that holds
     nothing, and `Some(u)` wrapped as a `U` is.
   Anything else is E0151. *)
let fill_template ctx (e : expr) v =
  let mk d ty sp = { edesc = d; espan = sp; ety = ty; einst = []; ecallee = None } in
  let same a b = show (repr a) = show (repr b) in
  let variants =
    match repr v with
    | TNamed (en, targs) when Hashtbl.mem ctx.enums en -> (
      match Hashtbl.find_opt ctx.variants en with
      | Some vs ->
        let env = List.combine (Hashtbl.find ctx.enums en).en_gen targs in
        Some (en, List.map (fun (n, ps) -> (n, List.map (subst env) ps)) vs)
      | None -> None)
    | _ -> None
  in
  let holding t = match variants with Some (en, vs) -> (en, List.filter (fun (_, ps) -> match ps with [ p ] -> same p t | _ -> false) vs) | None -> ("", []) in
  let wrap en vn p (x : expr) = mk (ECall (mk (EField (mk (EVar en) TErr x.espan, vn, x.espan)) (TFn ([ p ], v)) x.espan, [ x ])) v x.espan in
  let count = ref 0 in
  let lift (x : expr) =
    let t = repr x.ety in
    if same t v then Ok x
    else if repr v = TStr then (
      match refused printing t with
      | None -> Ok (mk (EStr [ SPExpr x ]) TStr x.espan)
      | Some _ -> Error [])
    else
      match holding t with
      | en, [ (vn, [ p ]) ] -> Ok (wrap en vn p x)
      | en, ((vn, _) :: _ :: _ as several) ->
        Error
          [ sprintf "more than one variant of `%s` holds `%s` (%s): say which, as in `{%s.%s(x)}`" (show v) (show t)
              (String.concat ", " (List.map (fun (n, _) -> "`" ^ n ^ "`") several)) (show (TNamed (en, []))) vn ]
      | _ -> (
        match (t, variants) with
        | TNamed ("Option", [ u ]), Some (en, vs) -> (
          let empty = List.filter (fun (_, ps) -> ps = []) vs in
          match (holding u, empty) with
          | (_, [ (sv, [ p ]) ]), [ (nv, []) ] ->
            incr count;
            let y = sprintf "tpl$%d" !count in
            let arm pd body = { apat = { pdesc = pd; pspan = x.espan }; aguard = None; abody = body } in
            Ok
              (mk
                 (EMatch
                    ( x,
                      [ arm (PVariant (None, "Some", [ { pdesc = PBind y; pspan = x.espan } ])) (wrap en sv p (mk (EVar y) u x.espan));
                        arm (PVariant (None, "None", [])) (mk (EField (mk (EVar en) TErr x.espan, nv, x.espan)) v x.espan) ] ))
                 v x.espan)
          | _ -> Error [])
        | _ -> Error [])
  in
  match e.edesc with
  | EMethod ({ edesc = EStr parts; _ }, _, tsp, []) ->
    let texts = ref [] and cur = Buffer.create 16 and values = ref [] in
    List.iter
      (function
        | SPLit s -> Buffer.add_string cur s
        | SPExpr x ->
          texts := Buffer.contents cur :: !texts;
          Buffer.clear cur;
          (match lift x with
           | Ok y -> values := y :: !values
           | Error notes ->
             let forms =
               match variants with
               | _ when notes <> [] -> []
               | Some (_, vs) ->
                 let held = List.sort_uniq compare (List.filter_map (fun (_, ps) -> match ps with [ p ] -> Some ("`" ^ show p ^ "`") | _ -> None) vs) in
                 if held = [] then []
                 else [ sprintf "a value can be `%s` itself, or of a type that one of its variants holds alone, which it is wrapped in: %s, or an `Option` of one" (show v) (String.concat ", " held) ]
               | None -> []
             in
             err ctx "E0151" x.espan (sprintf "this tag takes `%s` values, but this value is `%s`" (show v) (show x.ety)) ~notes:(notes @ forms);
             values := x :: !values))
      parts;
    texts := Buffer.contents cur :: !texts;
    let strs = List.rev_map (fun s -> mk (EStr [ SPLit s ]) TStr tsp) !texts in
    e.edesc <-
      EStruct
        ( "Template",
          tsp,
          [ ("parts", tsp, mk (EList strs) (TList TStr) tsp); ("values", tsp, mk (EList (List.rev !values)) (TList v) tsp) ] )
  | _ -> ()

(* After a call: the tagged strings whose `V` is now known. *)
let fill_templates ctx =
  if !pending_templates <> [] then begin
    let ready, waiting = List.partition (fun (_, a, _) -> match repr a with TVar _ -> false | _ -> true) !pending_templates in
    pending_templates := waiting;
    List.iter (fun (e, a, _) -> fill_template ctx e a) (List.rev ready)
  end

(* At the end of a function: a tagged string whose call never said what
   its values become. *)
let unfilled_templates ctx before =
  List.iter
    (fun ((e : expr), _, _) ->
      (* only in a function with no other error, which is most likely the
         call's own (an unknown tag, or one that takes no `Template`) *)
      if List.length ctx.diags = before then
      err ctx "E0151" e.espan "a tagged string goes to a function that takes a `Template[V]` of a known `V`"
        ~notes:[ "the tag decides what its values become: write it `fn tag(t: Template[sql.Arg]) -> Query`, not generic in `V`" ])
    !pending_templates;
  pending_templates := []

let rec check_expr ctx f e : ty =
  let t = check_expr_inner ctx f e in
  (match e.edesc with ECall _ | EMethod _ -> infer_pending ctx; fill_templates ctx | _ -> ());
  e.ety <- t;
  t

and check_expr_inner ctx f e : ty =
  match e.edesc with
  | EInt _ -> TInt
  | EFloat _ -> TFloat
  | EBool _ -> TBool
  | EUnit -> TUnit
  | EStr parts ->
    List.iter
      (function
        | SPLit _ -> ()
        | SPExpr ({ edesc = EMethod (v, "fmt$", ssp, [ { edesc = EStr [ SPLit spec ]; _ } ]); _ } as x) -> check_spec ctx f x v ssp spec
        | SPExpr x -> (
          let t = check_expr ctx f x in
          match refused printing t with
          | Some Itself -> err ctx "E0201" x.espan (sprintf "cannot interpolate a value of type `%s`" (show t))
          | Some (Inside u) ->
            err ctx "E0201" x.espan (sprintf "cannot interpolate a value of type `%s`" (show t))
              ~notes:[ sprintf "`%s` holds `%s`, which cannot be interpolated" (show t) (show u) ]
          | None -> ()))
      parts;
    TStr
  | EMethod ({ edesc = EStr parts; _ }, "template$", _, []) ->
    (* a tagged string's text and values, `sql"... {id}"`: the values are
       checked here, and turned into the tag's `V` once the call says what
       it is (fill_templates) *)
    List.iter
      (function
        | SPLit _ -> ()
        | SPExpr ({ edesc = EMethod (v, "fmt$", ssp, [ { edesc = EStr [ SPLit spec ]; _ } ]); _ } as x) -> check_spec ctx f x v ssp spec
        | SPExpr x -> ignore (check_expr ctx f x))
      parts;
    let a = fresh () in
    pending_templates := (e, a, List.length ctx.diags) :: !pending_templates;
    TNamed ("Template", [ a ])
  (* the `Some` and `None` the loader makes up, whatever else the program
     calls by those names *)
  | EVar ("Some" | "None" as n) when e.espan = Prelude.made ->
    e.edesc <- EField (made_enum (), n, e.espan);
    ctor_ty ctx "Option" n e.espan
  | ECall (callee, [ body ]) when callee.espan = Prelude.made -> (
    match repr (check_expr ctx f callee) with
    | TFn ([ t ], r) -> unify_at ctx body.espan t (check_expr ctx f body); r
    | _ -> TErr)
  | EVar n -> check_var ctx f e n e.espan
  | EList es ->
    let el = fresh () in
    List.iter (fun x -> expect ctx f x el) es;
    TList el
  | EBin (op, a, b) -> check_bin ctx f e op a b e.espan
  | EUn (Neg, a) -> (
    let t = check_expr ctx f a in
    match repr t with
    | TNamed _ when user_op ctx t "neg" ->
      (* `-x` on a program's own type is `x.neg()` *)
      e.edesc <- EMethod (a, "neg", e.espan, []);
      op_call ctx f e "-" "neg" a [] t
    | TInt | TFloat | TFloat32 | TFixed (true, _) | TErr -> t
    | TSimd ((TInt | TFloat | TFloat32 | TFixed (true, _)), _) -> t
    | TVar _ -> unify_at ctx a.espan TInt t; TInt
    | _ ->
      let notes =
        match repr t with
        | TNamed (n, _) when builtin_tname t = None -> [ sprintf "`%s` has no method `neg`; %s gives it `-`" n (op_shape_short n "neg") ]
        | _ -> []
      in
      err ctx "E0201" a.espan (sprintf "cannot negate a value of type `%s`" (show t)) ~notes;
      TErr)
  | EUn (Not, a) -> expect ctx f a TBool; TBool
  | EUn (BitNot, a) -> (
    let t = check_expr ctx f a in
    match repr t with
    | TInt | TFixed _ | TErr -> t
    | TSimd ((TInt | TFixed _), _) -> t
    | TVar _ -> unify_at ctx a.espan TInt t; TInt
    | _ ->
      err ctx "E0201" a.espan (sprintf "operator `~` cannot be applied to `%s`" (show t));
      TErr)
  | ECall (callee, args) -> check_call ctx f e callee args e.espan
  | EMethod (({ edesc = EVar en; _ } as recv), name, nsp, args)
    when not (is_local f en) && Hashtbl.mem ctx.enums en ->
    (* `Enum.Variant(args)` is a constructor call, not a method call. *)
    let callee = { edesc = EField (recv, name, nsp); espan = Span.merge recv.espan nsp; ety = TErr; einst = []; ecallee = None } in
    check_call ctx f e callee args e.espan
  | EMethod (recv, name, nsp, args) -> check_method ctx f e recv name nsp args
  | EField (recv, name, nsp) -> check_field ctx f e recv name nsp
  | EIndex (a, i) -> (
    let t = check_expr ctx f a in
    match repr t with
    | TMap (k, v) -> expect ctx f i k; v
    | TBytes -> expect ctx f i TInt; TInt
    | _ ->
    expect ctx f i TInt;
    match repr t with
    | TList el | TArray (el, _) | TSimd (el, _) -> el
    | TErr -> TErr
    | _ ->
      err ctx "E0201" a.espan (sprintf "only lists, arrays and maps can be indexed, found `%s`" (show t));
      TErr)
  | ETry (x, c) -> check_try ctx f x c e.espan
  | EIf (c, b, els) -> (
    expect ctx f c TBool;
    match els with
    | None -> check_no_else ctx f b
    | Some x ->
      let tt = check_block ctx f b in
      expect ctx f x tt;
      tt)
  | EMatch (s, arms) -> check_match ctx f s arms e.espan
  | ESelect arms ->
    if !no_wait > 0 then update_waits ctx e.espan "a `select` can wait";
    check_select ctx f arms e.espan
  | EBlock b -> check_block ctx f b
  | EClosure (ps, body) -> check_closure ctx f ps body None
  | EStruct (name, nsp, fields) -> check_struct_lit ctx f name nsp fields e.espan
  | EDyn (x, i) -> (
    (* checked again (a table test's copy): the type it was boxed as *)
    let before = e.ety in
    ignore (check_expr ctx f x);
    match repr before with TDyn _ as t -> t | _ -> TDyn (i, []))
  | EPipe _ -> failwith "pipes are expanded when modules load"
  | EIfLet _ -> failwith "conditions with a `let` are expanded when modules load"
  | EWith (base, fields) -> check_with ctx f base fields e.espan
  | ESafe (base, x, rest, _) -> check_safe ctx f e base x rest
  | ENamed (n, nsp, x) ->
    (* a label the call did not take away: the callee has no parameter names *)
    err ctx "E0122" nsp (sprintf "`%s:` names a parameter, but this call takes its arguments by position" n)
      ~fix:{ Diag.fmsg = "remove the label"; edits = [ { Diag.at = { nsp with hi = x.espan.lo }; replacement = "" } ] };
    check_expr ctx f x
  | EMut x ->
    (* a call to a function or method declared with `fn` checks its `mut`
       arguments itself; any other callee has no `mut` parameter *)
    err ctx "E0213" e.espan "`mut` is only for an argument whose parameter is declared `mut`, and this callee has none"
      ~fix:(remove_mut e x);
    check_expr ctx f x
  | EGroup (name, _, until, b) ->
    if !no_wait > 0 then update_waits ctx e.espan "a `group` waits for its tasks";
    let t = fresh () in
    Option.iter
      (function
       | URecv ch ->
         let el = fresh () in
         (match repr (check_expr ctx f ch) with
          | TChan _ | TErr -> ()
          | TVar _ as ct -> unify_at ctx ch.espan (TChan el) ct
          | ct ->
            err ctx "E0201" ch.espan
              ~notes:[ "a group stops when a channel closes or gives a value: `group g until stop.recv() { ... }`" ]
              (sprintf "`recv` after `until` needs a channel, found `%s`" (show ct)))
       | UAfter (clk, ms) ->
        (match repr (check_expr ctx f clk) with
         | TCap Clock | TErr -> ()
         | TVar _ as ct -> unify_at ctx clk.espan (TCap Clock) ct
         | ct ->
           err ctx "E0201" clk.espan
             ~notes:[ "a group deadline is `group g until clock.after(ms) { ... }`, with the `Clock` from `root.clock`" ]
             (sprintf "`after` in a group deadline needs a `Clock`, found `%s`" (show ct)));
        expect ctx f ms TInt)
      until;
    push f;
    bind f name { vty = TGroup t; vmut = false; vspan = e.espan; vkind = KGroup };
    let saved_loops = f.loops in
    f.loops <- 0;
    f.in_group <- f.in_group + 1;
    ignore (check_block ctx f b);
    f.in_group <- f.in_group - 1;
    f.loops <- saved_loops;
    pop f;
    (* with an `until`, a task cancelled by it has no result: None *)
    if until = None then TList t else TList (opt t)

(* Check [e] against an expected type; closures get their parameter types from it. *)
and expect ctx f e want =
  match (e.edesc, repr want) with
  (* a literal where a refined type is expected is one, if it is in range *)
  | EInt v, TRefined (n, b) ->
    expect ctx f e b;
    refined_literal ctx e.espan n (Int64.to_string v) (Some v);
    e.ety <- want
  | EUn (Neg, { edesc = EInt v; _ }), TRefined (n, b) ->
    expect ctx f e b;
    refined_literal ctx e.espan n ("-" ^ Int64.to_string v) (Some (Int64.neg v));
    e.ety <- want
  | EStr parts, TRefined (n, TStr) when List.for_all (function SPLit _ -> true | SPExpr _ -> false) parts ->
    let text = String.concat "" (List.map (function SPLit x -> x | SPExpr _ -> "") parts) in
    let len = String.length text in
    refined_literal ctx e.espan n (sprintf "a string of length %d" len) (Some (Int64.of_int len));
    (* a pattern, once the length is right *)
    (match Hashtbl.find_opt refines n with
     | Some ({ rf_pat = Some (p, _); _ } as r) when in_range r (Int64.of_int len) -> (
       match Regex.compile p with
       | Ok re when not (Regex.matches re text) ->
         err ctx "E0140" e.espan
           (sprintf "%s is not a `%s`, which matches `%s`" (quoted text false) (short n) p)
           ~notes:[ sprintf "a value that is not a literal becomes a `%s` through `%s.from(v)`, which checks it" (short n) (short n) ]
       | _ -> ())
     | _ -> ());
    e.ety <- want
  (* `#refine(v)`, only in the `from` function written for a refined type:
     [v], already checked, as the refined type *)
  | ECall ({ edesc = EVar "#refine"; _ }, [ x ]), TRefined (_, b) ->
    expect ctx f x b;
    e.ety <- want
  (* an integer literal where a fixed-size integer is expected is one, if it fits *)
  | EInt v, TFixed (s, bits) ->
    if not (fixed_fits s bits v) then err ctx "E0201" e.espan (does_not_fit (Int64.to_string v) s bits);
    e.ety <- want
  | EUn (Neg, ({ edesc = EInt v; _ } as x)), TFixed (true, bits) ->
    if Int64.compare v (Int64.shift_left 1L (bits - 1)) > 0 then err ctx "E0201" e.espan (does_not_fit ("-" ^ Int64.to_string v) true bits);
    x.ety <- want;
    e.ety <- want
  (* a float literal where a Float32 is expected is one, rounded to the nearest *)
  | EFloat _, TFloat32 -> e.ety <- want
  | EUn (Neg, ({ edesc = EFloat _; _ } as x)), TFloat32 ->
    x.ety <- want;
    e.ety <- want
  | EList es, TList el when (match repr el with TFloat32 -> true | _ -> false) ->
    List.iter (fun x -> expect ctx f x el) es;
    e.ety <- want
  | EUn (Neg, { edesc = EInt _; _ }), TFixed (false, bits) ->
    err ctx "E0201" e.espan (sprintf "a `UInt%d` cannot be negative" bits);
    e.ety <- want
  | EList es, TList el when (match repr el with TFixed _ -> true | _ -> has_refined el) ->
    List.iter (fun x -> expect ctx f x el) es;
    e.ety <- want
  | EList es, TSimd (el, n) ->
    List.iter (fun x -> expect ctx f x el) es;
    (match repr n with
     | TLen n when List.length es <> n ->
       err ctx "E0201" e.espan (sprintf "expected %d lane%s for `%s`, found %d" n (plural n) (show want) (List.length es))
     | TLen _ | TErr -> ()
     | _ ->
       err ctx "E0201" e.espan (sprintf "a list of %d lanes cannot be a `%s`: it has %s lanes, whatever number that is" (List.length es) (show want) (show n))
         ~notes:[ "make it with `splat(x)`, or `simd(xs, at)` from a list" ]);
    e.ety <- want
  | EList es, TArray (el, n) ->
    List.iter (fun x -> expect ctx f x el) es;
    (match repr n with
     | TLen n ->
       if List.length es <> n then
         err ctx "E0201" e.espan
           (sprintf "expected %d element%s for `%s`, found %d" n (plural n) (show want) (List.length es))
     | _ ->
       (* a length still to infer, as at a call of `fn sum[N](xs: Array[Int, N])` *)
       unify_at ctx e.espan n (TLen (List.length es)));
    e.ety <- want
  | EList es, TList el when (match repr el with TDyn _ -> true | _ -> false) ->
    (* each element is boxed on its own, so a list can mix types *)
    List.iter (fun x -> expect ctx f x el) es;
    e.ety <- want
  (* the expected type reaches each branch, so `if` and `match` arms can
     become `dyn` one by one, and closures in them get their types *)
  | EIf (c, b, Some els), _ ->
    expect ctx f c TBool;
    expect_block ctx f b want;
    expect ctx f els want;
    e.ety <- want
  | EMatch (s, arms), _ when match_form arms <> Condition true -> e.ety <- check_match ~want ctx f s arms e.espan
  (* a chain's body, `Some(body)` made up by the loader: the expected type
     reaches the body as it does an `if`'s *)
  | ECall (callee, [ body ]), TNamed ("Option", [ t ]) when callee.espan = Prelude.made ->
    (match repr (check_expr ctx f callee) with TFn (_, r) -> unify r want | _ -> ());
    expect ctx f body t;
    e.ety <- want
  (* `Err(x)` or `Some(x)` where a `dyn` payload is expected: the expected
     type reaches the arguments, so `x` becomes `dyn`; or a refined one, so
     `Some(80)` is checked as an `Option[Port]` *)
  | ECall (callee, args), TNamed (_, targs) when List.exists (fun t -> has_dyn t || has_refined t) targs ->
    let t = check_call ~want ctx f e callee args e.espan in
    e.ety <- t;
    unify_at ctx e.espan want t
  (* `splat(x)` and `simd(a)` where a `Simd` is expected, or a type that
     was wrong, and said so *)
  | ECall (({ edesc = EVar ("splat" | "simd"); _ } as callee), args), (TSimd _ | TErr) ->
    let t = check_call ~want ctx f e callee args e.espan in
    e.ety <- t;
    unify_at ctx e.espan want t
  | EBlock b, _ -> expect_block ctx f b want; e.ety <- want
  (* `{ default() with port: 1 }`: the base has the expected type *)
  | EWith (base, fields), TNamed _ ->
    let t = check_with ~want ctx f base fields e.espan in
    e.ety <- t;
    unify_at ctx e.espan want t
  (* the expected type reaches into a list or tuple literal when an item
     needs it: a closure whose parameters have no types, as in
     `[("GET /", |r, p| ...)]` *)
  | EList es, TList el when List.exists needs_type es ->
    List.iter (fun x -> expect ctx f x el) es;
    e.ety <- want
  | EStruct (n, _, fields), TNamed (tn, ts)
    when is_tuple_name n && n = tn && List.length fields = List.length ts
         && (List.exists (fun (_, _, x) -> needs_type x) fields || List.exists has_refined ts) ->
    List.iter2 (fun (_, _, x) t -> expect ctx f x t) fields ts;
    e.ety <- want
  | _, TDyn (i, a) -> coerce ctx e (check_expr ctx f e) (i, a)
  | _ -> expect_plain ctx f e want

(* Whether [e] needs the expected type to be checked: a closure with a
   parameter that has no type, alone or inside a list or tuple literal. *)
and needs_type (e : expr) =
  match e.edesc with
  | EClosure (ps, _) -> List.exists (fun (_, t, _) -> t = None) ps
  | EList es -> List.exists needs_type es
  | EStruct (n, _, fields) when is_tuple_name n -> List.exists (fun (_, _, x) -> needs_type x) fields
  (* `splat(x)` and `simd(src, at)` make the `Simd` expected *)
  | ECall ({ edesc = EVar ("splat" | "simd"); _ }, _) -> true
  | _ -> false

(* A value used where `dyn I` is expected: box it if its type satisfies I. *)
and coerce ctx e t ((i, _) as b) =
  let bn = show_bound b in
  match repr t with
  | TDyn (j, _) when j = i -> unify_at ctx e.espan (dyn_of b) t
  | TVar _ -> unify_at ctx e.espan (dyn_of b) t
  | TErr -> ()
  | TStr | TNamed ("IoError", _) when i = "Error" ->
    (* the built-in errors: a message, no cause *)
    let inner = { e with edesc = e.edesc } in
    e.edesc <- EDyn (inner, i);
    e.ety <- dyn_of b
  | TNamed (n, _) as ct when (Hashtbl.mem ctx.structs n || Hashtbl.mem ctx.enums n) && not (List.mem n [ "Option"; "Result"; "IoError" ]) ->
    (match held ct with
    | Some h ->
      err ctx "E0112" e.espan
        (sprintf "%s, so it cannot become `dyn %s`" h bn)
        ~notes:[ "authority must stay visible in types; pass it with a type parameter, as in `[T: " ^ bn ^ "]`" ]
    | None ->
    if has_chan ct && not (has_fn ct) && chan_kind ct <> Some "channel" then
      err ctx "E0112" e.espan
        (sprintf "`%s` holds an `Atomic` or `Shared` value, so it cannot become `dyn %s`" (show ct) bn)
        ~notes:[ "shared state must stay visible in types; pass it with a type parameter, as in `[T: " ^ bn ^ "]`" ]
    else if has_fn ct || has_chan ct then
      err ctx "E0112" e.espan
        (match holds_fn_through ct with
         | Some h -> sprintf "%s, so it cannot become `dyn %s`" h bn
         | None -> sprintf "`%s` holds a function or channel, so it cannot become `dyn %s`" (show ct) bn)
        ~notes:[ "a function or channel could carry authority out of sight; pass it with a type parameter, as in `[T: " ^ bn ^ "]`" ]
    else begin
      match satisfies ctx ~file:e.espan.file ct b with
      | Some why -> err ctx "E0111" e.espan (sprintf "`%s` does not satisfy interface `%s`" (show ct) bn) ~notes:[ why ]
      | None ->
        let inner = { e with edesc = e.edesc } in
        e.edesc <- EDyn (inner, i);
        e.ety <- dyn_of b
    end)
  | t ->
    err ctx "E0112" e.espan
      (sprintf "only struct and enum values can become `dyn %s`, not `%s`" bn (show t))
      ~notes:[ "wrap the value in a struct that has the interface's methods" ]

and expect_plain ctx f e want =
  match e.edesc with
  | EClosure (ps, body) ->
    let t = check_closure ctx f ps body (Some want) in
    e.ety <- t;
    unify_at ctx e.espan want t
  | _ -> (
    let t = check_expr ctx f e in
    match (repr want, repr t) with
    | TRefined (n, b), got when (match got with TRefined _ | TVar _ | TErr -> false | _ -> (try unify b got; true with Mismatch -> false)) ->
      (* a value of the base becomes a refined one only through its check *)
      err ctx "E0201" e.espan
        (sprintf "expected `%s`, found `%s`" (show want) (show t))
        ~notes:[ sprintf "check it with `%s.from(v)`, which gives a `Result[%s, Str]`" (show want) (show want) ]
    (* a refined value goes where its base is expected: a `Port` is an `Int` *)
    | _ -> unify_at ctx e.espan want (widened t want))

(* A literal [shown] (its value or length [v]) given where refined type [n]
   is expected: E0140 when it is out of range. *)
and refined_literal ctx sp n shown v =
  match (Hashtbl.find_opt refines n, v) with
  | Some r, Some v when not (in_range r v) ->
    err ctx "E0140" sp
      (sprintf "%s is not a `%s`, which holds %s" shown (short n) (range_words r))
      ~notes:[ sprintf "a value that is not a literal becomes a `%s` through `%s.from(v)`, which checks it" (short n) (short n) ]
  | _ -> ()

and check_var ctx f e n sp =
  match find_var f n with
  | Some v when v.vkind = KGroup ->
    err ctx "E0310" sp (sprintf "`%s` is a group handle; the only thing you can do with it is `%s.go(...)`" n n);
    TErr
  | Some v ->
    let pass = !arg_of in
    arg_of := None;
    if v.vkind = KParam && List.mem (n, v.vspan) !cb_params then begin
      match lookup f n with
      | Some (_, false) when !calling -> ()
      | Some (_, false) when pass <> None -> cb_passes := Option.get pass :: !cb_passes
      | _ -> cb_escaped := true
    end;
    v.vty
  | None -> (
    let direct = !calling in
    calling := false;
    match Hashtbl.find_opt ctx.fns n with
    | Some _ when Hashtbl.mem foreign_fns n && not direct ->
      err ctx "E0331" sp (sprintf "foreign function `%s` can only be called, not used as a value" n)
        ~notes:[ sprintf "wrap it in a closure, as in `|x| %s(foreign, x)`" n ];
      TErr
    | Some _ when String.contains n ':' && mut_self n && not direct ->
      err ctx "E0215" sp (sprintf "`%s` takes `mut self`, so it can only be called, not used as a value" n)
        ~notes:[ sprintf "a `mut` argument is a place, which only a direct call can pass: call `%s(...)` by name" n ];
      TErr
    | Some s ->
      deprecated_use ctx ~what:(short n) ~key:n sp;
      let env, t = instantiate s in
      e.einst <- env;
      add_bounds n env sp;
      (* as a value, its `mut` parameters are part of its type: `fn(mut Int)` *)
      if direct then t else with_muts n t
    | None -> (
      match Option.map (fun _ -> variant_scope ctx n sp.file) (Hashtbl.find_opt ctx.owners n) with
      | Some [ en ] ->
        deprecated_use ctx ~what:n ~key:(en ^ "." ^ n) sp;
        (* name the enum when the variant name alone would be ambiguous to the backends *)
        if List.length (Hashtbl.find ctx.owners n) > 1 then
          e.edesc <- EField ({ edesc = EVar en; espan = sp; ety = TErr; einst = []; ecallee = None }, n, sp);
        ctor_ty ctx en n sp
      | Some ens ->
        err ctx "E0104" sp
          (sprintf "`%s` is a variant of several enums (%s); qualify it, for example `%s.%s`" n
             (String.concat ", " ens) (List.hd ens) n);
        TErr
      | None -> (
        match List.find_opt (fun (a, _, _) -> a = n) ambient with
        | Some (_, cap, how) ->
          err ctx "E0302" sp
            (sprintf "`%s` does not exist: Limen has no ambient I/O" n)
            ~notes:
              [ sprintf "I/O goes through capabilities: take a `%s` parameter and call `%s`" cap how;
                "in `main`, the capabilities live on `root`, for example `root.stdout.print(\"hi\")`" ];
          TErr
        | None ->
          let owners = Hashtbl.fold (fun k _ acc -> if String.ends_with ~suffix:("::" ^ n) k then k :: acc else acc) ctx.fns [] in
          let notes =
            match owners with
            | [] -> []
            | k :: _ ->
              let tn = String.sub k 0 (String.length k - String.length n - 2) in
              [ sprintf "`%s` is a method of `%s`; call it on a value: `x.%s(...)`" n tn n ]
          in
          did_you_mean ctx ~notes "E0101" sp (sprintf "unknown name `%s`" n) n (visible_names ctx f);
          TErr)))

(* Arguments checked anyway, where the call is already wrong: a `mut`
   marker says nothing more there. *)
and check_args ctx f args =
  List.iter
    (fun a ->
      let a = unlabel a in
      match a.edesc with EMut x -> a.ety <- check_expr ctx f x | _ -> ignore (check_expr ctx f a))
    args

(* Named arguments, `connect(host, retries: 3)`: positional arguments first,
   then named ones in any order, every parameter passed exactly once (there
   are no default values). A closure written last, after named arguments,
   fills the last parameter: that is where a trailing closure goes. Returns
   the arguments in parameter order without their labels, or None after
   reporting what is wrong. [names] are the callee's parameter names, or why
   it has none. *)
and order_args ?(defaults = []) ctx ~what ~sp names args =
  if not (List.exists is_named args) && List.length args >= List.length defaults then Some args
  else
    match names with
    | Error why ->
      (match (List.find is_named args).edesc with
       | ENamed (l, lsp, v) ->
         err ctx "E0122" lsp (sprintf "`%s:` names a parameter, but %s" l why)
           ~fix:{ Diag.fmsg = "remove the label"; edits = [ { Diag.at = { lsp with hi = v.espan.lo }; replacement = "" } ] }
       | _ -> ());
      None
    | Ok names ->
      let n = List.length names in
      let slots = Array.make n None in
      let ok = ref true in
      let total = List.length args in
      let named_seen = ref false and misplaced = ref [] and extra = ref 0 and unknown = ref [] and dup = ref false in
      List.iteri
        (fun i (a : expr) ->
          match a.edesc with
          | ENamed (l, lsp, v) -> (
            named_seen := true;
            match List.find_index (( = ) l) names with
            | None -> ok := false; unknown := (l, lsp) :: !unknown
            | Some j -> (
              match slots.(j) with
              | Some _ ->
                ok := false;
                dup := true;
                err ctx "E0122" lsp (sprintf "parameter `%s` is passed twice" l)
                  ~notes:[ "positional arguments fill the parameters in order, before the named ones" ]
              | None -> slots.(j) <- Some v))
          | EClosure _ when !named_seen && i = total - 1 && n > 0 && slots.(n - 1) = None -> slots.(n - 1) <- Some a
          | _ when !named_seen -> misplaced := a :: !misplaced
          | _ -> if i < n then slots.(i) <- Some a else incr extra)
        args;
      if !extra > 0 then begin
        ok := false;
        err ctx "E0107" sp
          (sprintf "%s takes %d argument%s but %d %s supplied" what n (plural n) total (if total = 1 then "was" else "were"))
      end;
      (* a parameter left out takes its default *)
      List.iteri (fun j d -> match (slots.(j), d) with None, Some (d : expr) -> slots.(j) <- Some d | _ -> ()) (List.filteri (fun j _ -> j < n) defaults);
      let missing = ref (List.filteri (fun j _ -> slots.(j) = None) names) in
      let notes = [ sprintf "its parameters are: %s" (if names = [] then "none" else String.concat ", " names) ] in
      (match (!unknown, !missing) with
       | [ (l, lsp) ], [ m ] ->
         (* one wrong label and one parameter left: that must be the one *)
         missing := [];
         err ctx ~notes "E0122" lsp (sprintf "%s has no parameter `%s`" what l)
           ~fix:{ Diag.fmsg = sprintf "did you mean `%s`?" m; edits = [ { Diag.at = lsp; replacement = m } ] }
       | us, _ ->
         if us <> [] then missing := [];
         List.iter (fun (l, lsp) -> did_you_mean ctx ~notes "E0122" lsp (sprintf "%s has no parameter `%s`" what l) l names) (List.rev us));
      List.iter
        (fun (a : expr) ->
          ok := false;
          let fix =
            match !missing with
            | m :: rest ->
              missing := rest;
              Some { Diag.fmsg = sprintf "name it: `%s: ...`" m; edits = [ { Diag.at = Span.at_start a.espan; replacement = m ^ ": " } ] }
            | [] -> None
          in
          err ctx ?fix "E0122" a.espan "a positional argument cannot come after a named one"
            ~notes:[ "write the positional arguments first, or name this one too" ])
        (List.rev !misplaced);
      if !misplaced = [] && !extra = 0 && not !dup then
        List.iter
          (fun m ->
            ok := false;
            err ctx "E0107" sp (sprintf "%s is missing the argument for parameter `%s`" what m)
              ~notes:[ "every parameter without a default value must be passed" ])
          !missing;
      if !ok then Some (List.map Option.get (Array.to_list slots)) else None

(* Arguments run in the order they are written. When labels moved one that
   has an effect past another, the checked call [e] becomes
   `{ let $arg1 = first; let $arg2 = second; call($arg2, $arg1) }`, the lets
   in written order. Literals, names, closures and field reads have no
   effect, so they stay in place. [written] is the arguments as written,
   after the receiver if there is one. A `mut` argument stays in the call,
   as the place it is; the indexes in it that have an effect are what moves,
   the place reading their temporaries. *)
and keep_order e written r =
  let rec pure (x : expr) =
    match x.edesc with
    | EInt _ | EFloat _ | EBool _ | EUnit | EVar _ | EClosure _ -> true
    | EStr ps -> List.for_all (function SPLit _ -> true | SPExpr _ -> false) ps
    | EField (a, _, _) | EDyn (a, _) -> pure a
    | _ -> false
  in
  let rec place_effects (x : expr) =
    match x.edesc with
    | EField (a, _, _) -> place_effects a
    | EIndex (a, i) -> place_effects a @ if pure i then [] else [ i ]
    | _ -> []
  in
  let effects = List.concat_map (fun (x : expr) -> match x.edesc with EMut p -> place_effects p | _ -> if pure x then [] else [ x ]) written in
  let final = match e.edesc with ECall (_, xs) -> xs | EMethod (rv, _, _, xs) -> rv :: xs | _ -> [] in
  let in_final =
    List.concat_map (fun (x : expr) -> match x.edesc with EMut p -> place_effects p | _ -> if List.memq x effects then [ x ] else []) final
  in
  if List.length in_final = List.length effects && not (List.for_all2 ( == ) in_final effects) then begin
    let temps =
      List.map (fun (x : expr) -> incr arg_counter; (x, sprintf "$arg%d" !arg_counter)) effects
    in
    let var (x : expr) =
      match List.assq_opt x temps with
      | Some n -> { edesc = EVar n; espan = x.espan; ety = x.ety; einst = []; ecallee = None }
      | None -> x
    in
    (* a `mut` place reads the temporaries of its indexes *)
    let rec place (x : expr) =
      match x.edesc with
      | EField (a, _, _) -> place a
      | EIndex (a, i) -> place a; x.edesc <- EIndex (a, var i)
      | _ -> ()
    in
    List.iter (fun (x : expr) -> match x.edesc with EMut p -> place p | _ -> ()) final;
    let desc =
      match e.edesc with
      | ECall (c, xs) -> ECall (c, List.map var xs)
      | EMethod (rv, m, nsp, xs) -> EMethod (var rv, m, nsp, List.map var xs)
      | d -> d
    in
    let call = { edesc = desc; espan = e.espan; ety = r; einst = e.einst; ecallee = None } in
    e.edesc <-
      EBlock
        { stmts = List.map (fun ((x : expr), n) -> { sdesc = SLet (false, n, x.espan, None, x); sspan = x.espan }) temps;
          tail = Some call; bspan = e.espan }
  end

(* Parameter names of the method [key] (`Type::name`), without `self`. *)
and method_params key =
  match Hashtbl.find_opt param_names key with
  | Some (_ :: ps) -> Ok ps
  | _ -> Error "this method takes its arguments by position"

(* Default values of the method [key]'s parameters, without `self`. *)
and method_defaults key = match Hashtbl.find_opt param_defaults key with Some (_ :: ds) -> ds | _ -> []

and check_call ?want ctx f e callee args sp =
  match callee.edesc with
  | EVar "assert" when not (is_local f "assert") && not (Hashtbl.mem ctx.fns "assert") ->
    (match args with
     | [ a ] -> expect ctx f a TBool
     | _ -> err ctx "E0107" sp "`assert` takes 1 argument, a Bool"; check_args ctx f args);
    TUnit
  | EVar "assert_eq" when not (is_local f "assert_eq") && not (Hashtbl.mem ctx.fns "assert_eq") ->
    (match args with
     | [ a; b ] -> (
       let t = check_expr ctx f a in
       expect ctx f b t;
       match refused equality t with
       | Some Itself when uncomparable t Itself = None -> err ctx "E0201" sp (sprintf "values of type `%s` cannot be compared" (show t))
       | Some _ | None -> eq_types := t :: !eq_types; refuse_compare ctx sp "assert_eq" t)
     | _ -> err ctx "E0107" sp "`assert_eq` takes 2 arguments"; check_args ctx f args);
    TUnit
  | EVar "keep" when not (is_local f "keep") && not (Hashtbl.mem ctx.fns "keep") ->
    (* `keep(x)`: x counts as used, so a benchmark's work is not optimized away *)
    (match args with
     | [ a ] -> ignore (check_expr ctx f a)
     | _ -> err ctx "E0107" sp "`keep` takes 1 argument"; check_args ctx f args);
    TUnit
  | EVar "channel" when not (is_local f "channel") && not (Hashtbl.mem ctx.fns "channel") ->
    (match args with
     | [ a ] -> expect ctx f a TInt
     | _ -> err ctx "E0107" sp "`channel` takes 1 argument, its capacity"; check_args ctx f args);
    TChan (fresh ())
  | EVar "atomic" when not (is_local f "atomic") && not (Hashtbl.mem ctx.fns "atomic") ->
    (match args with
     | [ a ] -> expect ctx f a TInt
     | _ -> err ctx "E0107" sp "`atomic` takes 1 argument, its first value"; check_args ctx f args);
    TAtomic
  | EVar "shared" when not (is_local f "shared") && not (Hashtbl.mem ctx.fns "shared") -> (
    match args with
    | [ a ] -> TShared (check_expr ctx f a)
    | _ -> err ctx "E0107" sp "`shared` takes 1 argument, its first value"; check_args ctx f args; TShared (fresh ()))
  | EVar "catch" when not (is_local f "catch") && not (Hashtbl.mem ctx.fns "catch") -> (
    (* catch(|| ...): Ok(value), or Err(message) if anything inside panicked *)
    let t = fresh () in
    match args with
    | [ a ] -> expect ctx f a (TFn ([], t)); TNamed ("Result", [ t; TStr ])
    | _ ->
      err ctx "E0107" sp "`catch` takes 1 argument, a closure with no parameters, as in `catch(|| risky())`";
      check_args ctx f args;
      TErr)
  | EVar "bytes" when not (is_local f "bytes") && not (Hashtbl.mem ctx.fns "bytes") ->
    (* bytes([104, 105]): each item 0 to 255, or it panics *)
    (match args with
     | [ a ] -> expect ctx f a (TList TInt)
     | _ -> err ctx "E0107" sp "`bytes` takes 1 argument, a list of Ints from 0 to 255"; check_args ctx f args);
    TBytes
  | EVar "bytes_of" when not (is_local f "bytes_of") && not (Hashtbl.mem ctx.fns "bytes_of") ->
    (* bytes_of(0, 4096): that many copies of one byte *)
    (match args with
     | [ a; b ] -> expect ctx f a TInt; expect ctx f b TInt
     | _ -> err ctx "E0107" sp "`bytes_of` takes 2 arguments, a byte from 0 to 255 and a length"; check_args ctx f args);
    TBytes
  | EVar "map" when not (is_local f "map") && not (Hashtbl.mem ctx.fns "map") ->
    let k = fresh () and v = fresh () in
    (match args with
     | [] -> ()
     | [ a ] -> expect ctx f a (TList (TNamed (tuple_name 2, [ k; v ])))
     | _ -> err ctx "E0107" sp "`map` takes no arguments, or a list of (key, value) pairs"; check_args ctx f args);
    map_keys := (sp, k) :: !map_keys;
    TMap (k, v)
  | EVar "default" when not (is_local f "default") && not (Hashtbl.mem ctx.fns "default") ->
    (* `default()`: the default of the type expected here, a struct or enum
       with `@derive(default)`. The use keeps the type, and `Derive.expand`
       points it at the type's function once the program has checked. *)
    (match args with
     | [] -> ()
     | _ -> err ctx "E0107" sp "`default` takes no arguments"; check_args ctx f args);
    let t = fresh () in
    callee.einst <- [ ("$default", t) ];
    t
  | EVar "splat" when not (is_local f "splat") && not (Hashtbl.mem ctx.fns "splat") -> (
    (* `splat(x)`: a `Simd` with x in every lane, of the type expected here *)
    match (args, Option.map repr want) with
    | [ a ], Some (TSimd (l, _) as w) -> expect ctx f a l; w
    (* the type expected was wrong, and said so *)
    | [ a ], Some TErr -> ignore (check_expr ctx f a); TErr
    | [ a ], _ ->
      ignore (check_expr ctx f a);
      err ctx "E0207" sp "`splat` makes the `Simd` expected here, and none is"
        ~notes:[ "say which, as in `let v: Simd[Int32, 8] = splat(0)`" ];
      TErr
    | _ -> err ctx "E0107" sp "`splat` takes 1 argument, the value of every lane"; check_args ctx f args; TErr)
  | EVar "simd" when not (is_local f "simd") && not (Hashtbl.mem ctx.fns "simd") -> (
    match args with
    | [ a ] -> (
      (* `simd(a)`: the `Array[T, N]` a as a `Simd[T, N]` *)
      (match Option.map repr want with Some (TSimd (l, n)) -> expect ctx f a (TArray (l, n)) | _ -> ignore (check_expr ctx f a));
      match repr a.ety with
      | _ when Option.map repr want = Some TErr -> TErr
      | TArray (l, n) -> (
        match (simd_lane_bytes l, simd_unfit l n, repr n) with
        | Some _, None, (TLen _ | TParam _) -> TSimd (repr l, n)
        | _ ->
          err ctx "E0201" a.espan (sprintf "`Array[%s, %s]` cannot be a `Simd`" (show l) (show n))
            ~notes:[ "a `Simd` has 2, 4, 8, 16, 32 or 64 lanes of a number type or Bool, 64 bytes at most" ];
          TErr)
      | TErr -> TErr
      | t -> err ctx "E0201" a.espan (sprintf "`simd` takes an `Array`, found `%s`" (show t)); TErr)
    | [ src; at ] -> (
      (* `simd(src, at)`: the `Simd` expected here, read from `Bytes` (its
         lanes little-endian) or a `List` of its lanes, from `at` on *)
      let ts = check_expr ctx f src in
      expect ctx f at TInt;
      match (Option.map repr want, repr ts) with
      | _, TErr | Some TErr, _ -> TErr
      | Some (TSimd _ as w), TBytes -> w
      | Some (TSimd (l, _) as w), TList _ -> unify_at ctx src.espan (TList l) ts; w
      | _, (TBytes | TList _) ->
        err ctx "E0207" sp "`simd(src, at)` reads the `Simd` expected here, and none is"
          ~notes:[ "say which, as in `let v: Simd[UInt8, 16] = simd(b, 0)`" ];
        TErr
      | _, t -> err ctx "E0201" src.espan (sprintf "`simd(src, at)` reads from `Bytes` or a `List`, found `%s`" (show t)); TErr)
    | _ -> err ctx "E0107" sp "`simd` takes an `Array`, or `Bytes` or a `List` and where to read from"; check_args ctx f args; TErr)
  | EVar "panic" when not (is_local f "panic") && not (Hashtbl.mem ctx.fns "panic") ->
    (match args with
     | [ a ] -> expect ctx f a TStr
     | _ -> err ctx "E0107" sp "`panic` takes 1 argument (a message)"; check_args ctx f args);
    fresh ()
  | _ -> (
    let ct =
      match callee.edesc with
      | EVar _ -> calling := true; Fun.protect ~finally:(fun () -> calling := false) (fun () -> check_expr ctx f callee)
      | _ -> check_expr ctx f callee
    in
    let what, names =
      match callee.edesc with
      | EVar n when not (is_local f n) && Hashtbl.mem param_names n -> (sprintf "function `%s`" n, Ok (Hashtbl.find param_names n))
      | EVar n when not (is_local f n) && Hashtbl.mem foreign_fns n -> ("", Error (sprintf "foreign function `%s` takes its arguments by position" n))
      | EVar n when is_local f n -> ("", Error (sprintf "`%s` is a function value, and function values have no parameter names" n))
      | EVar n when Hashtbl.mem ctx.owners n -> ("", Error "an enum variant takes its payload by position")
      | EField _ -> ("", Error "an enum variant takes its payload by position")
      | _ -> ("", Error "a function value has no parameter names")
    in
    match repr ct with
    | TFn (ps, r) -> (
      (* a constructor's type parameters come from the expected type first *)
      (match (want, callee.edesc) with
       | Some w, (EVar _ | EField _) when (match repr r with TNamed (n, _) -> Hashtbl.mem ctx.enums n | _ -> false) ->
         (try unify r w with Mismatch -> ())
       | _ -> ());
      let defaults =
        match callee.edesc with
        | EVar n when not (is_local f n) -> Option.value ~default:[] (Hashtbl.find_opt param_defaults n)
        | _ -> []
      in
      match order_args ~defaults ctx ~what ~sp names args with
      | None -> check_args ctx f args; r
      | Some args' ->
      (* reordered by labels, or with defaults filled in: the call is rewritten *)
      let labelled = List.exists is_named args || List.length args' <> List.length args in
      let args, written = (args', List.map unlabel args) in
      if List.length ps <> List.length args then begin
        err ctx "E0107" sp
          (sprintf "this function takes %d argument%s but %d %s supplied" (List.length ps)
             (plural (List.length ps)) (List.length args)
             (if List.length args = 1 then "was" else "were"));
        check_args ctx f args
      end
      else begin
        match callee.edesc with
        | EVar n when not (is_local f n) && Hashtbl.mem foreign_fns n ->
          (* a callback may take the call's Foreign first, before what C passes *)
          let ps =
            match ps with
            | TCap Foreign :: _ ->
              List.map2
                (fun (a : expr) p ->
                  match (repr p, a.edesc) with
                  | TFn (cps, r), EVar m when not (is_local f m) -> (
                    match Hashtbl.find_opt ctx.fns m with
                    | Some s when (match s.ps with TCap Foreign :: rest -> List.length rest = List.length cps | _ -> false) ->
                      TFn (TCap Foreign :: cps, r)
                    | _ -> p)
                  | _ -> p)
                args ps
            | _ -> ps
          in
          (match Hashtbl.find_opt param_muts n with
           | Some muts ->
             let names = Option.value ~default:[] (Hashtbl.find_opt foreign_names n) in
             check_fn_args ctx f ~who:n ~csp:callee.espan ~names ~muts args ps
           | None -> List.iter2 (fun a p -> expect ctx f a p) args ps);
          check_callbacks ctx f args ps;
          (* a Foreign narrowed here to other libraries: the call would panic *)
          (match (ps, args, Hashtbl.find_opt foreign_libs n) with
           | TCap Foreign :: _, a :: _, Some lib -> (
             match known_foreign f a with
             | Some s when not (List.mem lib s || List.mem "*" s) ->
               err ctx "E0333" a.espan
                 (sprintf "`%s` calls C library `%s`, but this Foreign grants %s" n lib
                    (if s = [] then "no library" else "only " ^ String.concat ", " (List.map (fun l -> "`" ^ l ^ "`") s)))
                 ~notes:[ "it was narrowed with `only`, so the call would panic; narrow it to the library the function belongs to" ]
             | _ -> ())
           | _ -> ())
        | EVar g when (not (is_local f g)) && Hashtbl.mem ctx.fns g ->
          let names = Option.value ~default:[] (Hashtbl.find_opt param_names g) in
          let muts = Option.value ~default:[] (Hashtbl.find_opt param_muts g) in
          check_fn_args ~passed_to:g ctx f ~who:g ~csp:callee.espan ~names ~muts args ps
        | _ when List.mem true (mut_flags ps) ->
          let who = match callee.edesc with EVar n -> n | _ -> "" in
          check_value_args ctx f ~who ~csp:callee.espan ~names:[] args ps
        | _ -> List.iter2 (fun a p -> expect ctx f a p) args ps
      end;
      mut_overlap ctx written;
      if labelled then begin
        e.edesc <- ECall (callee, args);
        keep_order e written r
      end;
      r)
    | TErr -> check_args ctx f args; TErr
    | TVar _ ->
      let ps = List.map (fun _ -> fresh ()) args and r = fresh () in
      unify_at ctx callee.espan (TFn (ps, r)) ct;
      List.iter2 (fun a p -> expect ctx f a p) args ps;
      r
    | t ->
      err ctx "E0108" callee.espan (sprintf "a value of type `%s` is not a function" (show t));
      check_args ctx f args;
      TErr)

(* A callback passed to C names a top-level function: C calls it with its
   arguments alone, so it has nowhere to keep a closure's captured values. *)
and check_callbacks ctx f args ps =
  List.iter2
    (fun (a : expr) p ->
      match repr p with
      | TFn _ -> (
        match a.edesc with
        | EVar m when not (is_local f m) && (match Hashtbl.find_opt ctx.fns m with Some s -> s.gen = [] | None -> false) -> ()
        | _ ->
          err ctx "E0332" a.espan "a callback to C is a top-level function, passed by its name"
            ~notes:
              [ "C calls it with its arguments alone, so it has nowhere to keep a closure's captured values; pass what it needs through C (most C functions that take a callback also take a pointer for it)" ])
      | _ -> ())
    args ps

and check_field ctx f e recv name nsp =
  match recv.edesc with
  | EVar en when not (is_local f en) && Hashtbl.mem ctx.enums en ->
    let vs = Hashtbl.find ctx.variants en in
    if List.mem_assoc name vs then (deprecated_use ctx ~what:name ~key:(en ^ "." ^ name) nsp; ctor_ty ctx en name nsp)
    else begin
      did_you_mean ctx "E0104" nsp (sprintf "enum `%s` has no variant `%s`" en name) name (List.map fst vs);
      TErr
    end
  | _ -> field_of ctx f e recv (check_expr ctx f recv) name nsp

(* `recv.name` where [recv] is checked and has type [t]. *)
and field_of ctx f e recv t name nsp =
    let arity = method_arity ~file:nsp.file ctx t name in
    match repr t with
    | TNamed (n, _) as rt when Hashtbl.mem ctx.sfields n && (match promote ctx ~file:nsp.file ~fields:true n name with Embed.Path _ | Embed.Ambiguous _ -> true | _ -> false) -> (
      (* promoted from an embedded struct: `admin.name` is `admin.User.name` *)
      match promote ctx ~file:nsp.file ~fields:true n name with
      | Embed.Path (path, _) ->
        let r, rt' = embed_path ctx recv rt path in
        e.edesc <- EField (r, name, nsp);
        field_of ctx f e r rt' name nsp
      | Embed.Ambiguous ps -> ambiguous ctx nsp n name ps; TErr
      | _ -> TErr)
    | TNamed (n, args) when Hashtbl.mem ctx.sfields n && not (List.mem_assoc name (shown_fields ctx n nsp.file (struct_fields ctx n args))) && arity <> None ->
      method_value ctx f e recv t name nsp (Option.get arity)
    | TNamed (n, args) when Hashtbl.mem ctx.sfields n -> (
      let all = struct_fields ctx n args in
      let fs = shown_fields ctx n nsp.file all in
      match List.assoc_opt name fs with
      | Some ft -> deprecated_use ctx ~what:name ~key:(n ^ "." ^ name) nsp; ft
      | None when mut_method ctx t name nsp.file -> mut_value ctx name nsp
      | None when hidden_use ctx n name ~fields:true nsp -> Option.value ~default:TErr (List.assoc_opt name all)
      | None ->
        let notes = if Hashtbl.mem ctx.fns (n ^ "::" ^ name) then [ sprintf "`%s` is a method; call it with parentheses: `.%s()`" name name ] else [] in
        did_you_mean ctx ~notes "E0103" nsp (sprintf "struct `%s` has no field `%s`" n name) name (List.map fst fs);
        TErr)
    | TCap Root when (not (List.mem_assoc name root_fields)) && arity <> None -> method_value ctx f e recv t name nsp (Option.get arity)
    | TCap Root -> (
      match List.assoc_opt name root_fields with
      | Some ft -> ft
      | None ->
        did_you_mean ctx "E0103" nsp (sprintf "`Root` has no field `%s`" name) name (List.map fst root_fields);
        TErr)
    | TErr -> TErr
    | TVar _ ->
      err ctx "E0207" recv.espan "the type of this value is not known here; add a type annotation";
      TErr
    | _ when arity <> None -> method_value ctx f e recv t name nsp (Option.get arity)
    | _ when mut_method ctx t name nsp.file -> mut_value ctx name nsp
    | t ->
      let notes =
        if List.mem_assoc name (methods t) then [ sprintf "`%s` changes its receiver in place, so it cannot be a value; call it as `%s(...)`" name name ] else []
      in
      err ctx ~notes "E0103" nsp (sprintf "`%s` has no field `%s`" (show t) name);
      TErr

(* How many arguments (besides the receiver) method [name] of a value of
   type [t] takes, if it has one that can be used as a value. *)
and method_arity ?(file = "") ctx t name =
  if mut_method ctx t name file then None
  else
  match builtin_method ctx t name file with
  | Some key -> Some (List.length (Hashtbl.find ctx.fns key).ps - 1)
  | None ->
  match repr t with
  | TNamed (n, _) when Hashtbl.mem ctx.fns (n ^ "::" ^ name) && builtin_tname t = None -> Some (List.length (Hashtbl.find ctx.fns (n ^ "::" ^ name)).ps - 1)
  | TDyn (i, a) -> Option.map (fun (ps, _) -> List.length ps) (List.assoc_opt name (iface_methods (i, a)))
  | TParam g -> List.find_map (fun b -> Option.map (fun (ps, _) -> List.length ps) (List.assoc_opt name (iface_methods b))) (bounds_of g)
  | t when mutator name t -> None (* they change the receiver *)
  | t -> Option.map (fun mk -> List.length (fst (mk ()))) (List.assoc_opt name (methods t))

(* Whether method [name] of a value of type [t] takes `mut self`: it can
   only be called, since as a value it would change a copy. *)
and mut_method ctx t name file =
  match builtin_method ctx t name file with
  | Some key -> mut_self key
  | None -> (
    match repr t with
    | TNamed (n, _) when builtin_tname t = None -> mut_self (n ^ "::" ^ name)
    | TDyn (i, a) -> List.mem_assoc name (iface_methods (i, a)) && iface_takes_mut_self i name
    | TParam g ->
      (match List.find_opt (fun b -> List.mem_assoc name (iface_methods b)) (bounds_of g) with
       | Some (i, _) -> iface_takes_mut_self i name
       | None -> false)
    | _ -> false)

(* Which of the parameters (after `self`) of method [name] of a value of
   type [t] are `mut`, in order. *)
and method_muts ctx t name file =
  let of_key key = match Hashtbl.find_opt param_muts key with Some (_ :: ms) -> ms | _ -> [] in
  let of_iface ms = match List.assoc_opt name ms with Some (ps, _) -> mut_flags ps | None -> [] in
  match builtin_method ctx t name file with
  | Some key -> of_key key
  | None -> (
    match repr t with
    | TNamed (n, _) when builtin_tname t = None -> of_key (n ^ "::" ^ name)
    | TDyn (i, a) -> of_iface (iface_methods (i, a))
    | TParam g -> (match List.find_opt (fun b -> List.mem_assoc name (iface_methods b)) (bounds_of g) with Some b -> of_iface (iface_methods b) | None -> [])
    | _ -> [])

and mut_value ctx name nsp =
  err ctx "E0215" nsp (sprintf "`%s` takes `mut self`, so it can only be called, not used as a value" name)
    ~notes:[ sprintf "a `mut` argument is a place, which only a direct call can pass: call `.%s(...)` on the value" name ];
  TErr

(* `x.name` without a call, where `name` is a method: a closure that calls it
   on the value `x` had when the expression ran, as if written
   `{ let $recv = x; |a, b| $recv.name(a, b) }`. The rewritten tree is what
   both backends see; [recv] is already checked. *)
and method_value ctx f e recv rt name nsp arity =
  let sp = e.espan in
  let mk d = { edesc = d; espan = sp; ety = TErr; einst = []; ecallee = None } in
  (* a `mut` parameter of the method is one of the closure's, passed on as
     `mut`; its type, `mut _`, is the method's *)
  let muts = method_muts ctx rt name nsp.file in
  let is_mut i = Option.value ~default:false (List.nth_opt muts i) in
  let hole = { tdesc = TyMut { tdesc = TyName ("_", []); tspan = sp }; tspan = sp } in
  let params = List.init arity (fun i -> ("$a" ^ string_of_int i, (if is_mut i then Some hole else None), sp)) in
  let call =
    mk (EMethod (mk (EVar "$recv"), name, nsp, List.mapi (fun i (n, _, _) -> if is_mut i then mk (EMut (mk (EVar n))) else mk (EVar n)) params))
  in
  let clo = mk (EClosure (params, call)) in
  e.edesc <- EBlock { stmts = [ { sdesc = SLet (false, "$recv", recv.espan, None, recv); sspan = sp } ]; tail = Some clo; bspan = sp };
  push f;
  bind f "$recv" { vty = rt; vmut = false; vspan = recv.espan; vkind = KLet };
  let t = check_expr ctx f clo in
  pop f;
  t

(* The method [name] that file [file] added to built-in type [t], if any. *)
and builtin_method ctx t name file =
  match builtin_tname t with
  | None -> None
  | Some tn ->
    let suffix = tn ^ "::" ^ name in
    let own =
      List.find_opt
        (fun k -> match Hashtbl.find_opt method_owner k with Some (_, fl) -> fl = file | None -> false)
        (methods_named ctx suffix)
    in
    (* the built-in methods written in Limen (std/methods.lmn) *)
    if own = None && Hashtbl.mem ctx.fns suffix
       && (match Hashtbl.find_opt method_owner suffix with Some (_, fl) -> fl = Prelude.methods_file | None -> false)
    then (Hashtbl.replace used_methods suffix (); methods_here := suffix :: !methods_here; Some suffix)
    else own

and check_method ctx f e recv name nsp args =
  match recv.edesc with
  | EVar g when (match lookup f g with Some (v, _) -> v.vkind = KGroup | None -> false) -> (
    let v, crossed = Option.get (lookup f g) in
    recv.ety <- v.vty;
    let t = match repr v.vty with TGroup t -> t | _ -> TErr in
    if crossed then
      err ctx "E0310" recv.espan (sprintf "cannot spawn into `%s` from inside a closure" g)
        ~notes:[ "call `go` directly in the group's body" ];
    match (name, args) with
    | ("go" | "#go"), [ a ] ->
      (* a task that returns () runs for its effect and adds no item to the
         group's list (the backends see it as `#go`); the others share one type *)
      let r = fresh () in
      expect ctx f a (TFn ([], r));
      (match repr r with
       | TUnit -> e.edesc <- EMethod (recv, "#go", nsp, args)
       | _ -> unify_at ctx a.espan t r);
      TUnit
    | ("go" | "#go"), _ -> err ctx "E0107" nsp "`go` takes 1 argument, a closure with no parameters"; check_args ctx f args; TUnit
    | _ ->
      err ctx "E0105" nsp (sprintf "a group handle only has `go`, not `%s`" name);
      check_args ctx f args;
      TErr)
  | _ -> check_method_value ctx f e recv name nsp args

(* [rt]: the receiver's type, when [recv] is already checked *)
(* `{v:spec}` (src/fmtspec.ml): [v] is checked, the spec checked against its
   type, and [x] becomes the call that formats it, `$fmt_pad(text, ...)`,
   whose text is `$fmt_radix(n, ...)` for an integer kind, `$fmt_float(x,
   ...)` for a precision or `%`, and else `"{v}"`. *)
and check_spec ctx f x v ssp spec =
  let t = check_expr ctx f v in
  let rt = repr t in
  let cls = match rt with TInt | TFixed _ -> Fmtspec.Integer | TFloat | TFloat32 -> Fmtspec.Floating | _ -> Fmtspec.Other in
  let mk d ty = { edesc = d; espan = ssp; ety = ty; einst = []; ecallee = None } in
  let str s = mk (EStr [ SPLit s ]) TStr and int n = mk (EInt (Int64.of_int n)) TInt and bool b = mk (EBool b) TBool in
  let call name args =
    (* a built-in function written in Limen is checked once something calls it *)
    Hashtbl.replace used_methods name ();
    methods_here := name :: !methods_here;
    mk (ECall (mk (EVar name) (TFn (List.map (fun a -> a.ety) args, TStr)), args)) TStr
  in
  (* the value as an Int or a Float, through `to_int()` or `to_float()` *)
  let conv want name =
    if rt = want then v
    else
      let m = mk (EMethod (v, name, ssp, [])) want in
      m.ety <- check_method_value ~rt:t ctx f m v name ssp [];
      m
  in
  (match Fmtspec.parse spec with
   | Error _ -> x.edesc <- v.edesc (* the parser refused it already *)
   | Ok sp -> (
     match (rt, Fmtspec.refusal sp cls) with
     | TErr, _ -> ()
     | _, Some what ->
       err ctx "E0150" ssp
         (let part = Fmtspec.part sp cls in
          let lead = if part = "`" ^ spec ^ "`" then "" else part ^ " in " in
          sprintf "%sformat spec `%s` needs %s, but this value is `%s`" lead spec what (show t))
         ~notes:[ Fmtspec.forms ]
     | _, None ->
       let text =
         if sp.kind = "%" || sp.prec <> None then call "$fmt_float" [ conv TFloat "to_float"; int (Option.value ~default:0 sp.prec); bool (sp.kind = "%") ]
         else if sp.kind <> "" then
           call "$fmt_radix" [ conv TInt "to_int"; bool (match rt with TFixed (false, _) -> true | _ -> false); str sp.kind ]
         else (
           (match refused printing t with
            | Some Itself -> err ctx "E0201" v.espan (sprintf "cannot interpolate a value of type `%s`" (show t))
            | Some (Inside u) ->
              err ctx "E0201" v.espan (sprintf "cannot interpolate a value of type `%s`" (show t))
                ~notes:[ sprintf "`%s` holds `%s`, which cannot be interpolated" (show t) (show u) ]
            | None -> ());
           mk (EStr [ SPExpr v ]) TStr)
       in
       let every = if sp.kind = "" || sp.kind = "%" then 3 else 4 in
       x.edesc <-
         (call "$fmt_pad"
            [ text; bool (cls <> Fmtspec.Other); bool sp.plus; str sp.sep; int every; bool sp.zero; str sp.fill; str sp.align; int sp.width ])
           .edesc));
  x.ety <- TStr

and check_method_value ?rt ctx f e recv name nsp args =
  let rt =
    match (rt, recv.edesc) with
    | Some t, _ -> repr t
    | None, EMut x ->
      (* checked again: a table test's cases share one body, so the receiver
         of a `mut self` method is already wrapped by the first check *)
      let t = check_expr ctx f x in
      recv.ety <- t;
      repr t
    | None, _ -> repr (check_expr ctx f recv)
  in
  (* a method declared on a refined type, `fn privileged(self: Port)`;
     otherwise a refined value has its base's methods *)
  let own_refined = match rt with TRefined (n, _) when Hashtbl.mem ctx.fns (n ^ "::" ^ name) -> Some (n ^ "::" ^ name) | _ -> None in
  let rt = if own_refined <> None then rt else unrefined rt in
  let name =
    match rt with
    | TNamed ("Result", _) when name = "map_err" ->
      (* the old name still works, with a warning and a fix that renames it *)
      ctx.diags <-
        Diag.make ~severity:Diag.Warning "W0001" nsp "`map_err` is now called `map_error`"
          ~fix:{ Diag.fmsg = "rename it to `map_error`"; edits = [ { Diag.at = nsp; replacement = "map_error" } ] }
        :: ctx.diags;
      (match e.edesc with EMethod (r, _, sp, a) -> e.edesc <- EMethod (r, "map_error", sp, a) | _ -> ());
      "map_error"
    | _ -> name
  in
  match rt with
  | TErr -> check_args ctx f args; TErr
  | TVar _ ->
    err ctx "E0207" recv.espan "the type of this value is not known here; add a type annotation";
    check_args ctx f args;
    TErr
  | (TDyn _ | TParam _) when (match rt with TDyn ("Iter", _) -> builtin_method ctx rt name nsp.file = None | _ -> true) -> (
    (* `x.m(...)` where `x: T` and `T` is bounded by interfaces that declare
       `m`, or `x: dyn I` *)
    let g, bs =
      match rt with
      | TDyn (i, a) -> ("dyn " ^ show_bound (i, a), [ (i, a) ])
      | TParam g -> (g, bounds_of g)
      | _ -> ("", [])
    in
    let found = List.find_map (fun ((bi, _) as b) -> Option.map (fun m -> (bi, m)) (List.assoc_opt name (iface_methods b))) bs in
    match found with
    | Some (b, (ps, r)) -> (
      (match (rt, List.find_opt (fun (bi, _) -> bi = b) bs) with
       | TParam _, Some (_, bargs) when Hashtbl.mem ctx.fns (default_of b name) ->
         Hashtbl.replace default_calls nsp (b, bargs);
         defaults_here := (nsp, (b, bargs)) :: !defaults_here
       | _ -> ());
      (match List.find_opt (fun (bi, _) -> bi = b) bs with
       | Some (_, bargs) when Hashtbl.mem ctx.fns (via_of b name) && not (in_via !cur_fn) ->
         Hashtbl.replace iface_calls nsp (b, bargs);
         ifaces_here := (nsp, (b, bargs)) :: !ifaces_here
       | _ -> ());
      (* which method runs is known only once `T` is: E0118 links this
         call to every method of that name (see [dispatch_mark]) *)
      (match rt with TParam _ -> uses_here := (nsp, dispatch_mark ^ name, [ ("self", rt) ]) :: !uses_here | _ -> ());
      let names = Option.to_result ~none:"" (Hashtbl.find_opt param_names (b ^ "::" ^ name)) in
      (* `mut self`: the receiver is a place the caller may change *)
      mut_receiver_if ctx f (iface_takes_mut_self b name) recv;
      match order_args ctx ~what:(sprintf "method `%s`" name) ~sp:nsp names args with
      | None -> check_args ctx f args; r
      | Some args' ->
      let labelled = List.exists is_named args in
      let args, written = (args', recv :: List.map unlabel args) in
      if List.length ps <> List.length args then begin
        err ctx "E0107" nsp
          (sprintf "method `%s` takes %d argument%s besides `self`, but %d %s supplied" name (List.length ps)
             (plural (List.length ps)) (List.length args) (if List.length args = 1 then "was" else "were"));
        check_args ctx f args
      end
      else check_value_args ctx f ~who:name ~csp:nsp ~names:(Result.value ~default:[] names) args ps;
      mut_overlap ctx written;
      if labelled then begin
        e.edesc <- EMethod (recv, name, nsp, args);
        keep_order e written r
      end;
      r)
    | None ->
      let declared = List.concat_map (fun b -> List.map fst (iface_methods b)) bs in
      let notes =
        if bs = [] then [ sprintf "`%s` is a type parameter with no bounds; add one, as in `[%s: Interface]`, whose interface declares `fn %s(self, ...)`" g g name ]
        else [ sprintf "the bounds of `%s` (%s) declare: %s" g (String.concat ", " (List.map show_bound bs)) (if declared = [] then "nothing" else String.concat ", " declared) ]
      in
      did_you_mean ctx ~notes "E0105" nsp (sprintf "no method `%s` on `%s`" name g) name declared;
      check_args ctx f args;
      TErr)
  | _ when own_refined <> None || builtin_method ctx rt name nsp.file <> None -> (
    (* a method this file added to a built-in type: rewritten to a plain call
       of `Str::name` (or `mod.Str::name`), receiver first; a refined type's
       own method too, since lowering sees only its base *)
    let key = match own_refined with Some k -> k | None -> Option.get (builtin_method ctx rt name nsp.file) in
    (match (own_refined, rt) with
     | Some _, TRefined (n, _) -> (
       deprecated_use ctx ~what:name ~key nsp;
       match Hashtbl.find_opt method_owner key with
       | Some (false, file) when file <> nsp.file ->
         err ctx "E0402" nsp (sprintf "method `%s` is private to the module that defines `%s`" name n)
           ~notes:[ sprintf "mark it `pub fn` in %s to use it here" file ]
       | _ -> ())
     | _ -> ());
    let env, t = instantiate (Hashtbl.find ctx.fns key) in
    add_bounds key env nsp;
    match t with
    | TFn (p0 :: ps, r) -> (
      unify_at ctx recv.espan p0 rt;
      mut_receiver ctx f key recv;
      match order_args ~defaults:(method_defaults key) ctx ~what:(sprintf "method `%s`" name) ~sp:nsp (method_params key) args with
      | None -> check_args ctx f args; r
      | Some args' ->
      let labelled = List.exists is_named args || List.length args' <> List.length args in
      let args, written = (args', recv :: List.map unlabel args) in
      if List.length ps <> List.length args then begin
        err ctx "E0107" nsp
          (sprintf "method `%s` takes %d argument%s besides `self`, but %d %s supplied" name (List.length ps)
             (plural (List.length ps)) (List.length args) (if List.length args = 1 then "was" else "were"));
        check_args ctx f args
      end
      else check_method_args ctx f key name nsp args ps;
      mut_overlap ctx written;
      e.edesc <- ECall ({ edesc = EVar key; espan = nsp; ety = t; einst = env; ecallee = None }, recv :: args);
      if labelled then keep_order e written r;
      r)
    | _ -> check_args ctx f args; TErr)
  | TNamed (n, _) when Hashtbl.mem ctx.sfields n && (match promote ctx ~file:nsp.file ~fields:false n name with Embed.Path _ | Embed.Ambiguous _ -> true | _ -> false) -> (
    (* promoted from an embedded struct: `admin.greet()` is `admin.User.greet()` *)
    match promote ctx ~file:nsp.file ~fields:false n name with
    | Embed.Path (path, _) ->
      let r, rt' = embed_path ctx recv rt path in
      e.edesc <- EMethod (r, name, nsp, args);
      check_method_value ~rt:rt' ctx f e r name nsp args
    | Embed.Ambiguous ps -> ambiguous ctx nsp n name ps; check_args ctx f args; TErr
    | _ -> check_args ctx f args; TErr)
  | TNamed (n, _) when Hashtbl.mem ctx.sfields n && (not (own_method ctx n name)) && hidden_use ctx n name ~fields:false nsp -> check_args ctx f args; TErr
  | TNamed (n, _) when Hashtbl.mem ctx.fns (n ^ "::" ^ name) && builtin_tname rt = None -> (
    (* a method: `fn name(self: T, ...)`, called with the receiver first *)
    deprecated_use ctx ~what:name ~key:(n ^ "::" ^ name) nsp;
    let env, t = instantiate (Hashtbl.find ctx.fns (n ^ "::" ^ name)) in
    e.einst <- env;
    add_bounds (n ^ "::" ^ name) env nsp;
    (match Hashtbl.find_opt method_owner (n ^ "::" ^ name) with
     | Some (false, file) when file <> nsp.file ->
       err ctx "E0402" nsp (sprintf "method `%s` is private to the module that defines `%s`" name n)
         ~notes:[ sprintf "mark it `pub fn` in %s to use it here" file ]
     | _ -> ());
    match t with
    | TFn (p0 :: ps, r) -> (
      unify_at ctx recv.espan p0 rt;
      mut_receiver ctx f (n ^ "::" ^ name) recv;
      match
        order_args ~defaults:(method_defaults (n ^ "::" ^ name)) ctx ~what:(sprintf "method `%s`" name) ~sp:nsp
          (method_params (n ^ "::" ^ name)) args
      with
      | None -> check_args ctx f args; r
      | Some args' ->
      let labelled = List.exists is_named args || List.length args' <> List.length args in
      let args, written = (args', recv :: List.map unlabel args) in
      if List.length ps <> List.length args then begin
        err ctx "E0107" nsp
          (sprintf "method `%s` takes %d argument%s besides `self`, but %d %s supplied" name (List.length ps)
             (plural (List.length ps)) (List.length args) (if List.length args = 1 then "was" else "were"));
        check_args ctx f args
      end
      else check_method_args ctx f (n ^ "::" ^ name) name nsp args ps;
      mut_overlap ctx written;
      if labelled then begin
        e.edesc <- EMethod (recv, name, nsp, args);
        keep_order e written r
      end;
      r)
    | _ -> check_args ctx f args; TErr)
  | _ -> (
    let ms = methods rt in
    match List.assoc_opt name ms with
    | None when name = "unwrap_or" && (match rt with TNamed (("Option" | "Result"), _) -> true | _ -> false) ->
      (* `x.unwrap_or(d)` is written `x ?? d` *)
      let fix =
        match args with
        | [ d ] ->
          let src = Option.value ~default:"" (Source.text recv.espan.file) in
          let text (sp : Span.t) = if sp.hi <= String.length src then String.sub src sp.lo (sp.hi - sp.lo) else "" in
          (* parenthesize where `??` would bind differently from the method call *)
          let simple (x : expr) = match x.edesc with EBin _ | EIf _ | EMatch _ | EClosure _ -> false | _ -> true in
          let dflt = if simple d then text d.espan else "(" ^ text d.espan ^ ")" in
          let recv_t = if simple recv then text recv.espan else "(" ^ text recv.espan ^ ")" in
          let next = if e.espan.hi < String.length src then src.[e.espan.hi] else ' ' in
          let prev = if recv.espan.lo > 0 then src.[recv.espan.lo - 1] else ' ' in
          let core = recv_t ^ " ?? " ^ dflt in
          let core = if next = '.' || next = '[' || next = '?' || prev = '-' || prev = '!' then "(" ^ core ^ ")" else core in
          Some { Diag.fmsg = "write it with `??`"; edits = [ { Diag.at = Span.merge recv.espan e.espan; replacement = core } ] }
        | _ -> None
      in
      err ctx ?fix "E0105" nsp "there is no `unwrap_or`; write `value ?? default`"
        ~notes:[ "`??` gives the value inside a `Some` or `Ok`, or the default otherwise, evaluating the default only then" ];
      check_args ctx f args;
      TErr
    | None when name = "and_then" && (match rt with TNamed (("Option" | "Result"), _) -> true | _ -> false) ->
      (* the same operation is called `flat_map` here, as on lists *)
      let fix = { Diag.fmsg = "rename it to `flat_map`"; edits = [ { Diag.at = nsp; replacement = "flat_map" } ] } in
      err ctx ~fix "E0105" nsp "there is no `and_then`; it is called `flat_map`, as on lists"
        ~notes:[ "`x.flat_map(f)` passes the value inside a `Some` or `Ok` to `f`, which returns an Option or Result itself" ];
      check_args ctx f args;
      TErr
    | None ->
      let field_recv () =
        let src = Option.value ~default:"" (Source.text recv.espan.file) in
        if recv.espan.hi <= String.length src then String.sub src recv.espan.lo (recv.espan.hi - recv.espan.lo) else "h"
      in
      let held_field =
        match rt with
        | TNamed (n, _) when Hashtbl.mem ctx.sfields n -> (match List.assoc_opt name (shown_fields ctx n nsp.file (Hashtbl.find ctx.sfields n)) with Some ft -> has_fn ft | None -> false)
        | _ -> false
      in
      let notes =
        match rt with
        | TNamed (n, _) when Hashtbl.mem ctx.sfields n && List.mem_assoc name (shown_fields ctx n nsp.file (Hashtbl.find ctx.sfields n)) ->
          if has_fn (List.assoc name (Hashtbl.find ctx.sfields n)) then
            [ sprintf "`%s` is a field holding a function; call it as `(%s.%s)(...)`" name (field_recv ()) name ]
          else [ sprintf "`%s` is a field; access it without parentheses" name ]
        | TCap Root when List.mem_assoc name root_fields ->
          [ sprintf "`%s` is a field of `Root`; write `root.%s`" name name ]
        | TCap Clock when name = "after" ->
          [ "`clock.after(ms)` is a timeout: use it as a `select` arm, `clock.after(ms) => ...`, or as a group deadline, `group g until clock.after(ms) { ... }`";
            "to wait, call `clock.sleep(ms)`" ]
        | TNamed (n, _) when ms = [] -> (
          match user_methods ctx n with
          | [] -> [ sprintf "`%s` has no methods; define one as `fn %s(self: %s) { ... }`" n name n ]
          | us -> [ sprintf "`%s` has: %s" n (String.concat ", " us) ])
        | _ -> []
      in
      let notes =
        if ms <> [] && suggest name (List.map fst ms) = None then
          notes @ [ sprintf "`%s` has: %s" (show rt) (String.concat ", " (List.sort_uniq compare (List.map fst ms @ match builtin_tname rt with Some tn -> Prelude.method_names tn | None -> []))) ]
        else notes
      in
      if held_field then
        err ctx "E0105" nsp (sprintf "no method `%s` on type `%s`" name (show rt)) ~notes
          ~fix:{ Diag.fmsg = "call the field with brackets"; edits = [ { Diag.at = Span.merge recv.espan nsp; replacement = sprintf "(%s.%s)" (field_recv ()) name } ] }
      else
      did_you_mean ctx ~notes "E0105" nsp
        (sprintf "no method `%s` on type `%s`" name (show rt))
        name (List.map fst ms @ (match rt with TNamed (n, _) -> user_methods ctx n | _ -> [])
              @ match builtin_tname rt with Some tn -> Prelude.method_names tn | None -> []);
      check_args ctx f args;
      TErr
    | Some mk ->
      (match waits rt name with
       | Some what when !no_wait > 0 -> update_waits ctx nsp (sprintf "`%s` on `%s` %s" name (show rt) what)
       | _ -> ());
      let ps, r = mk () in
      (match (name, rt) with
       | "join", TList a -> unify_at ctx recv.espan TStr a
       | "sum", TList a -> unify_at ctx recv.espan TInt a
       | _ when mutator name rt -> check_place ctx f recv
       | _ -> ());
      if List.length ps <> List.length args then begin
        err ctx "E0107" nsp
          (sprintf "`%s` takes %d argument%s but %d %s supplied" name (List.length ps)
             (plural (List.length ps)) (List.length args)
             (if List.length args = 1 then "was" else "were"));
        check_args ctx f args
      end
      else
        List.iter2
          (fun a p ->
            match (name, rt, a.edesc) with
            | "update", TShared _, EClosure _ ->
              (* the function runs holding the lock: it must not wait *)
              incr no_wait;
              Fun.protect ~finally:(fun () -> decr no_wait) (fun () -> expect ctx f a p)
            | _ -> expect ctx f a p)
          args ps;
      (match (name, rt) with
       | _ when mutator name rt -> mut_overlap ctx ~changed:recv args
       | _ -> ());
      (match (name, rt) with
       | "sort", TList a -> (
         match unordered ctx a with
         | None -> ()
         | Some _ when held (repr a) <> None -> refuse_compare ctx nsp "sort" a
         | Some t ->
           let shown = match fn_via a with Some p -> sprintf "`%s` (it holds a function through `%s`)" (show (repr a)) p | None -> sprintf "`%s`" (show t) in
           err ctx "E0201" nsp (sprintf "`List[%s]` cannot be sorted: %s has no order" (show a) shown)
             ~notes:[ "numbers, strings, Bool, and lists, tuples, structs and enums of them are ordered; to sort by a key use `xs.sort_by(key)`, for another order `list.sort_by(xs, less)`" ])
       | "contains", (TList a | TArray (a, _)) -> compared := (nsp, a, "contains") :: !compared
       | "choose", TSimd (TBool, n) -> (
         match repr r with
         | TSimd (_, k) when same_lanes k n -> ()
         | TErr -> ()
         | t -> err ctx "E0201" nsp (sprintf "`choose` picks between two `Simd`s of %s lanes, found `%s`" (show n) (show t)))
       | ("shuffle" | "shuffle_with"), TSimd (l, n) -> (
         (* the result's lanes, then the indices that are written as numbers *)
         let idx = List.nth args (List.length args - 1) in
         (match repr r with
          | TSimd (_, k) when same_lanes k n -> ()
          | TSimd (_, k) -> (match simd_unfit l k with Some (msg, notes) -> err ctx "E0201" idx.espan msg ~notes | None -> ())
          | _ -> ());
         match (repr n, idx.edesc) with
         | TLen n, EList es ->
           let top = if name = "shuffle" then n else 2 * n in
           List.iter
             (fun (x : expr) ->
               let v = match x.edesc with EInt v -> Some v | EUn (Neg, { edesc = EInt v; _ }) -> Some (Int64.neg v) | _ -> None in
               match v with
               | Some v when Int64.compare v 0L < 0 || Int64.compare v (Int64.of_int top) >= 0 ->
                 err ctx "E0201" x.espan
                   (if name = "shuffle" then sprintf "lane %Ld is out of range for a `Simd` of %d lanes" v n
                    else sprintf "lane %Ld is out of range: `shuffle_with` picks from 0 to %d, the lanes of both" v (top - 1))
               | _ -> ())
             es
         | _ -> ())
       | name, TSimd (_, n) when List.mem_assoc name simd_conversions -> (
         match simd_unfit (List.assoc name simd_conversions) n with Some (msg, notes) -> err ctx "E0201" nsp msg ~notes | None -> ())
       | "put_simd", TBytes -> (
         match List.map (fun (a : expr) -> repr a.ety) args with
         | [ _; (TSimd _ | TErr) ] -> ()
         | [ _; t ] -> err ctx "E0201" (List.nth args 1).espan (sprintf "`put_simd` writes a `Simd`, found `%s`" (show t))
         | _ -> ())
       (* on a list, the number of lanes must be known to write them *)
       | "put_simd", TList _ -> (
         match List.map (fun (a : expr) -> repr a.ety) args with
         | [ _; TSimd (_, n) ] when (match repr n with TVar _ -> true | _ -> false) ->
           err ctx "E0207" (List.nth args 1).espan "`put_simd` writes a `Simd` whose number of lanes is not known here; say it: `let v: Simd[Int, 4] = splat(1)`"
         | _ -> ())
       | _ -> ());
      r)

and check_place ctx f e =
  match e.edesc with
  | EVar n -> (
    match lookup f n with
    | Some (_, true) ->
      err ctx "E0205" e.espan (sprintf "cannot modify `%s` inside a closure" n)
        ~notes:[ "closures capture variables by value; return the new value from the closure instead" ]
    | Some (v, false) when not v.vmut -> (
      match v.vkind with
      | KLet ->
        err ctx "E0205" e.espan
          (sprintf "cannot modify `%s`, it is not declared `mut`" n)
          ~fix:
            { Diag.fmsg = sprintf "declare it as `let mut %s`" n;
              edits = [ { Diag.at = Span.at_start v.vspan; replacement = "mut " } ] }
      | KParam ->
        err ctx "E0205" e.espan (sprintf "cannot modify parameter `%s`" n)
          ~notes:[ sprintf "parameters are immutable; declare it `mut %s` to change the caller's value, or make a copy with `let mut %s = %s`" n n n ]
      | KPat -> err ctx "E0205" e.espan (sprintf "cannot modify `%s`, pattern and loop bindings are immutable" n)
      | KGroup -> err ctx "E0310" e.espan (sprintf "`%s` is a group handle; the only thing you can do with it is `%s.go(...)`" n n))
    | Some _ -> ()
    | None -> err ctx "E0209" e.espan "this cannot be assigned to")
  | EField (r, _, _) | EIndex (r, _) -> check_place ctx f r
  | _ -> err ctx "E0209" e.espan "only variables, fields and list elements can be assigned to"

(* What cannot be changed in place even though it is a place: the target
   of an assignment ([assign]) or a `mut` argument, after it is checked. A
   byte of Bytes is assigned to, but is not a place to pass. [was]: what was
   written, which checking rewrites when it names a method: a private field
   may have the same name, and is what was meant. *)
and check_target ?(assign = false) ~was ctx _f (lhs : expr) =
  match lhs.edesc with
  | EBlock _ ->
    let private_ =
      match was with
      | EField (r, name, nsp) -> (
        match repr r.ety with
        | TNamed (n, _) when Hashtbl.mem ctx.sfields n -> hidden_use ctx n name ~fields:true nsp
        | _ -> false)
      | _ -> false
    in
    if not private_ then err ctx "E0209" lhs.espan "a method cannot be assigned to"
  | EIndex (b, _) when repr b.ety = TBytes && not assign ->
    err ctx "E0209" lhs.espan "a byte of `Bytes` cannot be passed as `mut`"
      ~notes:[ "assign it instead: `b[i] = x`" ]
  | EIndex (b, _) when (match repr b.ety with TSimd _ -> true | _ -> false) ->
    err ctx "E0209" lhs.espan "a lane of a `Simd` cannot be changed on its own"
      ~notes:[ "make a new one: `mask.choose(splat(x), v)` puts x where the mask is true" ]
  | _ -> ()

(* The arguments of a call to a function or method declared with `fn`, in
   parameter order, checked against its parameter types [ps]: a `mut`
   parameter takes a `mut` place, and only it does. [who] names the callee,
   written at [csp]; [names] and [muts] are its parameters' names and which
   of them are `mut`. *)
and check_fn_args ?passed_to ctx f ~who ~csp ~names ~muts args ps =
  let nth l k d = Option.value ~default:d (List.nth_opt l k) in
  (* the callee as the messages name it: a function value written as
     anything but a name is "this function" *)
  let callee = if who = "" then "this function" else sprintf "`%s`" who in
  List.iteri
    (fun k ((a : expr), p) ->
      let pn = match nth names k "" with "" -> ordinal_param k | n -> sprintf "its parameter `%s`" n in
      match (a.edesc, nth muts k false) with
      | EMut x, true -> check_mut_arg ctx f a x p
      | EMut x, false ->
        err ctx "E0213" a.espan
          (sprintf "%s does not change %s, so the argument is written without `mut`" callee pn)
          ~fix:(remove_mut a x);
        expect ctx f x p;
        a.ety <- p
      | _, m ->
        if m then begin
          (* a value piped in starts before the callee *)
          let piped = a.espan.lo < csp.Span.lo in
          let place = match a.edesc with EVar _ | EField _ | EIndex _ -> true | _ -> false in
          let fix =
            if place && not piped then
              Some { Diag.fmsg = "add `mut`"; edits = [ { Diag.at = Span.at_start a.espan; replacement = "mut " } ] }
            else None
          in
          let notes =
            if piped && who <> "" then
              [ sprintf "a value piped with `|>` cannot be passed as `mut`; call `%s(mut %s)`" who (if place then source_of a.espan else "x") ]
            else []
          in
          err ctx ?fix ~notes "E0213" a.espan
            (sprintf "%s changes %s, so the argument must be written with `mut`" callee pn)
        end;
        (* a function parameter passed on: pure if the callee is, there *)
        (match (passed_to, a.edesc) with Some g, EVar _ -> arg_of := Some (g, k) | _ -> ());
        Fun.protect ~finally:(fun () -> arg_of := None) (fun () -> expect ctx f a p))
    (List.combine args ps)

(* The arguments of a call to a function value, a closure, or a method of
   an interface: [ps] is the callee's type, whose `mut` parameters are
   `TMut`. *)
and check_value_args ctx f ~who ~csp ~names args ps =
  check_fn_args ctx f ~who ~csp ~names ~muts:(mut_flags ps) args (unmut ps)

(* A method's arguments after the receiver; [key] is `Type::name`. *)
and check_method_args ctx f key name nsp args ps =
  let names = match method_params key with Ok ns -> ns | Error _ -> [] in
  let muts = match Hashtbl.find_opt param_muts key with Some (_ :: ms) -> ms | _ -> [] in
  check_fn_args ctx f ~who:name ~csp:nsp ~names ~muts args ps

(* `mut x` for a `mut` parameter: [x] is a place the caller may change,
   of exactly the parameter's type (no conversion makes a place). *)
and check_mut_arg ctx f (a : expr) (x : expr) p =
  check_place ctx f x;
  let was = x.edesc in
  let t = check_expr ctx f x in
  check_target ~was ctx f x;
  (try unify p t
   with Mismatch ->
     err ctx "E0201" x.espan
       (sprintf "a `mut` argument must have exactly the parameter's type: expected `%s`, found `%s`" (show p) (show t)));
  a.ety <- p

(* The receiver of a call to method [key]: for `mut self`, a place the
   caller may change, which the backends see as `mut recv`. *)
and mut_receiver ctx f key (recv : expr) = mut_receiver_if ctx f (mut_self key) recv

and mut_receiver_if ctx f is_mut (recv : expr) =
  if is_mut then
    match recv.edesc with
    | EMut x ->
      (* checked again: a table test's cases share one body, so the first
         check already wrapped it *)
      check_place ctx f x;
      check_target ~was:x.edesc ctx f x
    | _ ->
      check_place ctx f recv;
      check_target ~was:recv.edesc ctx f recv;
      recv.edesc <- EMut { recv with edesc = recv.edesc }

(* E0214: the `mut` places of one call, [changed] (the receiver of `push`
   or `remove`) and the `mut` ones among [parts] (its receiver and
   arguments, in written order), may not clash, nor may a place that a
   call inside them changes clash with one of them. *)
and mut_overlap ctx ?changed parts =
  let at w (x : expr) = Option.map (fun p -> (x.espan, p, w)) (place_path x) in
  let own =
    Option.to_list (Option.bind changed (at false))
    @ List.filter_map (fun (x : expr) -> match x.edesc with EMut _ -> at true x | _ -> None) parts
  in
  let rec later seen = function
    | [] -> ()
    | ((sp, _, _) as c) :: rest ->
      if List.exists (clash c) seen then
        err ctx "E0214" sp "this `mut` argument overlaps another one of the same call"
          ~notes:[ "a call changes each value through one `mut` argument: `mut p.x, mut p.y` are separate, but two elements of one list or map are not (take them out and put them back)" ];
      later (c :: seen) rest
  in
  later [] own;
  if own <> [] then
    List.iter
      (fun ((sp, _, _) as c) ->
        if List.exists (clash c) own then
          err ctx "E0214" sp "this changes a value that the enclosing call also takes as `mut`"
            ~notes:[ "make that call first, on its own line, and pass its result" ])
      (List.concat_map (changed_in []) (inside_parts (Option.to_list changed @ parts)));
  (* an assignment in another argument would change the place the callee
     is given, or what the caller reads back *)
  List.iter
    (fun (sp, p) ->
      if List.exists (fun (_, q, w) -> w && overlaps p q) own then
        err ctx "E0214" sp "this assigns a value that the enclosing call also takes as `mut`"
          ~notes:[ "assign it before the call, on its own line" ])
    (List.concat_map assigned_in (inside_parts (Option.to_list changed @ parts)));
  (* an index of a `mut` place assigning a variable another index of it
     reads: the backends would find different places *)
  List.iter
    (fun (x : expr) ->
      match x.edesc with
      | EMut p ->
        let ixs = place_indexes p in
        List.iteri
          (fun k i ->
            List.iter
              (fun (sp, (r, _)) ->
                if List.exists (fun (m, j) -> m <> k && reads r j) (List.mapi (fun m j -> (m, j)) ixs) then
                  err ctx "E0214" sp "this assigns a variable that another index of the same `mut` place reads"
                    ~notes:[ "assign it before the call, on its own line" ])
              (assigned_in i))
          ixs
      | _ -> ())
    parts

(* Can errors of type [e] become `dyn Error`? None if so, else why not. *)
and error_conversion ctx ~file e =
  match repr e with
  | TDyn ("Error", []) | TErr | TStr | TNamed ("IoError", _) -> None
  | TVar _ -> unify e (TDyn ("Error", [])); None
  | TNamed (n, _) as ct when (Hashtbl.mem ctx.structs n || Hashtbl.mem ctx.enums n) && not (List.mem n [ "Option"; "Result" ]) ->
    (match held ct with
    | Some h -> Some h
    | None ->
    if has_fn ct || has_chan ct then Some (match holds_fn_through ct with Some h -> h | None -> sprintf "`%s` holds a function or channel" (show ct))
    else satisfies ctx ~file ct ("Error", []))
  | t -> Some (sprintf "`%s` does not satisfy `Error`" (show t))

(* The fix-it that changes the function's error type to `dyn Error`. *)
and dyn_error_fix f =
  match f.ret_te with
  | Some { tdesc = TyName ("Result", [ _; et ]); _ } ->
    Some { Diag.fmsg = "return `dyn Error`, which any error converts to"; edits = [ { Diag.at = et.tspan; replacement = "dyn Error" } ] }
  | _ -> None

and check_try ctx f x context sp =
  if f.in_defer > 0 then begin
    err ctx "E0115" sp "`?` cannot leave a `defer` body"
      ~notes:[ "handle the error inside it, for example with `??` or a `match`" ];
    ignore (check_expr ctx f x);
    TErr
  end
  else check_try_ok ctx f x context sp

and check_try_ok ctx f x context sp =
  if f.in_group > 0 then
    err ctx "E0311" sp "`?` cannot leave a `group` block early; every task must finish first"
      ~notes:[ "handle the error inside the task, or after the group returns its results" ];
  let t = repr (check_expr ctx f x) in
  let is_dyn_error t = match repr t with TDyn ("Error", []) -> true | _ -> false in
  let wrong_fn rt kind =
    err ctx "E0202" sp
      (sprintf "`?` can only be used in a function that returns `%s`, this one returns `%s`" kind (show rt))
      ~notes:[ "for main, write `fn main(root: Root) -> Result[(), IoError]`" ]
  in
  (* `x? "context"` wraps the error, so the function must return `dyn Error` *)
  let with_context () =
    match context with
    | None -> false
    | Some c ->
      expect ctx f c TStr;
      (match repr f.ret_ty with
       | TNamed ("Result", [ _; fe ]) when is_dyn_error fe -> ()
       | TNamed ("Result", [ _; fe ]) ->
         err ctx "E0202" sp
           (sprintf "`?` with context returns a `dyn Error`, but this function returns errors of type `%s`" (show fe))
           ?fix:(dyn_error_fix f)
       | TVar _ -> unify_at ctx sp f.ret_ty (res (fresh ()) (TDyn ("Error", [])))
       | TErr -> ()
       | rt -> wrong_fn rt "Result[_, dyn Error]");
      true
  in
  match t with
  | TErr -> Option.iter (fun c -> ignore (check_expr ctx f c)) context; TErr
  | TNamed ("Result", [ a; e ]) ->
    let ctxd = with_context () in
    (match repr f.ret_ty with
     | TNamed ("Result", [ _; fe ]) when is_dyn_error fe || ctxd -> (
       if is_dyn_error fe then
         match error_conversion ctx ~file:sp.file e with
         | None -> ()
         | Some why ->
           err ctx "E0202" sp (sprintf "`?` cannot turn an error of type `%s` into `dyn Error`" (show e))
             ~notes:
               [ why;
                 (if held e <> None || has_fn e || has_chan e then "an error cannot carry authority: keep capabilities, functions and channels out of the error type"
                  else "give it a method `fn message(self: " ^ show e ^ ") -> Str`") ])
     | TNamed ("Result", [ _; fe ]) -> (
       try unify fe e
       with Mismatch ->
         let fix = if error_conversion ctx ~file:sp.file e = None && error_conversion ctx ~file:sp.file fe = None then dyn_error_fix f else None in
         err ctx "E0202" sp
           (sprintf "`?` would return an error of type `%s`, but this function returns errors of type `%s`"
              (show e) (show fe))
           ?fix
           ~notes:[ "convert the error first with `.map_error(|e| ...)`, or return `dyn Error`, which any error type with a `message` method converts to" ])
     | TVar _ -> if not ctxd then unify_at ctx sp f.ret_ty (res (fresh ()) e)
     | TErr -> ()
     | rt -> if not ctxd then wrong_fn rt "Result");
    a
  | TNamed ("Option", [ a ]) ->
    (* with context, a None becomes an error whose message is the context *)
    if not (with_context ()) then
      (match repr f.ret_ty with
       | TNamed ("Option", _) | TErr -> ()
       | TVar _ -> unify_at ctx sp f.ret_ty (opt (fresh ()))
       | rt -> wrong_fn rt "Option");
    a
  | TVar _ ->
    err ctx "E0207" x.espan "the type of this value is not known here; add a type annotation";
    TErr
  | t ->
    err ctx "E0202" x.espan (sprintf "`?` needs a `Result` or `Option`, found `%s`" (show t));
    TErr

and check_bin ctx f e op a b sp =
  (* a refined value is its base in an operation: `p + 1` and `p < q` are
     an `Int`'s *)
  let ta = unrefined (check_expr ctx f a) in
  match op_method op with
  | Some m when user_op ctx ta m -> user_bin ctx f e op m a b ta
  | _ ->
  match op with
  | And | Or ->
    unify_at ctx a.espan TBool ta;
    expect ctx f b TBool;
    TBool
  | Range ->
    (* `lo..<hi`: the Ints from lo up to but not including hi *)
    unify_at ctx a.espan TInt ta;
    expect ctx f b TInt;
    TList TInt
  | Else -> (
    (* `opt ?? default`: the value inside, or the default when there is none *)
    match repr ta with
    | TNamed ("Option", [ t ]) | TNamed ("Result", [ t; _ ]) -> expect ctx f b t; t
    | TErr -> ignore (check_expr ctx f b); TErr
    | TVar _ ->
      err ctx "E0207" a.espan "the type of this value is not known here; add a type annotation";
      ignore (check_expr ctx f b);
      TErr
    | t ->
      err ctx "E0201" sp (sprintf "`??` needs an `Option` or `Result` on its left, found `%s`" (show t));
      ignore (check_expr ctx f b);
      TErr)
  | _ -> (
    (* a literal on the left takes the right's type: `1 + x` with x a UInt8 *)
    let ta =
      match (a.edesc, repr ta) with
      | EInt _, TInt -> (
        let tb = unrefined (check_expr ctx f b) in
        match repr tb with
        | TFixed _ -> expect ctx f a tb; tb
        | _ -> unify_at ctx b.espan ta tb; ta)
      | (EFloat _ | EUn (Neg, { edesc = EFloat _; _ })), TFloat -> (
        let tb = check_expr ctx f b in
        match repr tb with
        | TFloat32 -> expect ctx f a tb; tb
        | _ -> unify_at ctx b.espan ta tb; ta)
      (* a `Simd` and a scalar of its lane type on the right, which goes in
         every lane: `v * 2.0` *)
      | _, TSimd (l, _) when op <> Eq && op <> Ne -> (
        match b.edesc with
        | EInt _ | EFloat _ | EBool _ | EUn (Neg, { edesc = EInt _ | EFloat _; _ }) -> expect ctx f b l; ta
        | ECall ({ edesc = EVar ("splat" | "simd"); _ }, _) -> expect ctx f b ta; ta
        | _ -> (
          let tb = check_expr ctx f b in
          match repr tb with
          | TSimd _ | TVar _ | TErr -> unify_at ctx b.espan ta tb; ta
          | _ -> unify_at ctx b.espan l tb; ta))
      | _ -> expect ctx f b ta; ta
    in
    let t = repr ta in
    let name =
      match op with
      | Add -> "+" | Sub -> "-" | Mul -> "*" | Div -> "/" | Mod -> "%" | Eq -> "==" | Ne -> "!="
      | Lt -> "<" | Le -> "<=" | Gt -> ">" | Ge -> ">=" | And -> "&&" | Or -> "||" | Else -> "??" | Range -> "..<"
      | BitAnd -> "&" | BitOr -> "|" | BitXor -> "^" | Shl -> "<<" | Shr -> ">>"
    in
    let bad () =
      (* a program's own type gets the operator from a method *)
      let notes =
        match (t, op_method op) with
        | TNamed (n, _), Some m when builtin_tname t = None ->
          [ sprintf "`%s` has no method `%s`; %s gives it `%s`" n m (op_shape_short n m) name ]
        | _ -> []
      in
      err ctx "E0201" sp (sprintf "operator `%s` cannot be applied to `%s`" name (show t)) ~notes
    in
    let simd_ok = function
      | TSimd (l, _) -> (
        match (op, l) with
        | (Add | Sub | Mul | Div), (TInt | TFloat | TFloat32 | TFixed _) -> true
        | (Mod | Shl | Shr), (TInt | TFixed _) -> true
        | (BitAnd | BitOr | BitXor), (TInt | TFixed _ | TBool) -> true
        | _ -> false)
      | _ -> false
    in
    match op with
    | (Lt | Le | Gt | Ge) when (match t with TSimd _ -> true | _ -> false) ->
      err ctx "E0201" sp (sprintf "operator `%s` cannot be applied to `%s`" name (show t))
        ~notes:[ "compare lane by lane with `v.lt(w)`, `v.le(w)`, `v.gt(w)` and `v.ge(w)`, which give a `Simd` of Bools" ];
      TBool
    | _ when simd_ok t -> t
    | Add -> (match t with TInt | TFloat | TFloat32 | TStr | TBytes | TFixed _ | TList _ | TErr | TVar _ -> t | _ -> bad (); TErr)
    | Sub | Mul | Div -> (match t with TInt | TFloat | TFloat32 | TFixed _ | TErr | TVar _ -> t | _ -> bad (); TErr)
    | Mod | BitAnd | BitOr | BitXor -> (match t with TInt | TFixed _ | TErr | TVar _ -> t | _ -> bad (); TErr)
    | Shl | Shr -> (match t with TInt | TFixed _ | TErr | TVar _ -> t | _ -> bad (); TErr)
    | Lt | Le | Gt | Ge -> (match unordered ctx t with None -> () | Some _ -> bad ()); TBool
    | _ ->
      eq_types := t :: !eq_types;
      (match refused equality t with
       | Some found -> (
         match uncomparable t found with
         | Some why -> err ctx "E0201" sp (sprintf "operator `%s` cannot be applied to `%s`" name (show t)) ~notes:[ why ]
         | None -> bad ())
       | None -> (
         (* capabilities have no equality, so neither has a value holding one *)
         match held t with
         | Some h ->
           err ctx "E0201" sp (sprintf "operator `%s` cannot be applied to `%s`" name (show t))
             ~notes:[ h ^ ", and capabilities cannot be compared" ]
         | None -> ()));
      TBool)

(* `a + b` on a program's own type is `a.add(b)` (section 5): the operator
   is rewritten into the call of its method, so the backends see a method
   call. `!=` is `!a.eq(b)`, `>=` is `!a.lt(b)`, and `>` and `<=` swap
   the operands, `b.lt(a)` and `!b.lt(a)`, while still running `a` first:
   unless `a` is a variable, both go in variables first, as in
   `{ let $l = a; let $r = b; $r.lt($l) }`. [a] is already checked, with
   type [ta]. *)
and user_bin ctx f e op m a b ta =
  let sp = e.espan in
  let mk d = { edesc = d; espan = sp; ety = TErr; einst = []; ecallee = None } in
  let call recv args rt =
    let c = mk (EMethod (recv, m, sp, args)) in
    let t = op_call ctx f c (op_symbol op) m recv args rt in
    c.ety <- t;
    c
  in
  match op with
  | Add | Sub | Mul | Div | Mod | Eq | Lt ->
    e.edesc <- EMethod (a, m, sp, [ b ]);
    op_call ctx f e (op_symbol op) m a [ b ] ta
  | Ne | Ge ->
    e.edesc <- EUn (Not, call a [ b ] ta);
    TBool
  | _ -> (
    (* `>` and `<=`: `b.lt(a)` *)
    expect ctx f b ta;
    match a.edesc with
    | EVar _ when op = Gt ->
      e.edesc <- EMethod (b, m, sp, [ a ]);
      op_call ctx f e (op_symbol op) m b [ a ] ta
    | EVar _ ->
      e.edesc <- EUn (Not, call b [ a ] ta);
      TBool
    | _ ->
      let var n = { (mk (EVar n)) with ety = ta } in
      push f;
      bind f "$l" { vty = ta; vmut = false; vspan = a.espan; vkind = KLet };
      bind f "$r" { vty = ta; vmut = false; vspan = b.espan; vkind = KLet };
      let c = call (var "$r") [ var "$l" ] ta in
      pop f;
      let tail = if op = Gt then c else { (mk (EUn (Not, c))) with ety = TBool } in
      let bind n x = { sdesc = SLet (false, n, x.espan, None, x); sspan = sp } in
      e.edesc <- EBlock { stmts = [ bind "$l" a; bind "$r" b ]; tail = Some tail; bspan = sp };
      TBool)

(* The call of operator [op]'s method [m] on [recv], of type [rt], which
   [e] now is: checked as the method call, once the method is shown to be
   one an operator may call (E0119). *)
and op_call ctx f e sym m recv args rt =
  let n = match repr rt with TNamed (n, _) -> n | _ -> "" in
  match op_problem ctx (n ^ "::" ^ m) m rt with
  | Some why ->
    err ctx "E0119" e.espan
      (sprintf "operator `%s` on `%s` calls its method `%s`, which %s" sym (show rt) m why)
      ~notes:[ op_shape n m ];
    check_args ctx f args;
    TErr
  | None ->
    let t = check_method_value ~rt ctx f e recv m e.espan args in
    infer_pending ctx;
    if m = "eq" || m = "lt" then TBool else t

and check_closure ctx f ps body want =
  let want_ps, want_ret =
    match want with
    | Some w -> (
      match repr w with
      | TFn (wp, wr) when List.length wp = List.length ps -> (Some wp, Some wr)
      | _ -> (None, None))
    | None -> (None, None)
  in
  let scope = { vars = Hashtbl.create 8; barrier = true } in
  let pts =
    List.mapi
      (fun i (n, ann, psp) ->
        let t =
          match (ann, want_ps) with
          (* `mut _`: a method value's own `mut` parameter, whose type the call infers *)
          | Some { tdesc = TyMut { tdesc = TyName ("_", []); _ }; _ }, _ -> TMut (fresh ())
          | Some te, _ -> resolve ctx f.genv te
          | None, Some wp -> (
            match repr (List.nth wp i) with
            | TMut a as t ->
              err ctx "E0201" psp
                (sprintf "`%s` is passed as `mut` here, so the closure declares it with its type: `mut %s: %s`" n n (show a));
              t
            | t -> t)
          | None, None -> fresh ()
        in
        (* a `mut` parameter is a variable the call's place backs *)
        let vty, vmut = match repr t with TMut a -> (a, true) | _ -> (t, false) in
        Hashtbl.replace scope.vars n { vty; vmut; vspan = psp; vkind = KParam };
        t)
      ps
  in
  let ret = match want_ret with Some r -> r | None -> fresh () in
  let cf = { ret_ty = ret; scopes = scope :: f.scopes; loops = 0; genv = f.genv; in_group = 0; in_defer = 0; ret_te = None; yield_ty = None } in
  let bt = check_expr ctx cf body in
  unify_at ctx body.espan ret bt;
  TFn (pts, ret)

and check_struct_lit ctx f name nsp fields sp =
  match Hashtbl.find_opt ctx.sfields name with
  | None ->
    if Hashtbl.mem ctx.enums name then
      err ctx "E0102" nsp (sprintf "`%s` is an enum; build it with a variant, for example `%s.Variant(...)`" name name)
    else
      did_you_mean ctx "E0102" nsp (sprintf "unknown struct `%s`" name) name
        (List.of_seq (Hashtbl.to_seq_keys ctx.sfields));
    List.iter (fun (_, _, e) -> ignore (check_expr ctx f e)) fields;
    TErr
  | Some decl_fields ->
    deprecated_use ctx ~what:(short name) ~key:name nsp;
    let gen = (Hashtbl.find ctx.structs name).st_gen in
    let targs = List.map (fun _ -> fresh ()) gen in
    add_type_bounds name targs nsp;
    let env = List.combine gen targs in
    let can = buildable ctx name fields nsp in
    let seen = Hashtbl.create 8 in
    List.iter
      (fun (fname, fsp, e) ->
        if Hashtbl.mem seen fname then err ctx "E0106" fsp (sprintf "field `%s` is set twice" fname);
        Hashtbl.replace seen fname ();
        match List.assoc_opt fname decl_fields with
        | Some ft -> deprecated_use ctx ~what:fname ~key:(name ^ "." ^ fname) fsp; expect ctx f e (subst env ft)
        | None ->
          let notes =
            match promote ctx ~file:fsp.file ~fields:true name fname with
            | Embed.Path (p, _) ->
              let top = List.hd p in
              [ sprintf "`%s` belongs to the embedded `%s`; set it there: `%s: %s { %s: ... }`" fname (String.concat "." p) top top fname ]
            | _ -> []
          in
          did_you_mean ctx ~notes "E0103" fsp
            (sprintf "struct `%s` has no field `%s`" name fname)
            fname (List.map fst (shown_fields ctx name fsp.file decl_fields));
          ignore (check_expr ctx f e))
      fields;
    let missing = List.filter (fun (fn, _) -> not (Hashtbl.mem seen fn)) decl_fields in
    if can && missing <> [] then
      err ctx "E0206" sp
        (sprintf "missing field%s %s in `%s`" (plural (List.length missing))
           (String.concat ", " (List.map (fun (n, _) -> "`" ^ n ^ "`") missing))
           name);
    TNamed (name, targs)

(* `a?.b`: [rest] runs on the value inside the Option [a], bound to [x].
   The result is an Option: the rest's own when it is one already (so
   `a?.b?.c` is not nested), otherwise the rest wrapped in Some. *)
and check_safe ctx f e base x rest =
  let bt = check_expr ctx f base in
  let inner =
    match repr bt with
    | TNamed ("Option", [ t ]) -> t
    | TErr -> TErr
    | TVar _ ->
      err ctx "E0207" base.espan "the type of this value is not known here; add a type annotation";
      TErr
    | TNamed ("Result", _) as t ->
      err ctx "E0201" base.espan
        (sprintf "`?.` works on an `Option`, but this is `%s`" (show t))
        ~notes:
          [ "`?.` is safe navigation; to return early on `Err` and then use the value, write `(e?).name`" ];
      TErr
    | t ->
      err ctx "E0201" base.espan
        (sprintf "`?.` needs an `Option` on its left, found `%s`" (show t))
        ~notes:[ "a value that is always there takes a plain `.`" ];
      TErr
  in
  push f;
  bind f x { vty = inner; vmut = false; vspan = base.espan; vkind = KPat };
  let rt = check_expr ctx f rest in
  pop f;
  match (repr bt, repr rt) with
  | TNamed ("Option", _), TNamed ("Option", _) ->
    e.edesc <- ESafe (base, x, rest, true);
    rt
  | TNamed ("Option", _), TErr -> TErr
  | TNamed ("Option", _), _ -> opt rt
  | _ -> TErr

(* `{ base with x: 1, y }`: a copy of a struct value with some fields
   replaced; the same field errors as a struct literal, minus "missing". *)
and check_with ?want ctx f base fields sp =
  let bt = check_expr ctx f base in
  (match (repr bt, want) with TVar _, Some w -> unify_at ctx base.espan w bt | _ -> ());
  let others () = List.iter (fun (_, _, x) -> ignore (check_expr ctx f x)) fields in
  match repr bt with
  | TNamed (name, targs) when Hashtbl.mem ctx.sfields name && not (is_tuple_name name) ->
    let decl_fields = Hashtbl.find ctx.sfields name in
    let env = List.combine (Hashtbl.find ctx.structs name).st_gen targs in
    let seen = Hashtbl.create 8 in
    List.iter
      (fun (fname, fsp, x) ->
        if Hashtbl.mem seen fname then err ctx "E0106" fsp (sprintf "field `%s` is set twice" fname);
        Hashtbl.replace seen fname ();
        let shown = shown_fields ctx name fsp.file decl_fields in
        match List.assoc_opt fname decl_fields with
        | Some ft ->
          if List.mem_assoc fname shown then deprecated_use ctx ~what:fname ~key:(name ^ "." ^ fname) fsp else private_field ctx name fname fsp;
          expect ctx f x (subst env ft)
        | None ->
          did_you_mean ctx "E0103" fsp (sprintf "struct `%s` has no field `%s`" name fname) fname (List.map fst shown);
          ignore (check_expr ctx f x))
      fields;
    bt
  | TErr -> others (); TErr
  | TVar _ ->
    err ctx "E0207" base.espan "the type of this value is not known here; add a type annotation";
    others ();
    TErr
  | t ->
    err ctx "E0201" base.espan
      (sprintf "`{ ... with ... }` copies a struct, but this is `%s`" (show t))
      ~notes:[ "only struct values have named fields to replace" ];
    others ();
    TErr

(* The block of an `if` without an `else`. *)
and check_no_else ctx f b =
  let tt = check_block ctx f b in
  try unify TUnit tt; TUnit
  with Mismatch ->
    err ctx "E0203" b.bspan
      (sprintf "this `if` has no `else`, so its block must have type `()`, found `%s`" (show tt))
      ~notes:[ "add an `else` branch, or end the block with a statement" ];
    TErr

and check_match ?want ctx f s arms sp =
  let form = match_form arms in
  let st =
    match (form, want) with
    | Chain, Some w -> let t = opt w in expect ctx f s t; t
    | _ -> check_expr ctx f s
  in
  let errors_before = List.length (Diag.errors ctx.diags) in
  let result = match want with Some w -> w | None -> fresh () in
  List.iter
    (fun arm ->
      push f;
      check_pat ctx f st arm.apat;
      Option.iter (fun g -> expect ctx f g TBool) arm.aguard;
      (match (want, arm.abody.edesc) with
       | _, EBlock b when form = Condition true ->
         let t = check_no_else ctx f b in
         arm.abody.ety <- t;
         unify result t
       | _, EBlock b when form = LetElse && arm.apat.pspan = Prelude.made ->
         if not (block_leaves b) then begin
           err ctx "E0216" { b.bspan with lo = max b.bspan.lo (b.bspan.hi - 1) }
             "the `else` of a `let` must leave the block: what follows needs the names of the pattern"
             ~notes:[ "end it with `return`, `break`, `continue` or `panic(...)`" ]
         end;
         (* it gives no value, so it has the type of the names *)
         ignore (check_expr ctx f arm.abody);
         arm.abody.ety <- result
       | Some w, _ -> expect ctx f arm.abody w
       | None, _ ->
         let bt = check_expr ctx f arm.abody in
         unify_at ctx arm.abody.espan result bt);
      pop f)
    arms;
  (* an arm, or an alternative in one, that the unguarded arms before it
     already cover can never run (not looked for after an error in the arms,
     whose patterns may then not fit their type) *)
  match_file := if String.contains !cur_fn '$' then "" else sp.file;
  if List.length (Diag.errors ctx.diags) = errors_before then
  (match (form, arms) with
   | (Condition _ | LetElse), arm :: _ ->
     (* the arm for the rest was made up: say so of the pattern *)
     if not (useful ~unknown:true ctx [ [ arm.apat ] ] [ { arm.apat with pdesc = PWild } ] [ st ]) then
       ctx.diags <-
         Diag.make ~severity:Diag.Warning "W0002" arm.apat.pspan
           (if form = LetElse then "this pattern always matches, so the `else` never runs" else "this pattern always matches, so the `let` decides nothing here")
           ~notes:[ (if form = LetElse then "leave the `else` out" else "to name a value, use a `let` statement") ]
         :: ctx.diags
   | _ -> ());
  if List.length (Diag.errors ctx.diags) = errors_before then
  ignore
    (List.fold_left
       (fun before arm ->
         let alts = alternatives arm.apat in
         if arm.apat.pspan = Prelude.made then ()
         else if not (useful ~unknown:true ctx before [ arm.apat ] [ st ]) then
           warn_unreachable ctx arm.apat.pspan "this arm can never match: the arms before it cover every value it matches"
         else if List.length alts > 1 then
           ignore
             (List.fold_left
                (fun seen alt ->
                  if not (useful ~unknown:true ctx seen [ alt ] [ st ]) then
                    warn_unreachable ctx alt.pspan "this alternative can never match: the arms and alternatives before it cover every value it matches";
                  [ alt ] :: seen)
                before alts);
         if arm.aguard = None then [ arm.apat ] :: before else before)
       [] arms);
  (match arms with
   | [] -> err ctx "E0204" sp "`match` needs at least one arm"
   | _ -> (
     (* a guarded arm may not apply, so it covers nothing *)
     let pats = List.filter_map (fun a -> if a.aguard = None then Some a.apat else None) arms in
     match missing_arms ctx st pats with
     | [] -> ()
     | missing when form = LetOnly ->
       (* `let P = if a { b } else { c }`, with no parentheses around the `if` *)
       let is_if =
         match s.edesc with
         | EIf (_, _, Some _) | EMatch (_, [ _; _ ]) -> (
           match Source.text s.espan.file with Some t -> s.espan.lo + 2 <= String.length t && String.sub t s.espan.lo 2 = "if" | None -> false)
         | _ -> false
       in
       err ctx "E0204" (List.hd arms).apat.pspan
         (sprintf "this `let` does not cover %s" (String.concat ", " (List.map (sprintf "`%s`") missing)))
         ~notes:
           ("a `let` whose pattern can fail needs an `else` that leaves the block: `let P = e else { return }`"
            :: (if is_if then [ "the `else` here is the `if`'s; the `let` needs one of its own after it" ] else []))
         ~fix:{ Diag.fmsg = "add an `else`"; edits = [ { Diag.at = { sp with lo = sp.hi }; replacement = " else { panic(\"unhandled\") }" } ] }
     | missing ->
       (* what is missing without the variants an enum may gain *)
       let gains = gains_inside ctx st in
       let known = match gains with None -> missing | Some _ -> match_file := ""; missing_arms ctx st pats in
       (* Insert new arms on their own lines just above the closing brace. *)
       let close = sp.hi - 1 in
       let src = Option.value ~default:"" (Source.text sp.file) in
       let line_start = try String.rindex_from src (close - 1) '\n' + 1 with Not_found | Invalid_argument _ -> 0 in
       let indent = if close <= String.length src then String.sub src line_start (close - line_start) else "" in
       let own_line = String.trim indent = "" in
       let at_ = if own_line then line_start else close in
       let arm_indent = (if own_line then indent else "") ^ "    " in
       let at = { sp with Span.lo = at_; hi = at_ } in
       let text =
         (if own_line then "" else "\n")
         ^ String.concat "" (List.map (fun m -> sprintf "%s%s => panic(\"unhandled\"),\n" arm_indent m) missing)
       in
       let listed = String.concat ", " (List.map (sprintf "`%s`") missing) in
       let fix fmsg = { Diag.fmsg; edits = [ { Diag.at = at; replacement = text } ] } in
       match gains with
       | Some n when known = [] ->
         err ctx "E0204" sp (sprintf "`%s` may gain variants, so this `match` needs an arm for the others" n) ~fix:(fix ("add " ^ listed))
       | _ ->
         err ctx "E0204" sp (sprintf "`match` does not cover %s" listed)
           ~notes:(match gains with Some n when known <> missing -> [ sprintf "`%s` may gain variants" n ] | _ -> [])
           ~fix:(fix "add the missing arms")));
  result

and warn_unreachable ctx span msg =
  ctx.diags <- Diag.make ~severity:Diag.Warning "W0002" span msg :: ctx.diags

and check_pat ctx f t p =
  match p.pdesc with
  | PWild -> ()
  | PBind n -> bind f n { vty = t; vmut = false; vspan = p.pspan; vkind = KPat }
  | (PInt _ | PStr _) when (match repr t with TRefined _ -> true | _ -> false) -> check_pat ctx f (unrefined t) p
  | PInt v -> (
    match repr t with
    (* a fixed-size integer matches literals that fit in it *)
    | TFixed (s, bits) ->
      if (not s) && Int64.compare v 0L < 0 then err ctx "E0201" p.pspan (sprintf "a `UInt%d` cannot be negative" bits)
      else if not (fixed_fits s bits v) then err ctx "E0201" p.pspan (does_not_fit (Int64.to_string v) s bits)
    | _ -> unify_at ctx p.pspan t TInt)
  | PStr _ -> unify_at ctx p.pspan t TStr
  | PBool _ -> unify_at ctx p.pspan t TBool
  | PTuple ps when List.exists is_rest ps -> (
    (* `(a, ..)`: the tuple's size comes from its type *)
    match repr t with
    | TNamed (n, ts) when is_tuple_name n ->
      if List.length ps - 1 > List.length ts then begin
        err ctx "E0107" p.pspan
          (sprintf "the tuple has %d items, the pattern has at least %d" (List.length ts) (List.length ps - 1));
        List.iter (check_pat ctx f TErr) ps
      end
      else List.iter2 (check_pat ctx f) ts (fill_rest ps (List.length ts))
    | TErr -> List.iter (check_pat ctx f TErr) ps
    | TVar _ ->
      err ctx "E0207" p.pspan "the type of this value is not known here, so `..` cannot stand for its other items; add a type annotation";
      List.iter (check_pat ctx f TErr) ps
    | t ->
      err ctx "E0201" p.pspan (sprintf "this pattern is a tuple, but the value is `%s`" (show t));
      List.iter (check_pat ctx f TErr) ps)
  | PTuple [] -> unify_at ctx p.pspan TUnit t (* `()`, the unit value *)
  | PTuple ps ->
    let ts = List.map (fun _ -> fresh ()) ps in
    unify_at ctx p.pspan (TNamed (tuple_name (List.length ps), ts)) t;
    List.iter2 (check_pat ctx f) ts ps
  | PList ps ->
    let el = fresh () in
    unify_at ctx p.pspan (TList el) t;
    List.iter
      (fun q ->
        match q.pdesc with
        | PRest (Some n) -> bind f n { vty = TList el; vmut = false; vspan = q.pspan; vkind = KPat }
        | _ -> check_pat ctx f el q)
      ps
  | PRest _ -> () (* only inside a tuple, variant or list pattern, which handle it *)
  | PAs (q, n, nsp) ->
    check_pat ctx f t q;
    bind f n { vty = t; vmut = false; vspan = nsp; vkind = KPat }
  | PStruct (name, nsp, fields, rest) -> (
    let skip () = List.iter (fun (_, _, q) -> check_pat ctx f TErr q) fields in
    match Hashtbl.find_opt ctx.sfields name with
    | None ->
      if Hashtbl.mem ctx.enums name then
        err ctx "E0102" nsp (sprintf "`%s` is an enum; match it with its variants, for example `%s.Variant(...)`" name name)
      else did_you_mean ctx "E0102" nsp (sprintf "unknown struct `%s`" name) name (List.of_seq (Hashtbl.to_seq_keys ctx.sfields));
      skip ()
    | Some decl_fields ->
      deprecated_use ctx ~what:(short name) ~key:name nsp;
      let gen = (Hashtbl.find ctx.structs name).st_gen in
      let targs = List.map (fun _ -> fresh ()) gen in
      unify_at ctx p.pspan t (TNamed (name, targs));
      let env = List.combine gen targs in
      let shown = shown_fields ctx name nsp.file decl_fields in
      let s = Hashtbl.find ctx.structs name in
      let seen = Hashtbl.create 8 in
      List.iter
        (fun (fname, fsp, q) ->
          if Hashtbl.mem seen fname then err ctx "E0106" fsp (sprintf "field `%s` is matched twice" fname);
          Hashtbl.replace seen fname ();
          match List.assoc_opt fname decl_fields with
          | Some ft ->
            if List.mem_assoc fname shown then deprecated_use ctx ~what:fname ~key:(name ^ "." ^ fname) fsp else private_field ctx name fname fsp;
            check_pat ctx f (subst env ft) q
          | None ->
            did_you_mean ctx "E0103" fsp (sprintf "struct `%s` has no field `%s`" name fname) fname (List.map fst shown);
            check_pat ctx f TErr q)
        fields;
      let missing = List.filter (fun (fn, _) -> not (Hashtbl.mem seen fn)) decl_fields in
      let hides = List.compare_lengths shown decl_fields < 0 in
      if (hides || (s.st_grows <> None && from_outside s nsp.file)) && not rest then
        (* another module cannot name every field, now or later *)
        err ctx "E0206" p.pspan
          (sprintf "the pattern for `%s` must end with `..`: it %s" name (if hides then "has private fields" else "may gain fields"))
          ~fix:
            { Diag.fmsg = "add `..`";
              edits = [ end_with_rest p.pspan ~empty:(fields = []) (List.fold_left (fun hi (_, (fsp : Span.t), (q : pat)) -> max hi (max fsp.hi q.pspan.hi)) nsp.hi fields) ] }
      else if missing <> [] && not rest then
        err ctx "E0206" p.pspan
          (sprintf "missing field%s %s in the pattern for `%s`" (plural (List.length missing))
             (String.concat ", " (List.map (fun (n, _) -> "`" ^ n ^ "`") missing))
             name)
          ~notes:[ "name every field, or end the pattern with `..` to match any value of the others" ])
  | POr alts ->
    (* each alternative in a scope of its own, to compare what they bind *)
    let binds_of alt =
      push f;
      check_pat ctx f t alt;
      let s = List.hd f.scopes in
      let vs = if s.vars == no_vars then [] else List.of_seq (Hashtbl.to_seq s.vars) in
      pop f;
      List.sort (fun (a, _) (b, _) -> compare a b) vs
    in
    let first = binds_of (List.hd alts) in
    List.iter
      (fun alt ->
        let vs = binds_of alt in
        let names l = List.map fst l in
        let only_in a b = List.filter (fun n -> not (List.mem n (names b))) (names a) in
        match (only_in first vs, only_in vs first) with
        | n :: _, _ ->
          err ctx "E0210" alt.pspan
            (sprintf "`%s` is bound in the first alternative but not in this one" n)
            ~notes:[ "every alternative of `A | B` must bind the same names, with the same types" ]
        | [], n :: _ ->
          err ctx "E0210" alt.pspan
            (sprintf "`%s` is bound in this alternative but not in the first one" n)
            ~notes:[ "every alternative of `A | B` must bind the same names, with the same types" ]
        | [], [] ->
          List.iter
            (fun (n, (v : var_info)) ->
              let v0 = List.assoc n first in
              match unify v0.vty v.vty with
              | () -> ()
              | exception Mismatch ->
                err ctx "E0210" v.vspan
                  (sprintf "`%s` is `%s` in the first alternative and `%s` in this one" n (show v0.vty) (show v.vty))
                  ~notes:[ "every alternative of `A | B` must bind the same names, with the same types" ])
            vs)
      (List.tl alts);
    List.iter (fun (n, v) -> bind f n v) first
  | PVariant (q, v, args) -> (
    let rt = repr t in
    let skip () = List.iter (fun a -> check_pat ctx f TErr a) args in
    let en =
      match q with
      | Some e ->
        if Hashtbl.mem ctx.enums e then Some e
        else begin
          did_you_mean ctx "E0102" p.pspan (sprintf "unknown enum `%s`" e) e
            (List.of_seq (Hashtbl.to_seq_keys ctx.enums));
          None
        end
      | None -> (
        match rt with
        | TNamed (n, _) when Hashtbl.mem ctx.variants n && List.mem_assoc v (Hashtbl.find ctx.variants n) -> Some n
        | _ -> (
          match Option.map (fun _ -> variant_scope ctx v p.pspan.file) (Hashtbl.find_opt ctx.owners v) with
          | Some [ e ] -> Some e
          | Some (e :: _ as es) ->
            err ctx "E0104" p.pspan
              (sprintf "`%s` is a variant of several enums (%s); qualify it, for example `%s.%s`" v
                 (String.concat ", " es) e v);
            None
          | _ ->
            let cands =
              match rt with
              | TNamed (n, _) when Hashtbl.mem ctx.variants n -> List.map fst (Hashtbl.find ctx.variants n)
              | _ -> List.of_seq (Hashtbl.to_seq_keys ctx.owners)
            in
            did_you_mean ctx "E0104" p.pspan (sprintf "unknown variant `%s`" v) v cands;
            None))
    in
    match en with
    | None -> skip ()
    | Some en -> (
      match List.assoc_opt v (Hashtbl.find ctx.variants en) with
      | None ->
        did_you_mean ctx "E0104" p.pspan
          (sprintf "enum `%s` has no variant `%s`" en v)
          v (List.map fst (Hashtbl.find ctx.variants en));
        skip ()
      | Some payload ->
        deprecated_use ctx ~what:v ~key:(en ^ "." ^ v) p.pspan;
        let gen = (Hashtbl.find ctx.enums en).en_gen in
        let targs = List.map (fun _ -> fresh ()) gen in
        unify_at ctx p.pspan t (TNamed (en, targs));
        let ptys = List.map (subst (List.combine gen targs)) payload in
        let rest = List.exists is_rest args in
        let given = List.length args - if rest then 1 else 0 in
        if (if rest then given > List.length ptys else given <> List.length ptys) then begin
          err ctx "E0107" p.pspan
            (sprintf "variant `%s` has %d field%s, the pattern has %s%d" v (List.length ptys)
               (plural (List.length ptys)) (if rest then "at least " else "") given);
          skip ()
        end
        else List.iter2 (fun a pt -> check_pat ctx f pt a) (fill_rest args (List.length ptys)) ptys))

(* Patterns still unmatched, as source text. Single-field payloads are
   checked recursively; multi-field payloads only need one arm each. *)
and missing_arms ctx t pats =
  let rec flat p = match p.pdesc with PAs (q, _, _) -> flat q | POr alts -> List.concat_map flat alts | _ -> [ p ] in
  let pats = List.concat_map flat pats in
  if List.exists irrefutable pats then []
  else
    match repr t with
    | TNamed (n, _) when is_tuple_name n || Hashtbl.mem ctx.sfields n ->
      if exhaustive ctx (List.map (fun p -> [ p ]) pats) [ t ] then [] else [ "_" ]
    | TBool ->
      List.filter_map
        (fun b -> if List.exists (fun p -> p.pdesc = PBool b) pats then None else Some (string_of_bool b))
        [ true; false ]
    | TList el ->
      (* the lengths not covered: `[]`, `[_]`, ..., and `[_, .., ]` for the longer ones *)
      let rows = List.map (fun p -> [ p ]) pats in
      let m = list_longest rows in
      List.filter_map
        (fun l ->
          if exhaustive ctx (list_rows l rows) (List.init l (fun _ -> el)) then None
          else
            let items = List.init l (fun _ -> "_") @ if l > m then [ ".." ] else [] in
            Some ("[" ^ String.concat ", " items ^ "]"))
        (List.init (m + 2) Fun.id)
    | TNamed (n, args) when Hashtbl.mem ctx.variants n ->
      let gen = (Hashtbl.find ctx.enums n).en_gen in
      let env = List.combine gen args in
      List.concat_map
        (fun (v, payload) ->
          let rows =
            List.filter_map
              (fun p ->
                match p.pdesc with
                | PVariant (_, v', a) when v' = v ->
                  let a = fill_rest a (List.length payload) in
                  (* the wrong number of items, reported already: as if `_` *)
                  Some (if List.length a = List.length payload then a else List.map (fun _ -> { p with pdesc = PWild }) payload)
                | _ -> None)
              pats
          in
          match (payload, rows) with
          | _, [] ->
            [ (match payload with [] -> v | ps -> v ^ "(" ^ String.concat ", " (List.map (fun _ -> "_") ps) ^ ")") ]
          | [], _ -> []
          | [ pt ], _ ->
            let inner = List.filter_map (function [ p ] -> Some p | _ -> None) rows in
            List.map (fun m -> v ^ "(" ^ m ^ ")") (missing_arms ctx (subst env pt) inner)
          | _ -> if exhaustive ctx rows (List.map (subst env) payload) then [] else [ v ^ "(" ^ String.concat ", " (List.map (fun _ -> "_") payload) ^ ")" ])
        (Hashtbl.find ctx.variants n)
      @ if may_gain ctx n then [ "_" ] else []
    | TErr | TVar _ -> []
    | _ -> [ "_" ]

(* The longest list a list pattern at the head of these rows spells out,
   not counting a `..`: lists longer than that all match the same rows. *)
and list_longest rows =
  List.fold_left
    (fun m row ->
      match row with
      | { pdesc = PList ps; _ } :: _ -> max m (List.length (List.filter (fun p -> not (is_rest p)) ps))
      | _ -> m)
    0 (expand_heads rows)

(* The rows that match a list of length [l] at their head, with that list's
   [l] items in its place. *)
and list_rows l rows =
  List.filter_map
    (fun row ->
      match row with
      | [] -> None
      | p :: r -> ( match list_items l p with Some items -> Some (items @ r) | None -> None))
    (expand_heads rows)

(* What pattern [p] says of the items of a list of length [l]: one pattern
   each, or None when it does not match that length. *)
and list_items l (p : pat) =
  let wild = { pdesc = PWild; pspan = p.pspan } in
  match p.pdesc with
  | PWild | PBind _ -> Some (List.init l (fun _ -> wild))
  | PList ps -> (
    match list_parts ps with
    | before, None, _ -> if List.length before = l then Some before else None
    | before, Some _, after ->
      let k = List.length before + List.length after in
      if k <= l then Some (before @ List.init (l - k) (fun _ -> wild) @ after) else None)
  | _ -> None

(* Each row whose first pattern is an or-pattern becomes one row per
   alternative; a name given with `as` is left out. *)
and expand_heads rows =
  List.concat_map
    (function
      | { pdesc = POr alts; _ } :: r -> expand_heads (List.map (fun a -> a :: r) alts)
      | { pdesc = PAs (q, _, _); _ } :: r -> expand_heads [ q :: r ]
      | row -> [ row ])
    rows

(* Do the rows of patterns cover every value of the column types? *)
and exhaustive ctx (rows : pat list list) (tys : ty list) : bool =
  not (useful ~unknown:false ctx rows (List.map (fun _ -> { pdesc = PWild; pspan = Span.dummy }) tys) tys)

(* Does the row of patterns [q] match some value that none of [rows] does?
   The classic matrix check, splitting on the first column's constructors:
   enum variants, `true` and `false`, a tuple's one shape, a list's lengths;
   Int and Str literals never cover their type. [unknown] is the answer
   where a type is not known (after an error). *)
and useful ~unknown ctx (rows : pat list list) (q : pat list) (tys : ty list) : bool =
  match (q, tys) with
  | [], _ | _, [] -> rows = []
  | qh :: qr, t :: rest_tys -> (
    let rows = expand_heads rows in
    let wild p = match p.pdesc with PWild | PBind _ -> true | _ -> false in
    let wilds n = List.init n (fun _ -> { pdesc = PWild; pspan = Span.dummy }) in
    (* rows (and q) specialised to a constructor with [n] arguments *)
    let special matches n =
      List.filter_map
        (function
          | p :: r when wild p -> Some (wilds n @ r)
          | p :: r -> (
            match matches p with
            | Some ps when List.length ps = n -> Some (ps @ r)
            | Some _ -> Some (wilds n @ r) (* the wrong number of items, reported already *)
            | None -> None)
          | [] -> None)
        rows
    in
    let go matches args =
      let n = List.length args in
      if wild qh then useful ~unknown ctx (special matches n) (wilds n @ qr) (args @ rest_tys)
      else
        match matches qh with
        | Some ps when List.length ps = n -> useful ~unknown ctx (special matches n) (ps @ qr) (args @ rest_tys)
        | _ -> unknown
    in
    (* a `_` against constructors the rows do not all name: the rows that
       start with `_` decide, since some value has a constructor no other row
       matches (this also keeps a recursive type from being unfolded forever) *)
    let default () = useful ~unknown ctx (List.filter_map (function p :: r when wild p -> Some r | _ -> None) rows) qr rest_tys in
    let heads = List.filter_map (function p :: _ when not (wild p) -> Some p | _ -> None) rows in
    match qh.pdesc with
    | POr alts -> List.exists (fun a -> useful ~unknown ctx rows (a :: qr) tys) alts
    | PAs (q, _, _) -> useful ~unknown ctx rows (q :: qr) tys
    | _ -> (
      match repr t with
      | TNamed (n, args) when is_tuple_name n ->
        go (fun p -> match p.pdesc with PTuple ps -> Some (fill_rest ps (List.length args)) | _ -> None) args
      | TNamed (n, targs) when Hashtbl.mem ctx.sfields n ->
        (* a struct has one shape: its fields, in declaration order *)
        let fields = Hashtbl.find ctx.sfields n in
        let env = List.combine (Hashtbl.find ctx.structs n).st_gen targs in
        go
          (fun p -> match p.pdesc with PStruct (_, _, fs, _) -> Some (struct_items fs (List.map fst fields) p.pspan) | _ -> None)
          (List.map (fun (_, ft) -> subst env ft) fields)
      | TBool -> (
        let one b = go (fun p -> if p.pdesc = PBool b then Some [] else None) [] in
        let named b = List.exists (fun p -> p.pdesc = PBool b) heads in
        match qh.pdesc with
        | PBool b -> one b
        | _ when wild qh -> if named true && named false then one true || one false else default ()
        | _ -> unknown)
      | TNamed (n, targs) when Hashtbl.mem ctx.variants n -> (
        let env = List.combine (Hashtbl.find ctx.enums n).en_gen targs in
        let one (v, payload) =
          let ptys = List.map (subst env) payload in
          go (fun p -> match p.pdesc with PVariant (_, v', a) when v' = v -> Some (fill_rest a (List.length ptys)) | _ -> None) ptys
        in
        let vs = Hashtbl.find ctx.variants n in
        let named (v, _) = List.exists (fun p -> match p.pdesc with PVariant (_, v', _) -> v' = v | _ -> false) heads in
        match qh.pdesc with
        | PVariant (_, v, _) -> ( match List.assoc_opt v vs with Some payload -> one (v, payload) | None -> unknown)
        (* a variant the enum may gain is one no row names *)
        | _ when wild qh -> if List.for_all named vs && not (may_gain ctx n) then List.exists one vs else default ()
        | _ -> unknown)
      | TList el ->
        let m = list_longest ([ qh ] :: rows) in
        let lengths = List.init (m + 2) Fun.id in
        let at l = useful ~unknown ctx (list_rows l rows) in
        if wild qh then
          (* the lengths up to the longest pattern, and one past it for all the longer ones *)
          if List.for_all (fun l -> List.exists (fun p -> list_items l p <> None) heads) lengths then
            List.exists (fun l -> at l (wilds l @ qr) (List.init l (fun _ -> el) @ rest_tys)) lengths
          else default ()
        else if (match qh.pdesc with PList _ -> false | _ -> true) then unknown
        else
          List.exists
            (fun l ->
              match list_items l qh with
              | Some items -> at l (items @ qr) (List.init l (fun _ -> el) @ rest_tys)
              | None -> false)
            lengths
      | TErr | TVar _ -> unknown
      | _ -> (
        (* Int, Str, Float and the like: literals never cover the type *)
        match qh.pdesc with
        | PInt _ | PStr _ | PBool _ ->
          useful ~unknown ctx
            (List.filter_map (function p :: r when wild p || p.pdesc = qh.pdesc -> Some r | _ -> None) rows)
            qr rest_tys
        | _ when wild qh -> default ()
        | _ -> unknown)))

and check_select ctx f arms sp =
  let defaults = List.filter (fun a -> a.sop = SelDefault) arms in
  if List.length defaults > 1 then err ctx "E0106" sp "`select` has more than one `_` arm";
  List.iter
    (fun a -> if a.sop = SelDefault && a.sguard <> None then err ctx "E0003" a.sspan_ "the `_` arm of a `select` cannot have a guard")
    arms;
  if List.length defaults = List.length arms then
    err ctx "E0003" sp "`select` needs at least one channel arm: `v = ch.recv() => ...` or `ch.send(x) => ...`";
  let afters = List.filter (fun a -> match a.sop with SelAfter _ -> true | _ -> false) arms in
  if afters <> [] && defaults <> [] then
    err ctx "E0003" (List.hd afters).sspan_ "a `select` with a `_` arm never waits, so it cannot also have a `clock.after` timeout";
  let rt = fresh () in
  let chan_el ch =
    let ct = check_expr ctx f ch in
    match repr ct with
    | TChan el -> el
    | TErr -> TErr
    | TVar _ -> let el = fresh () in unify_at ctx ch.espan (TChan el) ct; el
    | t -> err ctx "E0201" ch.espan (sprintf "`select` works on channels, found `%s`" (show t)); TErr
  in
  List.iter
    (fun a ->
      Option.iter (fun g -> expect ctx f g TBool) a.sguard;
      push f;
      (match a.sop with
       | SelRecv (b, ch) ->
         let el = chan_el ch in
         Option.iter (fun (n, nsp) -> bind f n { vty = opt el; vmut = false; vspan = nsp; vkind = KPat }) b
       | SelSend (ch, v) -> let el = chan_el ch in expect ctx f v el
       | SelAfter (clk, ms) ->
         (match repr (check_expr ctx f clk) with
          | TCap Clock | TErr -> ()
          | TVar _ as t -> unify_at ctx clk.espan (TCap Clock) t
          | t ->
            err ctx "E0201" clk.espan
              ~notes:[ "a timeout arm is `clock.after(ms) => ...`, with the `Clock` from `root.clock`" ]
              (sprintf "`after` in a `select` needs a `Clock`, found `%s`" (show t)));
         expect ctx f ms TInt
       | SelDefault -> ());
      expect ctx f a.sbody rt;
      pop f)
    arms;
  rt

and check_block ctx f b =
  push f;
  let diverges = List.fold_left (fun d s -> check_stmt ctx f s || d) false b.stmts in
  let t = match b.tail with Some e -> check_expr ctx f e | None -> if diverges then fresh () else TUnit in
  pop f;
  t

(* A block checked against the type its value must have. *)
and expect_block ctx f b want =
  push f;
  let diverges = List.fold_left (fun d s -> check_stmt ctx f s || d) false b.stmts in
  (match b.tail with
   | Some e -> expect ctx f e want
   | None -> if not diverges then unify_at ctx { b.bspan with lo = max b.bspan.lo (b.bspan.hi - 1) } want TUnit);
  pop f

(* Returns true when the statement never falls through. *)
and check_stmt ctx f s : bool =
  match s.sdesc with
  | SLet (_, n, nsp, Some { tdesc = TyName (tn, []); _ }, e) when String.starts_with ~prefix:"$assign" n && is_tuple_name tn ->
    (* the right side of `(a, b) = e`, expanded when modules load; the
       annotation `#tupleN` says how many parts the left side takes *)
    let k = int_of_string (String.sub tn 6 (String.length tn - 6)) in
    let t = check_expr ctx f e in
    let t =
      match repr t with
      | TNamed (tn', ts) when is_tuple_name tn' && List.length ts = k -> t
      | TErr -> TErr
      | TVar _ ->
        let u = TNamed (tn, List.init k (fun _ -> fresh ())) in
        unify_at ctx e.espan u t;
        u
      | t' ->
        err ctx "E0211" e.espan
          (sprintf "the left side assigns %d values, but the right side is `%s`" k (show t'))
          ~notes:
            [ sprintf "the right side of `(%s) = value` must be a tuple of %d items"
                (String.concat ", " (List.init k (fun i -> String.make 1 (Char.chr (97 + (i mod 26))))))
                k ];
        TErr
    in
    bind f n { vty = t; vmut = false; vspan = nsp; vkind = KLet };
    false
  | SLet (m, n, nsp, ann, e) ->
    let t =
      match ann with
      | Some te ->
        let at = resolve ctx f.genv te in
        expect ctx f e at;
        at
      | None -> check_expr ctx f e
    in
    (* known before the name is bound: `let c = c.only("z")` narrows the old `c` *)
    (if not m then match known_foreign f e with Some s -> foreign_known := ((n, nsp), s) :: !foreign_known | None -> ());
    bind f n { vty = t; vmut = m; vspan = nsp; vkind = KLet };
    false
  | SAssign (lhs, rhs) ->
    check_place ctx f lhs;
    let is_group = match lhs.edesc with EVar n -> (match lookup f n with Some (v, _) -> v.vkind = KGroup | None -> false) | _ -> false in
    let was = lhs.edesc in
    let lt = if is_group then TErr else check_expr ctx f lhs in
    check_target ~assign:true ~was ctx f lhs;
    let lt = match lhs.edesc with EBlock _ -> TErr | _ -> lt in
    expect ctx f rhs lt;
    false
  | SExpr e -> ignore (check_expr ctx f e); false
  | SReturn (Some e) when f.yield_ty <> None && f.yield_ty <> Some TErr ->
    err ctx "E0134" s.sspan "a generator's `return` takes no value: it ends the values it hands out"
      ~notes:[ "hand the value out first with `yield`, then `return`" ];
    ignore (check_expr ctx f e);
    true
  | SReturn eo ->
    if f.in_defer > 0 then err ctx "E0115" s.sspan "`return` cannot leave a `defer` body"
    else if f.in_group > 0 then
      err ctx "E0311" s.sspan "`return` cannot leave a `group` block early; every task must finish first";
    (match eo with
     | Some e -> expect ctx f e f.ret_ty
     | None -> unify_at ctx s.sspan f.ret_ty TUnit);
    true
  | SWhile (c, b) ->
    expect ctx f c TBool;
    f.loops <- f.loops + 1;
    ignore (check_block ctx f b);
    f.loops <- f.loops - 1;
    false
  | SLetPat _ | SForPat _ | SLetElse _ | SWhileLet _ -> failwith "destructuring is expanded when modules load"
  | SLabelled _ | SBreakTo _ | SContinueTo _ -> failwith "labels are expanded when modules load"
  | SFor (n, nsp, e, b) ->
    let t = check_expr ctx f e in
    let el =
      match repr t with
      | TList a | TArray (a, _) | TDyn ("Iter", [ a ]) -> a
      | TErr -> TErr
      | TVar _ ->
        let a = fresh () in
        unify_at ctx e.espan (TList a) t;
        a
      | t ->
        err ctx "E0201" e.espan
          (sprintf "`for` can only iterate over a `List` or an `Iter`, found `%s`" (show t))
          ~notes:(if t = TStr then [ "use `.lines()` or `.split(...)` to get a `List[Str]`" ] else []);
        TErr
    in
    push f;
    bind f n { vty = el; vmut = false; vspan = nsp; vkind = KPat };
    f.loops <- f.loops + 1;
    ignore (check_block ctx f b);
    f.loops <- f.loops - 1;
    pop f;
    false
  | SYield e ->
    (match f.yield_ty with
     | None ->
       err ctx "E0134" s.sspan "`yield` cannot hand out a value from a closure; only a function can be a generator"
         ~notes:[ "write a function that returns `Iter[T]` and call it from the closure" ];
       ignore (check_expr ctx f e)
     | Some t ->
       if f.in_defer > 0 then err ctx "E0134" s.sspan "`yield` cannot hand out a value from a `defer` body"
       else if f.in_group > 0 then
         err ctx "E0134" s.sspan "`yield` cannot hand out a value from inside a `group` block; every task must finish first"
           ~notes:[ "collect what the tasks make, and yield it after the group" ];
       expect ctx f e t);
    false
  | SBreak | SContinue ->
    if f.loops = 0 then
      if f.in_defer > 0 then err ctx "E0115" s.sspan "`break` and `continue` cannot leave a `defer` body"
      else err ctx "E0208" s.sspan "`break` and `continue` can only be used inside a loop";
    true
  | SDefer b ->
    (* the body runs when the block is left: it sees the names in scope here,
       and nothing in it may leave it; its value is dropped *)
    let saved = f.loops in
    f.loops <- 0;
    f.in_defer <- f.in_defer + 1;
    ignore (check_block ctx f b);
    f.in_defer <- f.in_defer - 1;
    f.loops <- saved;
    false

(* ---------- program ---------- *)

let check_main ctx (d : fn_decl) (s : fsig) =
  let ok_params = match s.ps with [] -> true | [ t ] -> repr t = TCap Root | _ -> false in
  let ok_ret =
    match repr s.ret with
    | TUnit | TInt -> true
    | TNamed ("Result", [ t; _ ]) -> (match repr t with TUnit | TInt -> true | _ -> false)
    | _ -> false
  in
  if s.gen <> [] || not (ok_params && ok_ret) || List.exists (fun p -> p.prm_mut) d.fn_params then
    err ctx "E0303" d.fn_span "`main` has the wrong signature"
      ~notes:[ "write `fn main(root: Root)`, `fn main(root: Root) -> Int` (the exit code) or `fn main(root: Root) -> Result[(), E]`" ]

(* Map keys: Int, Str, Bool, and tuples, structs and enums made of them.
   Returns the first type in the way, if any. *)
let unkeyable ctx t : ty option =
  let seen = Hashtbl.create 8 in
  let rec go t =
    match repr t with
    | TInt | TStr | TBytes | TBool | TFixed _ | TVar _ | TErr -> None
    | TParam g when bounded g "Key" -> None
    | TNamed (n, args) as nt -> (
      let key = show nt in
      if Hashtbl.mem seen key then None
      else begin
        Hashtbl.replace seen key ();
        match Hashtbl.find_opt ctx.structs n with
        | Some s ->
          let env = List.combine s.st_gen args in
          List.find_map (fun (_, ft) -> go (subst env ft)) (Option.value ~default:[] (Hashtbl.find_opt ctx.sfields n))
        | None -> (
          match Hashtbl.find_opt ctx.enums n with
          | Some e ->
            let env = List.combine e.en_gen args in
            List.find_map (fun (_, ps) -> List.find_map (fun p -> go (subst env p)) ps) (Option.value ~default:[] (Hashtbl.find_opt ctx.variants n))
          | None -> Some nt)
      end)
    | t -> Some t
  in
  go t

(* A bound failure written in several places in one function (its result
   type, and the literal in its body that builds the value) is reported once,
   at the first. [fn_extents]: each function's span, from its name to the end
   of its body, set by check_program. *)
let reported_bounds : (string * int * string * string * string, unit) Hashtbl.t = Hashtbl.create 8
let fn_extents : (string * int * int) list ref = ref []

(* The start of the function [sp] lies in, or [sp]'s own start outside any. *)
let enclosing_fn (sp : Span.t) =
  match List.find_opt (fun (f, lo, hi) -> f = sp.file && lo <= sp.lo && sp.hi <= hi) !fn_extents with
  | Some (_, lo, _) -> lo
  | None -> sp.lo

let check_pending ctx =
  List.iter
    (fun (sp, k) ->
      match unkeyable ctx k with
      | None -> ()
      | Some t ->
        let inner =
          match fn_via k with
          | Some p -> sprintf " (it holds a function through `%s`)" p
          | None -> if show t = show (repr k) then "" else sprintf " (it holds `%s`)" (show t)
        in
        err ctx "E0113" sp (sprintf "`%s` cannot be a map key%s" (show (repr k)) inner)
          ~notes:("keys are Int, Str, Bool, and tuples, structs and enums made of them; Float, List and Map cannot be keys"
                  :: match t with TParam g -> [ sprintf "a type parameter can be a key with the bound `[%s: Key]`" g ] | _ -> []))
    !map_keys;
  map_keys := [];
  (* calls of functions generic over a `Simd`'s lanes: the lanes passed fit *)
  List.iter
    (fun (sp, t, b, fname, g) ->
      let shown = sprintf "`%s` makes `Simd`s of `%s` lanes up to %d byte%s each" fname g b (if b = 1 then "" else "s") in
      match repr t with
      | TLen n when not (List.mem n simd_counts) ->
        err ctx "E0201" sp (sprintf "`%s` is a number of `Simd` lanes in `%s`, and %d is not 2, 4, 8, 16, 32 or 64" g fname n)
      | TLen n when n * b > 64 -> err ctx "E0201" sp (sprintf "%s, and %d of them are %d bytes, more than 64" shown n (n * b))
      | TParam h -> (
        match Hashtbl.find_opt param_lanes h with
        | Some b' when b' >= b -> ()
        | _ ->
          err ctx "E0201" sp (sprintf "%s, and `%s` could be too many for that" shown h)
            ~notes:[ sprintf "give this function's signature a `Simd` of `%s` lanes of %d byte%s, so that its calls check it" h b (if b = 1 then "" else "s") ])
      | _ -> ())
    (List.rev !lanes_pending);
  lanes_pending := [];
  List.iter (fun (sp, t, name) -> refuse_compare ctx sp name t) (List.rev !compared);
  if !cur_fn <> "" then begin
    (* a generic function's result made with this use's type arguments:
       `wrap(atomic(1))` where `fn wrap[T](x: T) -> Box[T]` makes a
       `Box[Atomic]` *)
    List.iter
      (fun (sp, g, env) ->
        match Hashtbl.find_opt ctx.fns g with
        | Some s ->
          let made u =
            match repr u with
            | TNamed (n, _) when own_type ctx n && params_in [] u <> [] && refused storing (subst env u) <> None -> Some (subst env u)
            | _ -> None
          in
          Option.iter (fun t -> stored := (sp, t) :: !stored) (find_map made s.ret)
        | None -> ())
      (List.rev !uses_here);
    check_stored ctx;
    let ps = List.fold_left params_in [] (List.rev_map (fun (_, t, _) -> t) !compared @ List.rev !eq_types) in
    if ps <> [] then Hashtbl.replace compares_direct !cur_fn ps;
    List.iter (fun (sp, g, env) -> generic_uses := (!cur_fn, sp, g, List.map (fun (p, t) -> (p, resolved t)) env) :: !generic_uses) (List.rev !uses_here)
  end;
  eq_types := [];
  uses_here := [];
  compared := [];
  let ps = List.rev !pending in
  pending := [];
  List.iter
    (fun (sp, t, ((i, _) as b), g) ->
      let key = (sp.Span.file, enclosing_fn sp, show (repr t), show_bound b, g) in
      if not (Hashtbl.mem reported_bounds key) then
      let why =
        match i with
        | "Ordered" ->
          Option.map
            (fun u ->
              let shown = match fn_via t with Some p -> sprintf "`%s` (it holds a function through `%s`)" (show (repr t)) p | None -> sprintf "`%s`" (show u) in
              sprintf "%s has no order: numbers, strings, Bool, and lists, tuples, structs and enums of them are ordered" shown)
            (unordered ctx t)
        | "Key" ->
          Option.map
            (fun u ->
              let shown = match fn_via t with Some p -> sprintf "`%s` (it holds a function through `%s`)" (show (repr t)) p | None -> sprintf "`%s`" (show u) in
              sprintf "%s cannot be a map key: keys are Int, Str, Bytes, Bool, and tuples, structs and enums of them" shown)
            (unkeyable ctx t)
        | _ -> (
          match satisfies ctx ~file:sp.file t b with
          | None when Hashtbl.mem iface_self_contracts i -> (
            (* its contracts call the value's methods, which must only compute *)
            let t = repr t in
            let what =
              match held t with
              | Some h -> Some h
              | None ->
                if has_fn t then Some (sprintf "`%s` holds a function" (show t))
                else if has_chan t then Some (sprintf "`%s` holds a channel, `Atomic` or `Shared`" (show t))
                else None
            in
            match what with
            | Some h ->
              Hashtbl.replace reported_bounds key ();
              err ctx "E0142" sp
                (sprintf "`%s` cannot be used for `%s`, required of `%s`: %s, and the interface's contracts call its methods" (show t) (show_bound b) g h)
                ~notes:[ "a contract only computes, so the value it reads holds no capability, function or channel" ];
              None
            | None -> None)
          | why -> why)
      in
      match why with
      | None -> ()
      | Some why ->
        Hashtbl.replace reported_bounds key ();
        err ctx "E0111" sp
          (if List.mem i builtin_bounds then sprintf "`%s` does not satisfy `%s`, required of `%s`" (show (repr t)) i g
           else sprintf "`%s` does not satisfy interface `%s`, required of `%s`" (show (repr t)) (show_bound b) g)
          ~notes:(why :: match repr t with TParam p when List.mem i builtin_bounds -> [ sprintf "add the bound: `[%s: %s]`" p i ] | _ -> []))
    ps

(* The bounds a function's parameter types give its type parameters: in
   `fn insert[T](self: Sorted[T], x: T)`, T has the bounds of `Sorted`'s
   parameter, since every `Sorted` value was checked where it was made. Not
   the result type: a function that makes one must declare the bounds. *)
let implied_bounds ctx gen ts =
  let acc = ref [] in
  let add g b =
    let prev = Option.value ~default:[] (List.assoc_opt g !acc) in
    if not (List.mem b prev) then acc := (g, prev @ [ b ]) :: List.remove_assoc g !acc
  in
  let rec walk t =
    match repr t with
    | TNamed (n, args) ->
      (match Hashtbl.find_opt type_bounds n with
       | Some (tg, bs) when List.length tg = List.length args ->
         let env = List.combine tg args in
         List.iter
           (fun (p, pbs) -> match repr (List.assoc p env) with TParam g when List.mem g gen -> List.iter (fun b -> add g (subst_bound env b)) pbs | _ -> ())
           bs
       | _ -> ());
      List.iter walk args
    | TList a | TChan a | TShared a | TGroup a | TArray (a, _) -> walk a
    | TMap (k, v) -> walk k; walk v
    | TFn (ps, r) -> List.iter walk ps; walk r
    | TDyn (_, xs) -> List.iter walk xs
    | _ -> ()
  in
  ignore ctx;
  List.iter walk ts;
  List.rev !acc

let merge_bounds a b =
  List.fold_left
    (fun acc (g, bs) ->
      let prev = Option.value ~default:[] (List.assoc_opt g acc) in
      let extra = List.filter (fun x -> not (List.mem x prev)) bs in
      if List.mem_assoc g acc then List.map (fun (h, p) -> if h = g then (h, p @ extra) else (h, p)) acc else acc @ [ (g, extra) ])
    a b

(* The `yield`s of a body outside its closures, last first: where each is,
   and whether a `defer` before it, in a block around it, waits to run. *)
let rec gen_yields_block deferred (b : block) acc =
  let d = ref deferred in
  let acc =
    List.fold_left
      (fun acc s ->
        match s.sdesc with
        | SYield x -> (s.sspan, !d) :: gen_yields_expr !d x acc
        | SDefer b -> d := true; gen_yields_block true b acc
        | SWhile (c, b) | SFor (_, _, c, b) | SForPat (_, c, b) -> gen_yields_block !d b (gen_yields_expr !d c acc)
        | SLet (_, _, _, _, x) | SExpr x | SLetPat (_, x) -> gen_yields_expr !d x acc
        | SAssign (a, x) -> gen_yields_expr !d x (gen_yields_expr !d a acc)
        | SReturn x -> (match x with Some x -> gen_yields_expr !d x acc | None -> acc)
        | SLetElse (_, x, b) -> (match b with Some b -> gen_yields_block !d b (gen_yields_expr !d x acc) | None -> gen_yields_expr !d x acc)
        | SWhileLet (_, b) -> gen_yields_block !d b acc
        | SBreak | SContinue -> acc
        | SLabelled _ | SBreakTo _ | SContinueTo _ -> failwith "labels are expanded when modules load")
      acc b.stmts
  in
  match b.tail with Some x -> gen_yields_expr !d x acc | None -> acc

and gen_yields_expr d (e : expr) acc =
  match e.edesc with
  | EClosure _ -> acc
  | EBlock b -> gen_yields_block d b acc
  | EIf (c, b, els) ->
    let acc = gen_yields_block d b (gen_yields_expr d c acc) in
    (match els with Some x -> gen_yields_expr d x acc | None -> acc)
  | EGroup (_, _, u, b) -> gen_yields_block d b (List.fold_left (fun acc x -> gen_yields_expr d x acc) acc (until_exprs u))
  | _ -> List.fold_left (fun acc x -> gen_yields_expr d x acc) acc (expr_kids e)

(* A function's contracts only compute (SPEC 4): the conditions of
   `f$requires` and `f$ensures` (Modules.contracts) may not read a parameter
   that holds a capability, a function or a channel, which would let a
   check act on the world or run code it was handed. *)
let contract_purity ctx (d : fn_decl) (s : fsig) =
  if String.ends_with ~suffix:"$requires" d.fn_name || String.ends_with ~suffix:"$ensures" d.fn_name then begin
    let rec first n (e : expr) =
      match e.edesc with
      | EVar m when m = n -> Some e.espan
      | EClosure (_, body) -> first n body
      | _ -> List.find_map (first n) (expr_kids e)
    in
    List.iter2
      (fun p t ->
        let what =
          if caps_in t [] <> [] then Some "holds a capability"
          else if has_fn t then Some "holds a function"
          else if has_chan t then Some "holds a channel, `Atomic` or `Shared`"
          else None
        in
        match what with
        | None -> ()
        | Some what -> (
          match List.find_map (first p.prm_name) (block_kids d.fn_body) with
          | Some sp ->
            err ctx "E0142" sp
              (sprintf "a contract cannot read `%s`: its type `%s` %s, and a condition only computes" (if String.starts_with ~prefix:"old$" p.prm_name then "old(...)" else p.prm_name) (show t) what)
              ~notes:[ "check what the value is, not what it does: test a plain field of it, or move the check into the body" ]
          | None -> ()))
      d.fn_params s.ps
  end

let check_fn ctx (d : fn_decl) (s : fsig) =
  cur_bounds := Option.value ~default:[] (Hashtbl.find_opt fn_cur_bounds d.fn_name);
  Hashtbl.reset param_kinds; Hashtbl.reset param_lanes;
  List.iter (fun (g, k) -> Hashtbl.replace param_kinds g k) (Option.value ~default:[] (Hashtbl.find_opt fn_kinds d.fn_name));
  List.iter (fun (g, b) -> Hashtbl.replace param_lanes g b) (Option.value ~default:[] (Hashtbl.find_opt fn_lanes d.fn_name));
  lanes_frozen := true;
  lanes_pending := [];
  pending := [];
  to_infer := [];
  map_keys := [];
  compared := [];
  stored := [];
  eq_types := [];
  uses_here := [];
  cur_fn := d.fn_name;
  (* a `mut` one is the caller's place: the function runs callbacks, pure if or not *)
  cb_params := List.filter_map (fun (p, t) -> match repr t with TFn _ when not p.prm_mut -> Some (p.prm_name, p.prm_span) | _ -> None) (zip d.fn_params s.ps);
  cb_escaped := false;
  cb_passes := [];
  refs_here := [];
  foreign_known := [];
  Fun.protect ~finally:(fun () ->
      check_pending ctx;
      lanes_frozen := false;
      Hashtbl.replace cb_uses d.fn_name (!cb_escaped, List.rev !cb_passes);
      Hashtbl.replace fn_refs d.fn_name (List.rev !refs_here);
      cb_params := [];
      cur_fn := "") @@ fun () ->
  let genv = List.map (fun g -> (g, TParam g)) d.fn_gen in
  let scope = { vars = Hashtbl.create 8; barrier = false } in
  List.iter2
    (fun p t -> Hashtbl.replace scope.vars p.prm_name { vty = t; vmut = p.prm_mut; vspan = p.prm_span; vkind = KParam })
    d.fn_params s.ps;
  contract_purity ctx d s;
  let yields = gen_yields_block false d.fn_body [] in
  let gen = if yields = [] then None else (match repr s.ret with TDyn ("Iter", [ t ]) -> Some t | _ -> None) in
  if yields <> [] && gen = None then begin
    let sp = fst (List.hd (List.rev yields)) in
    err ctx "E0134" sp
      (sprintf "`yield` makes `%s` a generator, so it returns `Iter[T]`, not `%s`" d.fn_name (show s.ret))
      ~notes:[ "declare what it hands out, as in `fn " ^ d.fn_name ^ "(...) -> Iter[Int]`" ]
  end;
  if gen <> None then begin
    List.iter (fun (sp, deferred) -> if deferred then err ctx "E0134" sp "`yield` cannot hand out a value while a `defer` waits to run"
      ~notes:[ "a generator may be dropped before it ends, and its `defer` would never run; run the cleanup before `yield`, or in the code that reads the values" ]) (List.rev yields);
    List.iter2 (fun p t -> if p.prm_mut then err ctx "E0134" p.prm_span (sprintf "a generator cannot take `mut %s`: it runs after the call returns, when the caller's place is gone" p.prm_name)
      ~notes:[ "take the value, and hand out what changes" ] else ignore t) d.fn_params s.ps
  end;
  let f = { ret_ty = (if gen <> None then TUnit else s.ret); scopes = [ scope ]; loops = 0; genv; in_group = 0; in_defer = 0; ret_te = d.fn_ret; yield_ty = (if yields = [] then None else Some (Option.value ~default:TErr gen)) } in
  (* a default is checked here, once, against a type that is the same at
     every call: one without the function's type parameters *)
  List.iter2
    (fun p t ->
      match p.prm_default with
      | Some dv when Types.exists (fun u -> match u with TParam _ -> true | _ -> false) t ->
        err ctx "E0123" dv.espan
          (sprintf "`%s` cannot have a default: its type `%s` uses a type parameter" p.prm_name (show t))
          ~notes:[ "a default is checked once, so its type must be the same at every call" ]
      | Some dv -> expect ctx { f with scopes = [] } dv t
      | None -> ())
    d.fn_params s.ps;
  match repr s.ret with
  | _ when gen <> None ->
    let bt = check_block ctx f d.fn_body in
    (try unify TUnit bt
     with Mismatch ->
       let sp = match d.fn_body.tail with Some e -> e.espan | None -> d.fn_body.bspan in
       err ctx "E0134" sp (sprintf "a generator's body has no value, but this has type `%s`" (show bt))
         ~notes:[ "hand it out with `yield`" ])
  | t when has_dyn t -> expect_block ctx f d.fn_body s.ret (* the body's value becomes `dyn`, branch by branch *)
  | _ when (match d.fn_body.tail with Some x -> needs_type x | None -> false)
           || has_refined s.ret
           || (match (d.fn_body.tail, repr s.ret) with Some { edesc = EInt _ | EFloat _ | EList _ | EUn (Neg, { edesc = EInt _ | EFloat _; _ }); _ }, (TFixed _ | TList (TFixed _) | TFloat32 | TList TFloat32) -> true | _ -> false) ->
    (* a closure in the body's value takes its types from the return type *)
    expect_block ctx f d.fn_body s.ret
  | _ ->
  let bt = check_block ctx f d.fn_body in
  try unify s.ret (widened bt s.ret)
  with Mismatch ->
    let b = d.fn_body in
    let sp = match b.tail with Some e -> e.espan | None -> { b.bspan with lo = b.bspan.hi - 1 } in
    let notes =
      match (repr s.ret, repr bt) with
      | TUnit, _ -> [ sprintf "add `-> %s` to the signature, or end the body with a statement" (show bt) ]
      | _, TUnit -> [ "the last expression of a body is its value; add it, or use `return`" ]
      | _ -> []
    in
    err ctx ~notes "E0201" sp
      (sprintf "`%s` returns `%s`, but its body has type `%s`" (String.map (fun c -> if c = '$' then '.' else c) d.fn_name) (show s.ret) (show bt))

(* True when [x] is the declaration registered under [name] (not a duplicate). *)
let registered tbl name x = match Hashtbl.find_opt tbl name with Some y -> y == x | None -> false

(* E0117: a struct or enum that holds itself, directly or through other
   types, with type arguments that grow at each level: `Nested[T]` holding
   `Nested[List[T]]` needs `Nested[List[List[T]]]` inside that, and so on,
   a new type at each level that no build can finish. Each type parameter
   is a node; a type's field or variant that holds `F[.., arg, ..]` links
   each parameter `arg` mentions to `F`'s parameter there, a link that grows
   when `arg` is not that parameter alone. A growing link on a cycle is the
   error, reported on the declaration that holds it. Holding itself with
   other arguments that do not grow (`S[T]` holding `S[Int]`) is a finite set
   of types, and fine. Returns the names reported. *)
let check_growing ctx items =
  let decls =
    List.filter_map
      (function
        | IStruct s when registered ctx.structs s.st_name s ->
          let fs = Option.value ~default:[] (Hashtbl.find_opt ctx.sfields s.st_name) in
          Some
            ( s.st_name,
              s.st_gen,
              List.filter_map (fun (f, fsp, _) -> Option.map (fun t -> ("field", f, fsp, t)) (List.assoc_opt f fs)) s.st_fields )
        | IEnum e when registered ctx.enums e.en_name e ->
          let vs = Option.value ~default:[] (Hashtbl.find_opt ctx.variants e.en_name) in
          Some
            ( e.en_name,
              e.en_gen,
              List.concat_map
                (fun (v, vsp, _) -> List.map (fun t -> ("variant", v, vsp, t)) (Option.value ~default:[] (List.assoc_opt v vs)))
                e.en_variants )
        | _ -> None)
      items
  in
  let gens_of n = List.find_map (fun (m, gs, _) -> if m = n then Some gs else None) decls in
  (* (from, to, grows, kind, part, span, held) *)
  let links =
    List.concat_map
      (fun (d, gs, parts) ->
        List.concat_map
          (fun (kind, part, sp, t) ->
            let held = List.rev (fold (fun acc u -> u :: acc) [] t) in
            List.concat_map
              (fun u ->
                match repr u with
                | TNamed (f, args) -> (
                  match gens_of f with
                  | Some fgs when List.length fgs = List.length args ->
                    List.concat
                      (List.map2
                         (fun h arg ->
                           List.filter_map
                             (fun g ->
                               if find_map (fun x -> match repr x with TParam p when p = g -> Some () | _ -> None) arg <> None then
                                 Some ((d, g), (f, h), (match repr arg with TParam p -> p <> g | _ -> true), kind, part, sp, u)
                               else None)
                             gs)
                         fgs args)
                  | _ -> [])
                | _ -> [])
              held)
          parts)
      decls
  in
  (* whether parameter [b] is reached from [a] by the links *)
  let reaches a b =
    let rec go seen = function
      | [] -> false
      | x :: _ when x = b -> true
      | x :: rest when List.mem x seen -> go seen rest
      | x :: rest -> go (x :: seen) (rest @ List.filter_map (fun (from, to_, _, _, _, _, _) -> if from = x then Some to_ else None) links)
    in
    go [] [ a ]
  in
  List.filter_map
    (fun (d, _, _) ->
      match List.find_opt (fun ((from, to_, grows, _, _, _, _)) -> fst from = d && grows && reaches to_ from) links with
      | Some (_, (f, _), _, kind, part, sp, u) ->
        let again = if f = d then "" else sprintf ", which holds `%s` again" d in
        err ctx "E0117" sp
          (sprintf "`%s` holds itself with type arguments that grow: %s `%s` holds `%s`%s" d kind part (show u) again)
          ~notes:
            [ "each level would be a new type, without end; hold it with its own type parameters, as `Tree[T]` holds `List[Tree[T]]`, or with fixed ones" ];
        Some d
      | None -> None)
    decls

(* E0110: `self` is only the first parameter of a method on a struct or enum
   declared in the program. *)
let check_self ctx d ps =
  List.iteri
    (fun i p ->
      if p.prm_name = "self" && i > 0 then
        err ctx "E0110" p.prm_span "`self` can only be the first parameter, which makes the function a method")
    d.fn_params;
  match (d.fn_params, ps) with
  | { prm_name = "self"; prm_span; _ } :: _, t0 :: _ when d.fn_test = None -> (
    let builtin n = List.mem n [ "Option"; "Result"; "IoError"; "ProcessOutput"; "HttpResponse"; "Handle" ] in
    match t0 with
    | TNamed (n, _) when (Hashtbl.mem ctx.structs n || Hashtbl.mem ctx.enums n) && not (builtin n) -> ()
    | TErr -> ()
    | TParam "Self" when String.contains d.fn_name '$' -> () (* an interface's default method *)
    | TRefined (n, b) ->
      (* a method on a refined type; it has its base's methods too, so it
         cannot take one of their names *)
      let name = match String.rindex_opt d.fn_name ':' with Some i -> String.sub d.fn_name (i + 1) (String.length d.fn_name - i - 1) | None -> d.fn_name in
      if List.mem_assoc name (methods b) || (match builtin_tname b with Some bn -> List.mem name (Prelude.method_names bn) | None -> false) then
        err ctx "E0106" d.fn_span (sprintf "`%s` already has a method `%s`, from its base `%s`" (short n) name (show b))
          ~notes:[ "a refined value has its base's methods; give this one another name" ]
    | _ when d.fn_span.file = Prelude.methods_file -> ()
    | t when builtin_tname t <> None ->
      (* a method on a built-in type: private to its file, and no clash with a built-in method *)
      let name = match String.rindex_opt d.fn_name ':' with Some i -> String.sub d.fn_name (i + 1) (String.length d.fn_name - i - 1) | None -> d.fn_name in
      if List.mem_assoc name (methods t) || List.mem name (Prelude.method_names (Option.get (builtin_tname t))) then
        err ctx "E0106" d.fn_span (sprintf "`%s` already has a built-in method `%s`" (show t) name)
      else if d.fn_pub then
        err ctx "E0110" d.fn_span (sprintf "a method on built-in type `%s` cannot be `pub`: it is private to the file that defines it" (show t))
          ~notes:[ "export a plain function instead, as in `pub fn shout(s: Str) -> Str`" ]
    | t ->
      err ctx "E0110" prm_span
        (sprintf "methods can only be defined on struct, enum and refined types and on Int, Float, Bool, Str, List, Map, Option, Result and IoError, not on `%s`" (show t))
        ~notes:[ "write a plain function that takes the value instead, and rename the parameter" ])
  | _ -> ()

let case_note = "in the table case "

(* What `limen caps` says of a function with no capability: `pure`, `pure if
   f is` (and `f and g are`), `pure itself, runs callbacks`, or, when it
   takes state tasks share, `shares state` (`, runs callbacks`). *)
let cap_text (i : fn_info) c =
  let name = if c = Foreign && i.libs <> [] then sprintf "Foreign (%s)" (String.concat ", " i.libs) else cap_name c in
  match List.assoc_opt c i.via with Some p -> sprintf "%s (via %s)" name p | None -> name

let pure_text (i : fn_info) =
  match (i.callbacks, i.pure_if) with
  | cb, _ when i.shares -> if cb then "shares state, runs callbacks" else "shares state"
  | false, _ -> "pure"
  | true, [] -> (match i.callbacks_via with Some p -> sprintf "pure itself, runs callbacks (via %s)" p | None -> "pure itself, runs callbacks")
  | true, [ f ] -> sprintf "pure if %s is" f
  | true, fs ->
    let rev = List.rev fs in
    sprintf "pure if %s and %s are" (String.concat ", " (List.rev (List.tl rev))) (List.hd rev)

(* Which type parameters each generic function compares, itself or through
   the generic functions it calls, until nothing changes; then E0201 at
   every use that gives such a parameter a type without equality. A
   parameter bounded by `Ordered` or `Key` is refused by its bound. *)
let refuse_compared_params ctx =
  let compares = Hashtbl.copy compares_direct in
  let uses = List.rev !generic_uses in
  let of_fn g = Option.value ~default:[] (Hashtbl.find_opt compares g) in
  let changed = ref true in
  while !changed do
    changed := false;
    List.iter
      (fun (caller, _, g, env) ->
        let more = List.fold_left (fun acc p -> match List.assoc_opt p env with Some t -> params_in acc t | None -> acc) [] (of_fn g) in
        let have = of_fn caller in
        let fresh = List.filter (fun p -> not (List.mem p have)) more in
        if fresh <> [] then begin
          Hashtbl.replace compares caller (have @ fresh);
          changed := true
        end)
      uses
  done;
  let bounded g p =
    List.exists
      (fun (q, bs) -> q = p && List.exists (fun (i, _) -> i = "Ordered" || i = "Key") bs)
      (Option.value ~default:[] (Hashtbl.find_opt fn_bounds g))
  in
  let shown g = match Interp_util.find_sub g "::" 0 with Some i -> String.sub g (i + 2) (String.length g - i - 2) | None -> g in
  List.iter
    (fun (_, sp, g, env) ->
      List.iter
        (fun p ->
          match List.assoc_opt p env with
          | Some t when not (bounded g p) -> (
            let what = sprintf "`%s` compares values of `%s`" (shown g) p in
            match refused equality t with
            | Some found -> (
              match uncomparable t found with
              | Some why -> err ctx "E0201" sp (sprintf "%s, and %s" what why)
              | None -> err ctx "E0201" sp (sprintf "%s, and values of type `%s` cannot be compared" what (show t)))
            | None -> (
              match held t with
              | Some h ->
                err ctx "E0201" sp (sprintf "%s, and %s" what h)
                  ~notes:[ "capabilities have no equality, so neither has a value holding one; compare something it holds that is not a capability, as in `xs.any(|x| x.name == name)`" ]
              | None -> ()))
          | _ -> ())
        (of_fn g))
    uses

(* E0118: a generic function that calls itself, directly or through other
   generic functions, with type arguments that grow at each call: `f[T]`
   calling `f([x])` needs `f[List[T]]`, which calls `f[List[List[T]]]`, and
   so on, a new copy of the function at each level that no build can
   finish. As for types (E0117), each type parameter of a function is a
   node; a use of generic `g` in `f`'s body that gives `g`'s parameter `h`
   a type argument mentioning `f`'s parameter `p` links `(f, p)` to
   `(g, h)`, weighed by how deep `p` sits in the argument: 0 for `p`
   itself, 1 for `List[p]`, and so on.

   A method call on a value of a bounded type parameter, `w.walk()` with
   `w: W`, runs the `walk` of whatever type `W` stands for, so it links
   `(f, W)` to each method `walk` whose receiver could be that type, and
   such a link can shrink: `fn walk[T](self: Box[T])` takes `T` from
   inside `W` (`W` = `Box[T]`), weight -1. A cycle whose weights add up to
   more than 0 makes each round bigger than the last, without end: `go[W]`
   calling `w.walk()`, whose `walk` on `Box[T]` calls `go(Box { v: self })`
   (-1, then +2). One that adds up to 0 or less comes back to types already
   made (`go(self)`: -1, +1). The error is reported once per function, at
   the first link that grows on such a cycle. *)

(* A type as a constructor and its parts, to walk two types side by side. *)
let type_parts t =
  match repr t with
  | TList a -> ("List", [ a ])
  | TChan a -> ("Chan", [ a ])
  | TGroup a -> ("Group", [ a ])
  | TArray (a, n) -> ("Array", [ a; n ])
  | TSimd (a, n) -> ("Simd", [ a; n ])
  | TMap (k, v) -> ("Map", [ k; v ])
  | TFn (ps, r) -> (sprintf "fn%d" (List.length ps), ps @ [ r ])
  | TMut a -> ("mut", [ a ])
  | TNamed (n, xs) -> (n, xs)
  | TDyn (i, xs) -> ("dyn " ^ i, xs)
  | t -> (show t, [])

(* How deep each `TParam p` sits in a type: 0 for the type itself. *)
let rec param_depths p t =
  match repr t with
  | TParam q -> if q = p then [ 0 ] else []
  | t -> List.concat_map (fun x -> List.map succ (param_depths p x)) (snd (type_parts t))

(* The links a method with receiver type [s] (its own parameters) makes
   from a call whose receiver has type [r] (the caller's): `(h, p, w)` for
   each parameter `h` of the method that the caller's parameter `p` gives
   a type to, `w` levels deeper (less than 0: `h` is a part of `p`). None
   when no type matches both. *)
let rec receiver_links s r =
  match (repr s, repr r) with
  | TParam h, r -> Some (List.concat_map (fun p -> List.map (fun d -> (h, p, d)) (param_depths p r)) (params_in [] r))
  | s, TParam p -> Some (List.concat_map (fun h -> List.map (fun d -> (h, p, -d)) (param_depths h s)) (params_in [] s))
  | s, r ->
    let (a, xs), (b, ys) = (type_parts s, type_parts r) in
    if a <> b || List.length xs <> List.length ys then None
    else
      List.fold_left2
        (fun acc x y -> match (acc, receiver_links x y) with Some l, Some m -> Some (l @ m) | _ -> None)
        (Some []) xs ys

let check_growing_calls ctx =
  let uses = List.rev !generic_uses in
  let mlen = String.length dispatch_mark in
  let methods_named m =
    Hashtbl.fold
      (fun k (s : fsig) acc ->
        if String.ends_with ~suffix:("::" ^ m) k && s.gen <> [] then match s.ps with self :: _ -> (k, self) :: acc | [] -> acc else acc)
      ctx.fns []
    |> List.sort compare
  in
  (* (from, to, weight, where, the argument) *)
  let edges =
    List.concat_map
      (fun (caller, sp, g, env) ->
        if String.length g > mlen && String.sub g 0 mlen = dispatch_mark then
          match env with
          | [ (_, r) ] ->
            List.concat_map
              (fun (k, self) ->
                match receiver_links self r with
                | Some l -> List.map (fun (h, p, w) -> ((caller, p), (k, h), w, sp, r)) l
                | None -> [])
              (methods_named (String.sub g mlen (String.length g - mlen)))
          | _ -> []
        else
          List.concat_map
            (fun (h, arg) ->
              List.map
                (fun p -> ((caller, p), (g, h), List.fold_left max 0 (param_depths p arg), sp, arg))
                (params_in [] arg))
            env)
      uses
  in
  let out = Hashtbl.create 64 and into = Hashtbl.create 64 in
  List.iter (fun (a, b, w, _, _) -> Hashtbl.add out a (b, w); Hashtbl.add into b a) edges;
  let closure next a =
    let seen = Hashtbl.create 16 in
    let rec go = function
      | [] -> ()
      | x :: rest when Hashtbl.mem seen x -> go rest
      | x :: rest ->
        Hashtbl.replace seen x ();
        go (next x @ rest)
    in
    go [ a ];
    seen
  in
  (* whether the cycles through [a] can add up to more than 0: longest
     paths among the nodes that both reach [a] and are reached from it,
     still growing after one round per node *)
  let grows_forever a =
    let fwd = closure (fun x -> List.map fst (Hashtbl.find_all out x)) a in
    let back = closure (Hashtbl.find_all into) a in
    let scc = Hashtbl.fold (fun x () acc -> if Hashtbl.mem back x then x :: acc else acc) fwd [] in
    let inside = List.filter (fun (x, y, _, _, _) -> Hashtbl.mem fwd x && Hashtbl.mem back x && Hashtbl.mem fwd y && Hashtbl.mem back y) edges in
    let dist = Hashtbl.create 16 in
    List.iter (fun x -> Hashtbl.replace dist x 0) scc;
    let relax () =
      List.fold_left
        (fun changed (x, y, w, _, _) ->
          let d = Hashtbl.find dist x + w in
          if d > Hashtbl.find dist y then (Hashtbl.replace dist y d; true) else changed)
        false inside
    in
    let rec rounds n = if n = 0 then relax () else relax () && rounds (n - 1) in
    rounds (List.length scc)
  in
  let name n =
    let n = if String.length n > mlen && String.sub n 0 mlen = dispatch_mark then String.sub n mlen (String.length n - mlen) else n in
    match Interp_util.find_sub n "::" 0 with
    | Some i -> short (String.sub n 0 i) ^ "." ^ String.sub n (i + 2) (String.length n - i - 2)
    | None -> short n
  in
  let reported = Hashtbl.create 8 in
  let checked = Hashtbl.create 8 in
  List.iter
    (fun (((caller, _) as from), (g, h), w, sp, arg) ->
      if w > 0 && not (Hashtbl.mem reported caller) then begin
        let forever =
          match Hashtbl.find_opt checked from with
          | Some b -> b
          | None ->
            let b = grows_forever from in
            Hashtbl.replace checked from b;
            b
        in
        if forever && Hashtbl.mem (closure (fun x -> List.map fst (Hashtbl.find_all out x)) (g, h)) from then begin
          Hashtbl.replace reported caller ();
          let again = if g = caller then "" else sprintf ", which calls `%s` again" (name caller) in
          err ctx "E0118" sp
            (sprintf "`%s` calls itself with type arguments that grow: it calls `%s` with `%s` = `%s`%s" (name caller) (name g) h (show arg) again)
            ~notes:
              [ "a generic function is compiled once for each list of type arguments it is called with, so each level would be a new copy, without end; call it with its own type parameters, or with fixed ones" ]
        end
      end)
    edges

(* What checking one function's body did beyond its own tree: its
   diagnostics and the program-wide tables it wrote, so that incremental
   checking can put them back without checking the body again. *)
type effects = {
  x_diags : Diag.t list; (* newest first, as ctx.diags holds them *)
  x_cb : bool * (string * int) list;
  x_refs : string list;
  x_compares : string list option;
  x_uses : (string * Span.t * string * (string * ty) list) list; (* newest first *)
  x_methods : string list;
  x_defaults : (Span.t * (string * ty list)) list;
  x_ifaces : (Span.t * (string * ty list)) list;
}

(* A refined type's base: an integer type, or `Str`. *)
let refined_base (a : alias_decl) =
  match a.ty_body.tdesc with
  | TyName (n, []) -> (match n with "Int" | "Int64" -> Some TInt | "Str" -> Some TStr | _ -> fixed_of_name n)
  | _ -> None

(* What is wrong with a refined type's declaration (E0141), each with its
   place, message and notes; none for one that is a refined type. Pure, so
   the language server's incremental check drops the same functions. *)
let refined_problems (a : alias_decl) =
  match a.ty_where with
  | None -> []
  | Some r -> (
    let bad msg notes = (r.rf_span, msg, notes) in
    match refined_base a with
    | None ->
      [ ( a.ty_body.tspan,
          (match a.ty_body.tdesc with
           | TyName (n, []) -> sprintf "a refined type is an integer type or `Str` with a range, not `%s`" (short n)
           | _ -> "a refined type is an integer type or `Str` with a range"),
          [ "write `type Port = Int where 1..=65535`, or `type Label = Str where len 1..=63`" ] ) ]
    | Some b ->
      (if a.ty_gen <> [] then [ (a.ty_span, sprintf "a refined type has no type parameters, but `%s` has some" (short a.ty_name), []) ] else [])
      @ (match (b, r.rf_pat) with
         | (TInt | TFixed _), Some _ -> [ bad (sprintf "`matches` refines a `Str`; an integer type is refined by its value: `%s where 1..=65535`" (show b)) [] ]
         | TStr, Some (p, _) -> (
           match Regex.compile p with
           | Ok _ -> []
           | Error m -> [ bad (sprintf "`%s` is not a pattern: %s" p m) [ "the pattern is a regular expression of the standard library's `regex` module" ] ])
         | _ -> [])
      @ (match (b, r.rf_len) with
         | TStr, false when r.rf_pat <> None && r.rf_lo = None && r.rf_hi = None -> []
         | TStr, false -> [ bad "a `Str` is refined by its length or a pattern: `Str where len 1..=63`, `Str where matches \"[a-z]+\"`" [] ]
         | (TInt | TFixed _), true when r.rf_pat = None -> [ bad (sprintf "`len` refines a `Str`; an integer type is refined by its value: `%s where 1..=65535`" (show b)) [] ]
         | _ -> [])
      @ (match (r.rf_lo, r.rf_hi) with
         | Some l, Some h when Int64.compare l h > 0 -> [ bad (sprintf "the range `%s` holds no values" (range_text r)) [ "write the smaller end first" ] ]
         | _ -> [])
      @ (match b with
         | TFixed (sg, bits) ->
           List.filter_map (fun v -> if fixed_fits sg bits v then None else Some (bad (does_not_fit (Int64.to_string v) sg bits) [])) (List.filter_map Fun.id [ r.rf_lo; r.rf_hi ])
         | _ -> [])
      @ (match r.rf_lo with Some l when r.rf_len && Int64.compare l 0L < 0 -> [ bad "a length is never negative" [] ] | _ -> []))

(* A function the loader wrote for a refined type that is not one
   (`Port$from`, `Port$to`): it is not checked, since its declaration's
   error says what is wrong. *)
let refined_dropped (items : item list) (d : fn_decl) =
  d.fn_convert <> None
  &&
  match String.rindex_opt d.fn_name '$' with
  | Some k when List.mem (String.sub d.fn_name (k + 1) (String.length d.fn_name - k - 1)) [ "from"; "to" ] ->
    let t = String.sub d.fn_name 0 k in
    List.exists (function IType ({ ty_name; ty_where = Some _; _ } as a) -> ty_name = t && refined_problems a <> [] | _ -> false) items
  | _ -> false

let check_program ?(reuse : fn_decl -> effects option = fun _ -> None) ?(record : fn_decl -> effects -> unit = fun _ _ -> ())
    (user_items : item list) : Diag.t list * fn_info list =
  let ctx =
    { structs = Hashtbl.create 16; enums = Hashtbl.create 16; sfields = Hashtbl.create 16;
      variants = Hashtbl.create 16; owners = Hashtbl.create 16; fns = Hashtbl.create 16; diags = [] }
  in
  Hashtbl.reset method_owner;
  Hashtbl.reset makers;
  let declared_in = Hashtbl.create 16 in
  List.iter (function IStruct s -> Hashtbl.replace declared_in s.st_name s.st_span.file | _ -> ()) user_items;
  List.iter
    (function
      | IFn ({ fn_pub = true; fn_test = None; fn_ret = Some { tdesc = TyName (n, args); _ }; _ } as d) when not (String.contains d.fn_name ':' || String.contains d.fn_name '$') -> (
        (* `pub fn new() -> T`, or a Result or Option of one, in T's module *)
        let made = match (n, args) with ("Option" | "Result"), { tdesc = TyName (t, _); _ } :: _ -> t | _ -> n in
        match Hashtbl.find_opt declared_in made with
        | Some file when file = d.fn_span.file ->
          let call = d.fn_name ^ if d.fn_params = [] then "()" else "(...)" in
          Hashtbl.replace makers made (Option.value ~default:[] (Hashtbl.find_opt makers made) @ [ call ])
        | _ -> ())
      | _ -> ())
    user_items;
  Hashtbl.reset Types.authority;
  Hashtbl.reset used_methods;
  Hashtbl.reset foreign_fns;
  Hashtbl.reset foreign_names;
  Hashtbl.reset foreign_libs;
  Hashtbl.reset fn_refs;
  Hashtbl.reset reported_bounds;
  Hashtbl.reset compares_direct;
  generic_uses := [];
  Hashtbl.reset cb_uses;
  fn_extents :=
    List.filter_map
      (function IFn d -> Some (d.fn_span.Span.file, d.fn_span.lo, max d.fn_span.hi d.fn_body.bspan.hi) | _ -> None)
      user_items;
  Hashtbl.reset param_names;
  Hashtbl.reset param_defaults;
  Hashtbl.reset param_muts;
  Hashtbl.reset ifaces;
  Hashtbl.reset refines;
  Hashtbl.reset Types.refined;
  Hashtbl.reset default_calls;
  Hashtbl.reset iface_calls;
  Hashtbl.reset iface_mut_self;
  Hashtbl.reset iface_self_contracts;
  List.iter (fun b -> Hashtbl.replace ifaces b []) builtin_bounds;
  Hashtbl.reset fn_bounds;
  Hashtbl.reset fn_cur_bounds;
  Hashtbl.reset fn_kinds;
  Hashtbl.reset fn_lanes;
  lanes_pending := [];
  lanes_frozen := false;
  Hashtbl.reset iface_gen;
  Hashtbl.reset type_bounds;
  Hashtbl.reset deprecated;
  Hashtbl.reset deprecated_seen;
  pending := [];
  (* bound checks of the types in declarations, made once every method is known *)
  let deferred = ref [] in
  let take_pending bounds = deferred := (bounds, !pending) :: !deferred; pending := [] in
  let items = Prelude.items () @ user_items in
  (* 1a'. refined types, `type Port = Int where 1..=65535`: their base is
     an integer type, or `Str` with `len`, and their range holds values *)
  List.iter
    (function
      | IType ({ ty_where = Some r; _ } as a) -> (
        match refined_problems a with
        | [] ->
          Option.iter (fun b -> Hashtbl.replace Types.refined a.ty_name b) (refined_base a);
          Hashtbl.replace refines a.ty_name r
        | ps -> List.iter (fun (sp, msg, notes) -> err ctx "E0141" sp msg ~notes) ps)
      | _ -> ())
    items;
  let items = List.filter (function IFn d -> not (refined_dropped items d) | _ -> true) items in
  let deprecate key = Option.iter (fun (msg, (asp : Span.t)) -> Hashtbl.replace deprecated key (msg, asp.file)) in
  List.iter
    (function
      | IFn d -> deprecate d.fn_name d.fn_deprecated
      | IStruct s ->
        deprecate s.st_name s.st_deprecated;
        List.iter (fun (f, d) -> deprecate (s.st_name ^ "." ^ f) (Some d)) s.st_field_deprecated
      | IEnum e ->
        deprecate e.en_name e.en_deprecated;
        List.iter (fun (v, d) -> deprecate (e.en_name ^ "." ^ v) (Some d)) e.en_var_deprecated
      | IIface i -> deprecate i.if_name i.if_deprecated
      | IType _ -> () (* expanded when modules load, which reports its uses *))
    items;
  let type_defined n = Hashtbl.mem ctx.structs n || Hashtbl.mem ctx.enums n || List.mem n builtin_types in
  (* a type of the program's own named like a built-in one: the built-in
     types, the capabilities, and the types of the prelude *)
  let prelude_types =
    List.filter_map
      (function
        | IStruct s when s.st_span.file = Prelude.file -> Some s.st_name
        | IEnum e when e.en_span.file = Prelude.file -> Some e.en_name
        | IIface i when i.if_span.file = Prelude.file -> Some i.if_name
        | _ -> None)
      items
  in
  let builtin_clash (sp : Span.t) n what =
    if sp.file <> Prelude.file && (List.mem n builtin_types || List.mem n prelude_types) then begin
      let kind = if List.exists (fun c -> Types.cap_name c = n) Types.all_caps then "capability" else "type" in
      err ctx "E0106" sp (sprintf "`%s` is a built-in %s; name the %s something else" n kind what);
      true
    end
    else false
  in
  (* 1. register type names *)
  List.iter
    (function
      | IStruct s ->
        if builtin_clash s.st_span s.st_name "struct" then ()
        else if type_defined s.st_name then err ctx "E0106" s.st_span (sprintf "type `%s` is defined more than once" s.st_name)
        else Hashtbl.replace ctx.structs s.st_name s
      | IEnum e ->
        if builtin_clash e.en_span e.en_name "enum" then ()
        else if type_defined e.en_name then err ctx "E0106" e.en_span (sprintf "type `%s` is defined more than once" e.en_name)
        else Hashtbl.replace ctx.enums e.en_name e
      | IIface i ->
        if List.mem i.if_name builtin_bounds then
          err ctx "E0106" i.if_span (sprintf "`%s` is a built-in bound; name the interface something else" i.if_name)
        else if builtin_clash i.if_span i.if_name "interface" then ()
        else if type_defined i.if_name || Hashtbl.mem ifaces i.if_name then
          err ctx "E0106" i.if_span (sprintf "`%s` is defined more than once" i.if_name)
        else begin
          Hashtbl.replace ifaces i.if_name [];
          Hashtbl.replace iface_gen i.if_name i.if_gen
        end
      | IFn d when in_via d.fn_name && (String.ends_with ~suffix:"$requires" d.fn_name || String.ends_with ~suffix:"$ensures" d.fn_name) ->
        (* `I$m$via$requires`: does a condition read `self`? *)
        let rec reads (e : expr) = (match e.edesc with EVar "self" -> true | _ -> false) || List.exists reads (expr_kids e) in
        if List.exists reads (block_kids d.fn_body) then
          Hashtbl.replace iface_self_contracts (String.sub d.fn_name 0 (String.index d.fn_name '$')) ()
      | IFn _ | IType _ -> ())
    items;
  (* 1b. bounds on the type parameters of structs and enums, before the
     interface methods, whose signatures can name those types *)
  let declare_bounds name gen (bounds : Ast.bounds) =
    let env = List.map (fun g -> (g, TParam g)) gen in
    let bs = List.filter_map (fun (g, tes) -> match List.filter_map (resolve_bound ctx env) tes with [] -> None | bs -> Some (g, bs)) bounds in
    if bs <> [] then Hashtbl.replace type_bounds name (gen, bs);
    take_pending bs
  in
  List.iter
    (function
      | IStruct s when registered ctx.structs s.st_name s && s.st_bounds <> [] -> declare_bounds s.st_name s.st_gen s.st_bounds
      | IEnum e when registered ctx.enums e.en_name e && e.en_bounds <> [] -> declare_bounds e.en_name e.en_gen e.en_bounds
      | _ -> ())
    items;
  (* 1c. interface methods *)
  List.iter
    (function
      | IIface i ->
        let seen = Hashtbl.create 8 in
        let ms =
          List.filter_map
            (fun (m, msp, ps, r) ->
              if Hashtbl.mem seen m then (err ctx "E0106" msp (sprintf "method `%s` is declared twice in `%s`" m i.if_name); None)
              else begin
                Hashtbl.replace seen m ();
                Hashtbl.replace param_names (i.if_name ^ "::" ^ m) (List.map (fun p -> p.prm_name) ps);
                if List.mem m i.if_mut_self then Hashtbl.replace iface_mut_self (i.if_name ^ "::" ^ m) ();
                let env = List.map (fun g -> (g, TParam g)) i.if_gen in
                let pt p = let t = resolve ctx env p.prm_ty in if p.prm_mut then TMut t else t in
                Some (m, (List.map pt ps, match r with Some te -> resolve ctx env te | None -> TUnit))
              end)
            i.if_methods
        in
        Hashtbl.replace ifaces i.if_name ms;
        (* the interface's own parameters have no bounds to check *)
        pending := List.filter (fun (_, t, _, _) -> match repr t with TParam g -> not (List.mem g i.if_gen) | _ -> true) !pending;
        take_pending []
      | _ -> ())
    items;
  let own_bounds n = match Hashtbl.find_opt type_bounds n with Some (_, bs) -> bs | None -> [] in
  (* 2. resolve field and payload types; an alias's body, which every use
     already has in its place, only to report a type that does not exist *)
  List.iter
    (function
      | IType a ->
        Hashtbl.reset param_kinds; Hashtbl.reset param_lanes;
        (match a.ty_body.tdesc with
         | TyName (i, args) when Hashtbl.mem ifaces i && not (List.mem i builtin_bounds) ->
           (* another name for an interface with its arguments, used as a bound: `type Ints = Container[Int]` *)
           ignore (bound_args ctx (List.map (fun g -> (g, TParam g)) a.ty_gen) i args a.ty_body.tspan)
         | _ -> ignore (resolve ctx (List.map (fun g -> (g, TParam g)) a.ty_gen) a.ty_body));
        (* an alias is checked where it is used, with the arguments it is given there *)
        pending := []
      | IStruct s when not (registered ctx.structs s.st_name s) -> ()
      | IStruct s ->
        Hashtbl.reset param_kinds; Hashtbl.reset param_lanes;
        (if s.st_foreign <> None then match Ffi.struct_fields s with Ok _ -> () | Error es -> List.iter (fun (sp, m) -> err ctx "E0330" sp m) es);
        let env = List.map (fun g -> (g, TParam g)) s.st_gen in
        let seen = Hashtbl.create 8 in
        let fs =
          List.filter_map
            (fun (fname, fsp, te) ->
              if Hashtbl.mem seen fname then begin
                err ctx "E0106" fsp (sprintf "field `%s` is declared twice" fname);
                None
              end
              else begin
                Hashtbl.replace seen fname ();
                let t = resolve ctx env te in
                check_storable ctx te.tspan t;
                (if List.mem fname s.st_embeds then
                   match repr t with
                   | TNamed (n, _) when Hashtbl.mem ctx.structs n && not (is_tuple_name n) -> ()
                   | TErr -> ()
                   | t ->
                     err ctx "E0121" te.tspan (sprintf "only a struct can be embedded, and `%s` is not one" (show t))
                       ~notes:[ sprintf "give it a field name instead, as in `%s: %s`" (String.lowercase_ascii fname) (show t) ]);
                Some (fname, t)
              end)
            s.st_fields
        in
        let keyed = field_keys s in
        (* each field's key outside Limen, its `@key("key")` or its name, is
           the field's alone *)
        (if s.st_keys <> [] then
           let owners = Hashtbl.create 8 in
           List.iter
             (fun ((f, fsp, _), own) ->
               let k, sp = match own with Some (k, ksp, _) -> (k, ksp) | None -> (f, fsp) in
               match Hashtbl.find_opt owners k with
               | Some g when g <> f ->
                 err ctx "E0124" sp (sprintf "fields `%s` and `%s` both have the key `%s`" g f k)
                   ~notes:[ "json, yaml and sql read and write each field by its key, so the keys must differ" ]
               | Some _ -> ()
               | None -> Hashtbl.replace owners k f)
             keyed);
        check_field_numbers ctx ~variant:false (List.map (fun (f, fsp, _) -> (f, fsp)) s.st_fields) s.st_nums (fun _ _ -> None);
        Hashtbl.replace ctx.sfields s.st_name fs;
        take_pending (own_bounds s.st_name)
      | IEnum e ->
        if registered ctx.enums e.en_name e then begin
          Hashtbl.reset param_kinds; Hashtbl.reset param_lanes;
          let env = List.map (fun g -> (g, TParam g)) e.en_gen in
          let vs =
            List.filter_map
              (fun (v, vsp, tes) ->
                let prev = Option.value ~default:[] (Hashtbl.find_opt ctx.owners v) in
                if List.mem e.en_name prev then begin
                  err ctx "E0106" vsp (sprintf "variant `%s` is declared twice" v);
                  None
                end
                else begin
                  Hashtbl.replace ctx.owners v (prev @ [ e.en_name ]);
                  let ts = List.map (fun te -> let t = resolve ctx env te in check_storable ctx te.tspan t; t) tes in
                  Some (v, ts)
                end)
              e.en_variants
          in
          (* a variant without `@field` is numbered by its index *)
          let oneof = List.exists (fun (v, _, ts) -> ts <> [] && List.mem_assoc v e.en_nums) e.en_variants in
          check_field_numbers ctx ~variant:true ~oneof (List.map (fun (v, vsp, _) -> (v, vsp)) e.en_variants) e.en_nums
            (fun i vsp -> if oneof then None else Some (i, vsp));
          Hashtbl.replace ctx.variants e.en_name vs;
          take_pending (own_bounds e.en_name)
        end
      | IFn _ | IIface _ -> ())
    items;
  (* 2b. a struct cannot hold itself by value (it would be infinitely large);
     enums, lists and maps hold their contents indirectly, so recursion goes
     through them: `next: Option[Node]` *)
  List.iter
    (function
      | IStruct s when registered ctx.structs s.st_name s ->
        let seen = Hashtbl.create 8 in
        let rec reaches path t =
          match repr t with
          | TArray (a, _) -> reaches path a
          | TNamed (n, args) when Hashtbl.mem ctx.sfields n ->
            if n = s.st_name && path <> [] then Some path
            else if Hashtbl.mem seen (show t) then None
            else begin
              Hashtbl.replace seen (show t) ();
              let env = List.combine (Hashtbl.find ctx.structs n).st_gen args in
              List.find_map (fun (fname, ft) -> reaches (path @ [ fname ]) (subst env ft)) (Hashtbl.find ctx.sfields n)
            end
          | _ -> None
        in
        (match reaches [] (TNamed (s.st_name, List.map (fun g -> TParam g) s.st_gen)) with
         | Some path ->
           err ctx "E0114" s.st_span
             (sprintf "struct `%s` contains itself through `%s`, so it would be infinitely large" s.st_name (String.concat "." path))
             ~notes:[ sprintf "hold the inner value in an `Option`, an enum or a `List`, as in `next: Option[%s]`; those store it indirectly" s.st_name ]
         | None -> ())
      | _ -> ())
    items;
  (* 2b'. a struct or enum that holds itself with type arguments that grow
     at each level (`enum Nested[T] { Leaf(T), More(Option[Nested[List[T]]]) }`)
     would be a new type at each level, without end, so it is E0117. *)
  let grows = check_growing ctx items in
  (* 2c. the authority each struct and enum holds through its fields *)
  Types.compute_authority
    (List.filter_map
       (function
         | IStruct s when registered ctx.structs s.st_name s -> Some s.st_name
         | IEnum e when registered ctx.enums e.en_name e -> Some e.en_name
         | _ -> None)
       items)
    (fun n ->
      match Hashtbl.find_opt ctx.sfields n with
      | Some fs -> Some fs
      | None -> Option.map (List.concat_map (fun (v, ts) -> List.map (fun t -> (v, t)) ts)) (Hashtbl.find_opt ctx.variants n));
  (* 2d. `@derive` (SPEC 4): `eq`, `ord` and `hash` are promises about the
     type's fields, and `default` needs a default for each (E0132); `show`
     writes `to_str`, which the type cannot also declare (E0106) *)
  let derive_tables = Deriving.tables items in
  let check_derives n derives (parts : (string * ty) list) default_problem shape_lacks =
    cur_bounds := own_bounds n;
    List.iter
      (fun (k, (sp : Span.t)) ->
        let refuse what part note =
          err ctx "E0132" sp (sprintf "`@derive(%s)` on `%s`: %s %s" k n part what) ~notes:[ note ]
        in
        let first what found note =
          match List.find_map (fun (part, t) -> Option.map (fun u -> (part, u)) (found t)) parts with
          | Some (part, u) -> refuse what part (note u)
          | None -> ()
        in
        let param u fix otherwise =
          match repr u with TParam g -> sprintf "`%s` is a type parameter; bound it: `[%s: %s]`" g g fix | u -> sprintf "`%s` %s" (show u) otherwise
        in
        match k with
        | "eq" ->
          first "cannot be compared"
            (fun t ->
              match refused equality t with
              | Some Itself -> Some (sprintf "values of type `%s` cannot be compared" (show t))
              | Some (Inside u) -> Some (holds_uncomparable t u)
              | None -> held t)
            Fun.id
        | "ord" -> first "has no order" (unordered ctx) (fun u -> param u "Ordered" "has no order")
        | "hash" -> first "cannot be a map key" (unkeyable ctx) (fun u -> param u "Key" "cannot be a map key")
        | "default" -> default_problem sp
        | "shape" -> (
          match shape_lacks sp with
          | `Empty -> err ctx "E0132" sp (sprintf "`@derive(shape)` on `%s`: it has no variants" n) ~notes:[ "a shape describes a value, and this type has none" ]
          | `Lacks (what, lacks) -> (
            match Deriving.shape_problem n lacks with
            | Some (_, _, Deriving.Again _) when List.mem n grows -> ()
            | Some (part, _, Deriving.Again _) ->
              err ctx "E0132" sp (sprintf "`@derive(shape)` on `%s`: %s `%s` holds a `%s` with other type arguments" n what part n)
                ~notes:[ "a type that holds itself has a shape when it holds itself with its own type parameters, as `Tree[T]` holds `List[Tree[T]]`; with others, each level would be a type of its own" ]
            | Some (part, te, lack) ->
              err ctx "E0132" sp (sprintf "`@derive(shape)` on `%s`: %s `%s` has no shape" n what part)
                ~notes:
                  [ (match lack with
                     | Deriving.Underived t -> sprintf "`%s` has no `@derive(shape)`" t
                     | Deriving.Private (t, f) -> sprintf "field `%s` of `%s` is private: a shape reads and builds every field, which only the module that declares the type may" f t
                     | Deriving.Never t -> sprintf "`%s` has no shape: a shape is data, and a function, a capability, a channel, an array, a `dyn` value, `()` and a tuple of more than four items have none" (Deriving.show_ty t)
                     | _ -> sprintf "`%s` has no shape" (Deriving.show_ty te)) ]
            | None -> ()))
        | "show" ->
          if List.exists (function IFn d -> d.fn_name = n ^ "::to_str" && d.fn_span <> sp | _ -> false) user_items then
            err ctx "E0106" sp (sprintf "`@derive(show)` writes `to_str` for `%s`, which already has a method `to_str`" n)
              ~notes:[ "keep the method or the `show`, not both" ]
        | _ -> ())
      derives;
    cur_bounds := []
  in
  List.iter
    (function
      | IStruct ({ st_derive = Some (derives, _); _ } as s) when registered ctx.structs s.st_name s ->
        let parts = List.map (fun (f, t) -> (sprintf "field `%s`" f, t)) (Option.value ~default:[] (Hashtbl.find_opt ctx.sfields s.st_name)) in
        check_derives s.st_name derives parts (fun sp ->
            match List.find_opt (fun (_, _, l) -> l <> Deriving.Broken) (Deriving.lacking_fields derive_tables s sp) with
            | Some (f, te, lack) ->
              err ctx "E0132" sp (sprintf "`@derive(default)` on `%s`: field `%s` has no default" s.st_name f)
                ~notes:
                  [ (match lack with
                     | Deriving.Param g -> sprintf "`%s` is a type parameter, and nothing says what its default is" g
                     | Deriving.Underived t -> sprintf "`%s` has no `@derive(default)`" t
                     | Deriving.Never t -> sprintf "`%s` has no default" (Deriving.show_ty t)
                     | _ -> sprintf "`%s` has no default" (Deriving.show_ty te)) ]
            | None -> ())
          (fun sp -> `Lacks ("field", Deriving.shapeless_fields ~seen:[ s.st_name ] derive_tables s sp))
      | IEnum ({ en_derive = Some (derives, _); _ } as e) when registered ctx.enums e.en_name e ->
        let parts =
          List.concat_map (fun (v, ts) -> List.map (fun t -> (sprintf "variant `%s`" v, t)) ts) (Option.value ~default:[] (Hashtbl.find_opt ctx.variants e.en_name))
        in
        check_derives e.en_name derives parts (fun sp ->
            match Deriving.first_variant e with
            | Error (Deriving.Payload v) ->
              err ctx "E0132" sp (sprintf "`@derive(default)` on `%s`: its first variant, `%s`, holds a value" e.en_name v)
                ~notes:[ "an enum's default is its first variant, which must hold nothing: put such a variant first" ]
            | _ -> ())
          (fun sp -> if e.en_variants = [] then `Empty else `Lacks ("variant", Deriving.shapeless_variants ~seen:[ e.en_name ] derive_tables e sp))
      | _ -> ())
    items;
  (* 3. function signatures; the struct and enum types written in them are
     checked one signature at a time (those of fields and payloads were
     checked whole) *)
  stored := [];
  let sigs =
    List.filter_map
      (function
        | IFn d ->
          Hashtbl.reset param_kinds; Hashtbl.reset param_lanes;
          let env = List.map (fun g -> (g, TParam g)) d.fn_gen in
          let ps, ret =
            match d.fn_foreign with
            | None ->
              let ps = List.map (fun p -> resolve ctx env p.prm_ty) d.fn_params in
              (ps, match d.fn_ret with Some te -> resolve ctx env te | None -> TUnit)
            | Some _ -> (
              Hashtbl.replace foreign_fns d.fn_name ();
              Option.iter (fun (fo : foreign) -> Hashtbl.replace foreign_libs d.fn_name fo.flib) d.fn_foreign;
              (* the Limen type of a C function: Foreign first, Out parameters moved to the result *)
              if d.fn_name = "main" then err ctx "E0330" d.fn_span "`main` cannot be a foreign function";
              match Ffi.of_decl ~structs:(Hashtbl.find_opt ctx.structs) d with
              | Ok cs ->
                (* its `mut` parameters, among those a call passes *)
                if (not (Hashtbl.mem ctx.fns d.fn_name)) && List.exists (fun (p : Ffi.param) -> p.inout) cs.params then begin
                  let shown = List.filter (fun (p : Ffi.param) -> not p.out) cs.params in
                  let lead x = if cs.trusted then [] else [ x ] in
                  Hashtbl.replace param_muts d.fn_name (lead false @ List.map (fun (p : Ffi.param) -> p.inout) shown);
                  Hashtbl.replace foreign_names d.fn_name (lead "foreign" @ List.map (fun (p : Ffi.param) -> p.name) shown)
                end;
                (Ffi.visible_params cs, Ffi.result_ty cs)
              | Error es ->
                List.iter (fun (sp, m) -> err ctx "E0330" sp m) es;
                (TCap Foreign :: List.map (fun _ -> TErr) d.fn_params, TErr))
          in
          let s = { gen = d.fn_gen; ps; ret } in
          if d.fn_foreign = None && not (Hashtbl.mem ctx.fns d.fn_name) then
            Hashtbl.replace param_names d.fn_name (List.map (fun p -> p.prm_name) d.fn_params);
          if d.fn_foreign = None && (not (Hashtbl.mem ctx.fns d.fn_name)) && List.exists (fun p -> p.prm_mut) d.fn_params then
            Hashtbl.replace param_muts d.fn_name (List.map (fun p -> p.prm_mut) d.fn_params);
          if d.fn_foreign = None && (not (Hashtbl.mem ctx.fns d.fn_name)) && List.exists (fun p -> p.prm_default <> None) d.fn_params then
            Hashtbl.replace param_defaults d.fn_name (List.map (fun p -> p.prm_default) d.fn_params);
          check_self ctx d ps;
          let declared =
            List.filter_map (fun (g, tes) -> match List.filter_map (resolve_bound ctx env) tes with [] -> None | bs -> Some (g, bs)) d.fn_bounds
          in
          if declared <> [] then Hashtbl.replace fn_bounds d.fn_name declared;
          let all = merge_bounds declared (implied_bounds ctx d.fn_gen ps) in
          Hashtbl.replace fn_cur_bounds d.fn_name all;
          Hashtbl.replace fn_kinds d.fn_name (List.of_seq (Hashtbl.to_seq param_kinds));
          if Hashtbl.length param_lanes > 0 then Hashtbl.replace fn_lanes d.fn_name (List.sort compare (List.of_seq (Hashtbl.to_seq param_lanes)));
          take_pending all;
          check_stored ctx;
          (* a clash with a built-in method written in Limen is reported by check_self *)
          let builtin_clash = match Hashtbl.find_opt method_owner d.fn_name with Some (_, fl) -> fl = Prelude.methods_file | None -> false in
          if String.contains d.fn_name ':' && not builtin_clash then Hashtbl.replace method_owner d.fn_name (d.fn_pub, d.fn_span.file);
          if Hashtbl.mem ctx.fns d.fn_name then begin
            if not builtin_clash then
              err ctx "E0106" d.fn_span (sprintf "function `%s` is defined more than once" d.fn_name)
          end
          else Hashtbl.replace ctx.fns d.fn_name s;
          Some (d, s)
        | _ -> None)
      items
  in
  (* the bounds of the types written in declarations *)
  List.iter (fun (bs, ps) -> cur_bounds := bs; pending := ps; check_pending ctx) (List.rev !deferred);
  (* test names are unique *)
  let seen_tests = Hashtbl.create 8 in
  List.iter
    (fun (d, _) ->
      match d.fn_test with
      | Some n ->
        let kind = if d.fn_bench then "bench" else "test" in
        if Hashtbl.mem seen_tests (kind, n) then err ctx "E0106" d.fn_span (sprintf "%s \"%s\" is defined more than once" kind n);
        Hashtbl.replace seen_tests (kind, n) ()
      | None -> ())
    sigs;
  (* E0306: a test's parameters are capabilities the runner provides *)
  List.iter
    (fun ((d : fn_decl), (s : fsig)) ->
      if d.fn_test <> None then
        ignore
          (List.fold_left2
             (fun seen (p : param) t ->
               match repr t with
               | (TCap Fs | TCap Clock | TCap Rand) as c when not (List.mem c seen) -> c :: seen
               | TErr -> seen
               | t ->
                 err ctx "E0306" p.prm_span
                   (if List.mem t seen then sprintf "a test can take `%s` only once" (show t)
                    else sprintf "a test cannot take `%s`" (show t))
                   ~notes:[ "a test can take `fs: Fs` (a fresh temporary directory), `clock: Clock` and `rand: Rand` (seeded, so a run repeats); pass anything else through an interface" ];
                 seen)
             [] d.fn_params s.ps);
      (* a bench measures real time *)
      if d.fn_bench && d.fn_virtual then
        err ctx "E0306" d.fn_span "a bench cannot take a virtual clock"
          ~notes:[ "a bench is timed on the real clock; take `clock: Clock`" ])
    sigs;
  (* 4. main *)
  List.iter (fun (d, s) -> if d.fn_name = "main" then check_main ctx d s) sigs;
  Phase.mark (!Phase.check_name ^ ": declarations");
  (* 5. bodies *)
  (* a table test's copy: say which case a problem comes from *)
  let check_one (d : fn_decl) s =
    let before = List.length ctx.diags in
    check_fn ctx d s;
    unfilled_templates ctx before;
    match d.fn_table with
    | Some (_, c) ->
      let fresh = List.length ctx.diags - before in
      let note = case_note ^ Source.one_line c.espan in
      ctx.diags <- List.mapi (fun i (x : Diag.t) -> if i < fresh then { x with notes = x.notes @ [ note ] } else x) ctx.diags
    | _ -> ()
  in
  let builtin (d : fn_decl) = d.fn_span.file = Prelude.methods_file in
  (* a body checked before, in a module that has not changed since, is not
     checked again: what checking it did is put back (check_incremental) *)
  let replay (d : fn_decl) x =
    ctx.diags <- x.x_diags @ ctx.diags;
    Hashtbl.replace cb_uses d.fn_name x.x_cb;
    Hashtbl.replace fn_refs d.fn_name x.x_refs;
    Option.iter (Hashtbl.replace compares_direct d.fn_name) x.x_compares;
    generic_uses := x.x_uses @ !generic_uses;
    List.iter (fun m -> Hashtbl.replace used_methods m ()) x.x_methods;
    List.iter (fun (sp, c) -> Hashtbl.replace default_calls sp c) x.x_defaults;
    List.iter (fun (sp, c) -> Hashtbl.replace iface_calls sp c) x.x_ifaces
  in
  let rec first n l = if n <= 0 then [] else match l with x :: r -> x :: first (n - 1) r | [] -> [] in
  let check_user (d : fn_decl) s =
    match reuse d with
    | Some x -> replay d x
    | None ->
      let diags = List.length ctx.diags and uses = List.length !generic_uses in
      methods_here := [];
      defaults_here := [];
      ifaces_here := [];
      let compares = Hashtbl.find_opt compares_direct d.fn_name in
      check_one d s;
      record d
        { x_diags = first (List.length ctx.diags - diags) ctx.diags;
          x_cb = Option.value ~default:(false, []) (Hashtbl.find_opt cb_uses d.fn_name);
          x_refs = Option.value ~default:[] (Hashtbl.find_opt fn_refs d.fn_name);
          x_compares = (match (Hashtbl.find_opt compares_direct d.fn_name, compares) with
             | Some c, Some c0 when c == c0 -> None
             | c, _ -> c);
          x_uses = first (List.length !generic_uses - uses) !generic_uses;
          x_methods = !methods_here;
          x_defaults = !defaults_here;
          x_ifaces = !ifaces_here }
  in
  List.iter (fun (d, s) -> if d.fn_foreign = None && not (builtin d) then check_user d s) sigs;
  (* the built-in methods written in Limen that were called, and those they call *)
  let checked = Hashtbl.create 16 in
  let rec more () =
    let todo = List.filter (fun ((d : fn_decl), _) -> builtin d && Hashtbl.mem used_methods d.fn_name && not (Hashtbl.mem checked d.fn_name)) sigs in
    if todo <> [] then begin
      List.iter (fun ((d : fn_decl), s) -> Hashtbl.replace checked d.fn_name (); check_one d s) todo;
      more ()
    end
  in
  more ();
  Phase.mark (!Phase.check_name ^ ": bodies");
  refuse_compared_params ctx;
  check_growing_calls ctx;
  let diags =
    List.sort
      (fun (a : Diag.t) (b : Diag.t) -> compare (a.span.file, a.span.lo) (b.span.file, b.span.lo))
      ctx.diags
  in
  (* a table test's body is checked once per case: say each problem once,
     naming the case only when just one has it *)
  let diags =
    List.rev
      (List.fold_left
         (fun acc (d : Diag.t) ->
           let same (e : Diag.t) = e.span = d.span && e.code = d.code && e.message = d.message in
           if List.exists same acc then
             List.map
               (fun (e : Diag.t) ->
                 if same e then { e with notes = List.filter (fun n -> not (String.starts_with ~prefix:case_note n)) e.notes } else e)
               acc
           else d :: acc)
         [] diags)
  in
  (* pure if its function parameters are: it holds no capability and no
     bound, its parameters holding a function are functions, it only calls
     them or passes them on to such a function, until nothing changes *)
  let cond = Hashtbl.create 16 in
  List.iter
    (fun ((d : fn_decl), s) ->
      let fns = List.filter_map (fun (p, t) -> match repr t with TFn _ -> Some p.prm_name | _ -> None) (zip d.fn_params s.ps) in
      match Hashtbl.find_opt cb_uses d.fn_name with
      | Some (false, passes)
        when fns <> [] && authority_of s.ps = [] && d.fn_bounds = [] && not (List.exists has_chan s.ps)
             && not (List.exists (fun (p, t) -> p.prm_mut && (match repr t with TFn _ -> true | _ -> false)) (zip d.fn_params s.ps))
             && List.for_all (fun t -> (match repr t with TFn _ -> true | _ -> false) || not (has_fn t)) s.ps ->
        Hashtbl.replace cond d.fn_name (fns, passes)
      | _ -> ())
    sigs;
  let changed = ref true in
  while !changed do
    changed := false;
    Hashtbl.filter_map_inplace
      (fun _ (fns, passes) -> if List.for_all (fun (g, _) -> Hashtbl.mem cond g) passes then Some (fns, passes) else (changed := true; None))
      cond
  done;
  (* the C libraries each function reaches with a Foreign, until nothing changes *)
  let libs = Hashtbl.create 16 and takes_foreign = Hashtbl.create 16 in
  List.iter
    (fun ((d : fn_decl), s) ->
      if List.mem_assoc Foreign (authority_of s.ps) then Hashtbl.replace takes_foreign d.fn_name ();
      (* "limen" is the runtime's own functions (the sql module's helpers), not a library *)
      Hashtbl.replace libs d.fn_name (match d.fn_foreign with Some fo when fo.flib <> "limen" -> [ fo.flib ] | _ -> []))
    sigs;
  let changed = ref true in
  while !changed do
    changed := false;
    List.iter
      (fun ((d : fn_decl), _) ->
        let have = Hashtbl.find libs d.fn_name in
        let more =
          List.concat_map
            (fun g -> if Hashtbl.mem takes_foreign g then Option.value ~default:[] (Hashtbl.find_opt libs g) else [])
            (Option.value ~default:[] (Hashtbl.find_opt fn_refs d.fn_name))
        in
        let now = List.sort_uniq compare (have @ more) in
        if now <> have then begin
          Hashtbl.replace libs d.fn_name now;
          changed := true
        end)
      sigs
  done;
  let infos =
    List.map
      (fun ((d : fn_decl), s) ->
        let bounds = Option.value ~default:[] (Hashtbl.find_opt fn_cur_bounds d.fn_name) in
        let through = reached_types bounds in
        let held = fn_authority s.ps through in
        { name = d.fn_name; span = d.fn_span;
          caps = List.map fst held;
          via = List.filter_map (fun (c, p) -> Option.map (fun p -> (c, p)) p) held;
          callbacks = List.exists has_fn s.ps || d.fn_bounds <> [];
          callbacks_via = List.find_map fn_via s.ps;
          shares = List.exists has_chan (s.ps @ List.concat_map snd through);
          libs = Hashtbl.find libs d.fn_name;
          pure_if = (match Hashtbl.find_opt cond d.fn_name with Some (fns, _) -> fns | None -> []) })
      (* forwarders only pass their arguments on; the methods they call are reported *)
      (List.filter (fun ((d : fn_decl), _) -> d.fn_test = None && d.fn_span.file <> Prelude.methods_file && d.fn_span.Span.file <> Prelude.file && not (Embed.is_forwarder d.fn_name)) sigs)
  in
  Phase.mark (!Phase.check_name ^ ": summary");
  (diags, infos)

(* ---------- incremental checking ---------- *)

(* What the language server keeps between checks, for each file: the
   function bodies last checked in it, with what checking each did, under a
   key made of the file's text and the declarations of the whole program.
   A module whose key is the same is not checked again: its checked
   functions take the place of the ones just loaded, and what checking
   them did is put back. A few keys a file, since one file belongs to the
   program of each open document that uses it. *)
type module_check = { mc_key : Digest.t; mc_fns : (fn_decl * effects) list }

type cache = { modules : (string, module_check list) Hashtbl.t; mutable reused : int; mutable rechecked : int }

let cache () = { modules = Hashtbl.create 16; reused = 0; rechecked = 0 }
let kept_per_file = 4

(* The declarations of [items], without function bodies or positions:
   everything a body is checked against. *)
let declarations (items : item list) =
  let b = Buffer.create 65536 in
  List.iter
    (fun it ->
      let it, file =
        match it with
        | IFn d -> (IFn { d with fn_body = { d.fn_body with stmts = []; tail = None } }, d.fn_span.file)
        | IStruct s -> (it, s.st_span.file)
        | IEnum e -> (it, e.en_span.file)
        | IIface i -> (it, i.if_span.file)
        | IType a -> (it, a.ty_span.file)
      in
      Buffer.add_string b file;
      Buffer.add_char b '\000';
      Buffer.add_string b (Astdump.items [ it ]);
      Buffer.add_char b '\n')
    items;
  Buffer.contents b

(* [check_program] for the language server: the bodies of the modules that
   did not change are not checked again. Returns the items checked, which
   hold the earlier checked functions in place of those of [user_items]. *)
let check_incremental (c : cache) (user_items : item list) : item list * Diag.t list * fn_info list =
  let decls = Digest.string (declarations user_items) in
  let key file = Option.map (fun text -> Digest.string (decls ^ file ^ "\000" ^ Digest.string text)) (Source.text file) in
  (* each file's functions, in order *)
  let files = Hashtbl.create 16 and order = ref [] in
  List.iter
    (function
      | IFn d when d.fn_foreign = None && not (refined_dropped user_items d) ->
        let f = d.fn_span.file in
        if not (Hashtbl.mem files f) then order := f :: !order;
        Hashtbl.replace files f (d :: Option.value ~default:[] (Hashtbl.find_opt files f))
      | _ -> ())
    user_items;
  let keys = Hashtbl.create 16 and hits = Hashtbl.create 16 in
  List.iter
    (fun f ->
      let fns = List.rev (Hashtbl.find files f) in
      Hashtbl.replace files f fns;
      match key f with
      | None -> ()
      | Some k -> (
        Hashtbl.replace keys f k;
        let same (m : module_check) =
          m.mc_key = k && List.length m.mc_fns = List.length fns
          && List.for_all2 (fun ((o : fn_decl), _) (d : fn_decl) -> o.fn_name = d.fn_name && o.fn_span = d.fn_span) m.mc_fns fns
        in
        match List.find_opt same (Option.value ~default:[] (Hashtbl.find_opt c.modules f)) with
        | Some m -> Hashtbl.replace hits f m
        | None -> ()))
    !order;
  (* the checked functions of unchanged modules, in place of the new ones *)
  let left = Hashtbl.create 16 in
  Hashtbl.iter (fun f (m : module_check) -> Hashtbl.replace left f (List.map fst m.mc_fns)) hits;
  let items =
    List.map
      (function
        | IFn d as it when d.fn_foreign = None && not (refined_dropped user_items d) -> (
          match Hashtbl.find_opt left d.fn_span.file with
          | Some (o :: rest) -> Hashtbl.replace left d.fn_span.file rest; IFn o
          | _ -> it)
        | it -> it)
      user_items
  in
  let reuse (d : fn_decl) =
    match Hashtbl.find_opt hits d.fn_span.file with
    | Some m -> List.assq_opt d m.mc_fns
    | None -> None
  in
  let recorded = Hashtbl.create 64 in
  let record (d : fn_decl) x = Hashtbl.replace recorded d.fn_span.file ((d, x) :: Option.value ~default:[] (Hashtbl.find_opt recorded d.fn_span.file)) in
  let diags, infos = check_program ~reuse ~record items in
  Hashtbl.iter
    (fun f (fns : fn_decl list) ->
      if Hashtbl.mem hits f then c.reused <- c.reused + 1
      else begin
        c.rechecked <- c.rechecked + 1;
        match (Hashtbl.find_opt keys f, Hashtbl.find_opt recorded f) with
        | Some k, Some done_ ->
          let done_ = List.rev done_ in
          (* kept only when every body was checked, in order, and what each
             reported is in this file (a problem in another file could move) *)
          if List.length done_ = List.length fns
             && List.for_all2 (fun (o, x) d -> o == d && List.for_all (fun (g : Diag.t) -> g.span.file = f) x.x_diags) done_ fns
          then begin
            let others = List.filter (fun m -> m.mc_key <> k) (Option.value ~default:[] (Hashtbl.find_opt c.modules f)) in
            Hashtbl.replace c.modules f ({ mc_key = k; mc_fns = done_ } :: List.filteri (fun i _ -> i < kept_per_file - 1) others)
          end
        | _ -> ()
      end)
    files;
  (items, diags, infos)
