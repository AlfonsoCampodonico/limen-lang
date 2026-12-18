(* `@derive(...)` on a struct or an enum (SPEC 4): what the compiler writes
   for a type that asks.

   Limen already compares, orders, keys and prints every value by its shape,
   so three of the six names write nothing. `eq`, `ord` and `hash` are
   promises the checker holds the declaration to (E0132): the type has `==`,
   has `<`, can be a map key, and stays that way when a field is added.

   The other three write a function, once per declaration, when modules have
   loaded and before checking, so the checker and the backends see ordinary
   code ([written], beside [Embed.forwarders]):

   - `show`: the method `to_str`, which built-in types have and structs and
     enums do not: `fn to_str(self: T) -> Str { "{self}" }`.
   - `default`: a function without parameters that makes the type's default
     value, a struct with each field's default, an enum's first variant. No
     program can name it (`default$T`); `default()` reaches it where a value
     of the type is expected, which `Derive.expand` settles once the program
     has checked.

   - `shape`: a function that returns the type's `shape.Of[T]` (the
     standard library's shape module): the type's description, a function
     from a value to a `shape.Value`, and one back. It takes the shape of
     each type parameter, and no program can name it (`shape$T`);
     `shape.of()` reaches it where a `shape.Of` of the type is expected,
     which `Derive.expand` settles too. It is written only in a program
     that uses the shape module, which is all that can call it. A library
     that converts types takes a `shape.Of[T]` and is ordinary generic
     code: this is how a library has a derive of its own.

   A field's default is decided by its type as written, [default_of], and
   its shape by [shape_of]; the checker reports the fields that have none
   with the same functions, so the two cannot disagree. `limen derive FILE`
   prints what is written here. *)
open Ast

(* Why a type has no default. *)
type lack =
  | Param of string (* a type parameter: nothing says what it will be *)
  | Underived of string (* a struct or enum without `@derive(default)` *)
  | Payload of string (* the enum's own first variant, which holds values *)
  | Never of ty_expr (* a function, a capability, a channel, an array, a `dyn` value, a type of the prelude *)
  | Broken (* a type whose own `@derive` cannot be written, reported there *)
  | Again of string (* `shape`: the type holds this type, which holds it, with type arguments other than its parameters *)
  | Private of string * string (* `shape`: a struct, and its field private to another module than the one that asks *)

(* The function `default()` calls for type [n]: `default$Config`, in the
   type's module (`shapes.default$Config`). *)
let written_name what n =
  match String.rindex_opt n '.' with
  | Some i -> String.sub n 0 (i + 1) ^ what ^ "$" ^ String.sub n (i + 1) (String.length n - i - 1)
  | None -> what ^ "$" ^ n

let default_name n = written_name "default" n

(* The function `shape.of()` calls for type [n]: `shape$User`, in the
   type's module. *)
let shape_name n = written_name "shape" n

(* A type's name without its module: `User` of `models.User`. *)
let bare n = match String.rindex_opt n '.' with Some i -> String.sub n (i + 1) (String.length n - i - 1) | None -> n

let has what d = List.mem_assoc what (derived d)

type tables = { structs : (string, struct_decl) Hashtbl.t; enums : (string, enum_decl) Hashtbl.t; refined : (string, ty_expr) Hashtbl.t (* refined types, each with its base *) }

let tables (items : item list) =
  let t = { structs = Hashtbl.create 16; enums = Hashtbl.create 16; refined = Hashtbl.create 4 } in
  List.iter
    (function
      | IStruct s -> Hashtbl.replace t.structs s.st_name s
      | IEnum e -> Hashtbl.replace t.enums e.en_name e
      | IType { ty_name; ty_where = Some _; ty_body; ty_gen = []; _ } -> Hashtbl.replace t.refined ty_name ty_body
      | _ -> ())
    items;
  t

let fixed = [ "Int"; "Int64"; "Int8"; "Int16"; "Int32"; "UInt8"; "UInt16"; "UInt32"; "UInt64" ]

(* The default of an enum: its first variant, which holds nothing. *)
let first_variant (e : enum_decl) =
  match e.en_variants with
  | (v, _, []) :: _ -> Ok v
  | (v, _, _) :: _ -> Error (Payload v)
  | [] -> Error Broken

(* The default value of a type as it is written once modules have loaded
   (names qualified, aliases gone), every node at [sp]; [gen] are the type
   parameters in scope, [seen] the structs whose defaults this one is part
   of (a struct that holds itself is E0114). *)
let rec default_of ?(seen = []) t ~gen sp (ty : ty_expr) : (expr, lack) result =
  let ex d = { edesc = d; espan = sp; ety = Types.TErr; einst = []; ecallee = None } in
  match ty.tdesc with
  | TyUnit -> Ok (ex EUnit)
  | TyName (n, []) when List.mem n gen -> Error (Param n)
  | TyName (n, []) when List.mem n fixed -> Ok (ex (EInt 0L))
  | TyName ("Float", []) -> Ok (ex (EFloat 0.0))
  | TyName ("Float32", []) -> Ok (ex (EFloat 0.0))
  | TyName ("Bool", []) -> Ok (ex (EBool false))
  | TyName ("Str", []) -> Ok (ex (EStr []))
  | TyName ("Bytes", []) -> Ok (ex (EMethod (ex (EStr []), "to_bytes", sp, [])))
  | TyName ("List", [ _ ]) -> Ok (ex (EList []))
  | TyName ("Map", [ _; _ ]) -> Ok (ex (ECall (ex (EVar "map"), [])))
  | TyName ("Option", [ _ ]) -> Ok (ex (EField (ex (EVar "Option"), "None", sp)))
  | TyName (n, args) when is_tuple_name n ->
    let rec go i = function
      | [] -> Ok []
      | a :: rest -> (
        match default_of ~seen t ~gen sp a with
        | Error l -> Error l
        | Ok e -> ( match go (i + 1) rest with Ok fs -> Ok ((string_of_int i, sp, e) :: fs) | Error l -> Error l))
    in
    Result.map (fun fs -> ex (EStruct (n, sp, fs))) (go 0 args)
  | TyName (n, _) -> (
    let call = Ok (ex (ECall (ex (EVar (default_name n)), []))) in
    match (Hashtbl.find_opt t.structs n, Hashtbl.find_opt t.enums n) with
    | Some s, _ when has "default" s.st_derive -> if List.mem n seen || lacking_fields ~seen:(n :: seen) t s sp <> [] then Error Broken else call
    | _, Some e when has "default" e.en_derive -> if Result.is_ok (first_variant e) then call else Error Broken
    | Some { st_span; _ }, _ | _, Some { en_span = st_span; _ } -> if st_span.file = Prelude.file then Error (Never ty) else Error (Underived n)
    | None, None -> Error (Never ty))
  | TyFn _ | TyInt _ | TyMut _ -> Error (Never ty)

(* The fields of a struct that have no default, each with why. *)
and lacking_fields ?(seen = []) t (s : struct_decl) sp =
  List.filter_map (fun (f, _, ty) -> match default_of ~seen t ~gen:s.st_gen sp ty with Error l -> Some (f, ty, l) | Ok _ -> None) s.st_fields

(* ---------- `shape` ---------- *)

(* The shape module's function for a type without parts, and for one whose
   parts are its type arguments. *)
let shape_plain =
  [ ("Int", "int"); ("Int64", "int"); ("Float", "float"); ("Float32", "float32"); ("Bool", "bool"); ("Str", "str"); ("Bytes", "bytes"); ("Int8", "int8"); ("Int16", "int16");
    ("Int32", "int32"); ("UInt8", "uint8"); ("UInt16", "uint16"); ("UInt32", "uint32"); ("UInt64", "uint64") ]

let shape_made = [ ("List", (1, "list")); ("Option", (1, "option")); ("Map", (2, "map_of")); ("Result", (2, "result")) ]

(* [name], or the first of `name_`, `name__` that is not [taken]. *)
let rec fresh name taken = if List.mem name taken then fresh (name ^ "_") taken else name

(* The structs and enums with `@derive(shape)` that [ty] names, anywhere
   in it. *)
let rec named t (ty : ty_expr) =
  match ty.tdesc with
  | TyName (n, args) ->
    let here =
      match (Hashtbl.find_opt t.structs n, Hashtbl.find_opt t.enums n) with
      | Some s, _ when has "shape" s.st_derive -> [ n ]
      | _, Some e when has "shape" e.en_derive -> [ n ]
      | _ -> []
    in
    here @ List.concat_map (named t) args
  | TyFn (ps, r) -> List.concat_map (named t) (r :: ps)
  | TyMut a -> named t a
  | TyUnit | TyInt _ -> []

(* The types of the parts of a struct or an enum with `@derive(shape)`. *)
let parts t n =
  match (Hashtbl.find_opt t.structs n, Hashtbl.find_opt t.enums n) with
  | Some s, _ when has "shape" s.st_derive -> List.map (fun (_, _, ty) -> ty) s.st_fields
  | _, Some e when has "shape" e.en_derive -> List.concat_map (fun (_, _, tys) -> tys) e.en_variants
  | _ -> []

(* Whether the struct or enum [n] with `@derive(shape)` holds itself,
   directly or through other types (`struct Tree { kids: List[Tree] }`).
   Its shape's function then takes the types whose shapes are being made
   around it, and where it is one of them, describes itself as
   `Type.Again`: so a description ends, and its conversions reach the
   shape again only when a value is converted. *)
let cyclic t n =
  let seen = Hashtbl.create 8 in
  let rec reaches = function
    | [] -> false
    | m :: _ when m = n -> true
    | m :: rest when Hashtbl.mem seen m -> reaches rest
    | m :: rest ->
      Hashtbl.replace seen m ();
      reaches (List.concat_map (named t) (parts t m) @ rest)
  in
  reaches (List.concat_map (named t) (parts t n))

(* The shape of a type as it is written once modules have loaded: a call
   of the shape module ([q], its name in the program) or of the function a
   `@derive(shape)` wrote, every node at [sp]. [params] are the type
   parameters in scope, each with the variable that holds its shape, and
   [seen] the types this one is part of: a type that holds itself has no
   shape only when it holds itself with type arguments other than its
   own parameters (`Again`), which would make a new type at each level.
   A call of a type that holds itself ([cyclic]) passes [path], the types
   whose shapes are being made around it (`[]` where none is). The file of
   [sp] is the one that asks: a shape reads and builds every field, so it
   must be able to name them (`Private`). *)
let rec shape_of ?(seen = []) ?path t ~q ~params sp (ty : ty_expr) : (expr, lack) result =
  let ex d = { edesc = d; espan = sp; ety = Types.TErr; einst = []; ecallee = None } in
  let call f args = ex (ECall (ex (EVar f), args)) in
  let rec all = function
    | [] -> Ok []
    | a :: rest -> ( match shape_of ~seen ?path t ~q ~params sp a with Error l -> Error l | Ok e -> Result.map (fun es -> e :: es) (all rest))
  in
  let made n shapes = call (shape_name n) (if cyclic t n then shapes @ [ (match path with Some p -> p | None -> ex (EList [])) ] else shapes) in
  (* a struct or an enum with `@derive(shape)`, whose parts lack [lacks] *)
  let derived n args hidden lacks =
    if List.mem n seen then
      if List.for_all (fun (a : ty_expr) -> match a.tdesc with TyName (g, []) -> List.mem_assoc g params | _ -> false) args then Result.map (made n) (all args)
      else Error (Again n)
    else
      let lacks = lacks () in
      let first f = List.find_map (fun (_, _, l) -> f l) lacks in
      match (first (function Again m -> Some m | _ -> None), hidden, first (function Private (m, f) -> Some (m, f) | _ -> None), lacks) with
      | Some m, _, _, _ -> Error (Again m)
      | None, Some (f, _, _), _, _ -> Error (Private (n, f))
      | None, None, Some (m, f), _ -> Error (Private (m, f))
      | None, None, None, _ :: _ -> Error Broken
      | None, None, None, [] -> Result.map (made n) (all args)
  in
  match ty.tdesc with
  | TyName (n, []) when List.mem_assoc n params -> Ok (ex (EVar (List.assoc n params)))
  | TyName (n, []) when List.mem_assoc n shape_plain -> Ok (call (q ^ "." ^ List.assoc n shape_plain) [])
  (* a `Simd`: its lane type's function, for every number of lanes *)
  | TyName ("Simd", [ { tdesc = TyName (l, []); _ }; _ ]) when List.mem_assoc l shape_plain && l <> "Str" && l <> "Bytes" ->
    Ok (call (q ^ ".simd_" ^ List.assoc l shape_plain) [])
  | TyName (n, args) when (match List.assoc_opt n shape_made with Some (k, _) -> k = List.length args | None -> false) ->
    Result.map (call (q ^ "." ^ snd (List.assoc n shape_made))) (all args)
  | TyName (n, args) when is_tuple_name n && List.length args >= 2 && List.length args <= 4 ->
    Result.map (call (Printf.sprintf "%s.tuple%d" q (List.length args))) (all args)
  | TyName (n, _) when is_tuple_name n -> Error (Never ty)
  (* a refined type: its base's shape, checked as it is built by the
     functions the loader wrote for it, `Port$from` and `Port$to` *)
  | TyName (n, []) when Hashtbl.mem t.refined n ->
    Result.map (fun b -> call (q ^ ".refined") [ b; ex (EVar (n ^ "$from")); ex (EVar (n ^ "$to")) ]) (shape_of ~seen ?path t ~q ~params sp (Hashtbl.find t.refined n))
  | TyName (n, args) -> (
    match (Hashtbl.find_opt t.structs n, Hashtbl.find_opt t.enums n) with
    | Some s, _ when has "shape" s.st_derive -> derived n args (List.find_opt (fun (f, _, _) -> not (Embed.shows s sp.Span.file f)) s.st_fields) (fun () -> shapeless_fields ~seen:(n :: seen) t s sp)
    | _, Some e when has "shape" e.en_derive -> if e.en_variants = [] then Error Broken else derived n args None (fun () -> shapeless_variants ~seen:(n :: seen) t e sp)
    | Some { st_span; _ }, _ | _, Some { en_span = st_span; _ } -> if st_span.file = Prelude.file then Error (Never ty) else Error (Underived n)
    | None, None -> Error (Never ty))
  | TyUnit | TyFn _ | TyInt _ | TyMut _ -> Error (Never ty)

(* The fields of a struct that have no shape, each with why. *)
and shapeless_fields ?(seen = []) t (s : struct_decl) sp =
  let params = List.map (fun g -> (g, g)) s.st_gen in
  List.filter_map (fun (f, _, ty) -> match shape_of ~seen t ~q:"shape" ~params sp ty with Error l -> Some (f, ty, l) | Ok _ -> None) s.st_fields

(* The variants of an enum that hold a value without a shape. *)
and shapeless_variants ?(seen = []) t (e : enum_decl) sp =
  let params = List.map (fun g -> (g, g)) e.en_gen in
  List.concat_map
    (fun (v, _, tys) -> List.filter_map (fun ty -> match shape_of ~seen t ~q:"shape" ~params sp ty with Error l -> Some (v, ty, l) | Ok _ -> None) tys)
    e.en_variants

(* What keeps type [n] from its `@derive(shape)`, of what its parts lack:
   the first field (or variant) without a shape, with its type and why.
   None when the reason is another type's, reported there. *)
let shape_problem n lacks = List.find_opt (function _, _, Broken -> false | _, _, Again m -> m = n | _ -> true) lacks

let self_ty n gen sp = { tdesc = TyName (n, List.map (fun g -> { tdesc = TyName (g, []); tspan = sp }) gen); tspan = sp }

(* The body of the function `@derive(shape)` writes for a struct or an
   enum that has a shape: the shape of each part, by name, then the
   `shape.Of` made of them, and the function's parameters, a shape for
   each type parameter. *)
let shape_body t ~q sp n gen (decl : [ `Struct of struct_decl | `Enum of enum_decl ]) =
  let ex d = { edesc = d; espan = sp; ety = Types.TErr; einst = []; ecallee = None } in
  let var n = ex (EVar n) and str s = ex (EStr [ SPLit s ]) and int n = ex (EInt (Int64.of_int n)) in
  let call f args = ex (ECall (var (q ^ "." ^ f), args)) in
  let te d = { tdesc = d; tspan = sp } in
  let let_ name e = { sdesc = SLet (false, name, sp, None, e); sspan = sp } in
  let field x f = ex (EField (x, f, sp)) in
  let part what local arg = ex (ECall (field (var local) what, [ arg ])) in
  let try_ e = ex (ETry (e, None)) in
  let made enum v args = ex (EMethod (var (q ^ "." ^ enum), v, sp, args)) in
  let closure name ty body = ex (EClosure ([ (name, Some ty, sp) ], body)) in
  let self = self_ty n gen sp and value = te (TyName (q ^ ".Value", [])) in
  let locals =
    match decl with
    | `Struct s -> List.map (fun (f, _, _) -> f) s.st_fields
    | `Enum e -> List.concat (List.mapi (fun i (_, _, tys) -> List.mapi (fun j _ -> Printf.sprintf "v%d_%d" i j) tys) e.en_variants)
  in
  let params = List.map (fun g -> (g, fresh (String.lowercase_ascii g) locals)) gen in
  (* a type that holds itself takes the types whose shapes are made around
     it ([path]), and passes them on with itself ([within]) *)
  let cyc = cyclic t n in
  let taken = locals @ List.map snd params in
  let path = fresh "path" taken and within = fresh "within" taken in
  let shape ty = Result.get_ok (shape_of ~seen:[ n ] ?path:(if cyc then Some (var within) else None) t ~q ~params sp ty) in
  let x = fresh "x" locals and v = fresh "v" locals in
  let stmts, ty, to_, from =
    match decl with
    | `Struct s ->
      let f = fresh "f" locals in
      let key name = match List.assoc_opt name s.st_keys with Some (k, _, _) -> k | None -> name in
      (* a field with `@tag(...)` carries its strings *)
      let described name =
        match List.assoc_opt name s.st_tags with
        | Some (tags, _) -> call "tagged" [ str name; str (key name); field (var name) "ty"; ex (EList (List.map str tags)) ]
        | None -> call "field" [ str name; str (key name); field (var name) "ty" ]
      in
      ( List.map (fun (name, _, ty) -> let_ name (shape ty)) s.st_fields,
        made "Type" "Struct" [ str (bare n); ex (EList (List.map described locals)) ],
        made "Value" "Fields" [ ex (EList (List.map (fun name -> part "to" name (field (var x) name)) locals)) ],
        ex
          (EBlock
             { stmts = [ let_ f (try_ (call "fields" [ var v; int (List.length locals) ])) ];
               tail = Some (ex (ECall (var "Ok", [ ex (EStruct (n, sp, List.mapi (fun i name -> (name, sp, try_ (part "from" name (ex (EIndex (var f, int i)))))) locals)) ])));
               bspan = sp }) )
    | `Enum e ->
      let p = fresh "p" locals in
      let local i j = Printf.sprintf "v%d_%d" i j in
      let last = List.length e.en_variants - 1 in
      ( List.concat (List.mapi (fun i (_, _, tys) -> List.mapi (fun j ty -> let_ (local i j) (shape ty)) tys) e.en_variants),
        made "Type" "Enum"
          [ str (bare n);
            ex (EList (List.mapi (fun i (vn, _, tys) -> call "case" [ str vn; ex (EList (List.mapi (fun j _ -> field (var (local i j)) "ty") tys)) ]) e.en_variants)) ],
        ex
          (EMatch
             ( var x,
               List.mapi
                 (fun i (vn, _, tys) ->
                   { apat = { pdesc = PVariant (Some n, vn, List.mapi (fun j _ -> { pdesc = PBind (Printf.sprintf "a%d" j); pspan = sp }) tys); pspan = sp };
                     aguard = None;
                     abody = made "Value" "Variant" [ int i; ex (EList (List.mapi (fun j _ -> part "to" (local i j) (var (Printf.sprintf "a%d" j))) tys)) ] })
                 e.en_variants )),
        ex
          (EBlock
             { stmts = [ let_ p (try_ (call "variant_of" [ var v; ex (EList (List.map (fun (_, _, tys) -> int (List.length tys)) e.en_variants)) ])) ];
               tail =
                 Some
                   (ex
                      (EMatch
                         ( field (var p) "0",
                           List.mapi
                             (fun i (vn, _, tys) ->
                               let held = List.mapi (fun j _ -> try_ (part "from" (local i j) (ex (EIndex (field (var p) "1", int j))))) tys in
                               { apat = { pdesc = (if i = last then PWild else PInt (Int64.of_int i)); pspan = sp };
                                 aguard = None;
                                 abody = ex (ECall (var "Ok", [ (if tys = [] then field (var n) vn else ex (EMethod (var n, vn, sp, held))) ])) })
                             e.en_variants )));
               bspan = sp }) )
  in
  let of_ = ex (EStruct (q ^ ".Of", sp, [ ("ty", sp, ty); ("to", sp, closure x self to_); ("from", sp, closure v value from) ])) in
  let prms =
    List.map
      (fun (g, name) ->
        { prm_name = name; prm_span = sp; prm_ty = te (TyName (q ^ ".Of", [ te (TyName (g, [])) ])); prm_default = None; prm_mut = false })
      params
  in
  let strs = te (TyName ("List", [ te (TyName ("Str", [])) ])) in
  let prms, stmts =
    if not cyc then (prms, stmts)
    else
      (* where its shape is already being made, it is `Type.Again`, and its
         conversions make the shape again when a value is converted *)
      let again =
        ex (ECall (var (q ^ ".again"), [ str (bare n); ex (EClosure ([], ex (ECall (var (shape_name n), List.map (fun (_, p) -> var p) params @ [ ex (EList []) ])))) ]))
      in
      let stop = { stmts = [ { sdesc = SReturn (Some again); sspan = sp } ]; tail = None; bspan = sp } in
      ( prms @ [ { prm_name = path; prm_span = sp; prm_ty = strs; prm_default = None; prm_mut = false } ],
        { sdesc = SExpr (ex (EIf (ex (EMethod (var path, "contains", sp, [ str n ])), stop, None))); sspan = sp }
        :: let_ within (ex (EBin (Add, var path, ex (EList [ str n ]))))
        :: stmts )
  in
  (prms, te (TyName (q ^ ".Of", [ self ])), stmts, of_)

let fn_item ?(stmts = []) name sp gen bounds pub params ret tail =
  IFn
    { fn_name = name; fn_span = sp; fn_gen = gen; fn_params = params; fn_ret = Some ret; fn_body = { stmts; tail = Some tail; bspan = sp };
      fn_test = None; fn_bench = false; fn_virtual = false; fn_table = None; fn_forall = []; fn_contracts = []; fn_pub = pub; fn_bounds = bounds; fn_foreign = None;
      fn_deprecated = None; fn_convert = None }

(* The functions the loaded program's `@derive`s ask for, in the order of
   the declarations and of the names in each. A `show` on a type that has
   its own `to_str`, and a `default` the type cannot have, write nothing:
   the checker reports both (E0106, E0132). *)
let written ?shape (items : item list) : item list =
  let t = tables (Prelude.items () @ items) in
  let fns = Hashtbl.create 64 in
  List.iter (function IFn d -> Hashtbl.replace fns d.fn_name () | _ -> ()) items;
  let one n gen bounds pub (what, sp) value shaped value_decl =
    let ex d = { edesc = d; espan = sp; ety = Types.TErr; einst = []; ecallee = None } in
    match what with
    | "show" when not (Hashtbl.mem fns (n ^ "::to_str")) ->
      let self = { prm_name = "self"; prm_span = sp; prm_ty = self_ty n gen sp; prm_default = None; prm_mut = false } in
      [ fn_item (n ^ "::to_str") sp gen bounds pub [ self ] { tdesc = TyName ("Str", []); tspan = sp } (ex (EStr [ SPExpr (ex (EVar "self")) ])) ]
    | "default" -> ( match value sp with Some e -> [ fn_item (default_name n) sp gen bounds pub [] (self_ty n gen sp) e ] | None -> [])
    | "shape" -> (
      (* only where the program uses the shape module: nothing else calls it *)
      match shape with
      | Some q when shaped sp -> let prms, ret, stmts, tail = shape_body t ~q sp n gen (value_decl ()) in [ fn_item ~stmts (shape_name n) sp gen bounds pub prms ret tail ]
      | _ -> [])
    | _ -> []
  in
  List.concat_map
    (function
      | IStruct s ->
        let value sp =
          if lacking_fields t s sp <> [] then None
          else
            let ex d = { edesc = d; espan = sp; ety = Types.TErr; einst = []; ecallee = None } in
            Some (ex (EStruct (s.st_name, sp, List.map (fun (f, _, ty) -> (f, sp, Result.get_ok (default_of t ~gen:s.st_gen sp ty))) s.st_fields)))
        in
        let shaped sp = shapeless_fields ~seen:[ s.st_name ] t s sp = [] in
        List.concat_map (fun d -> one s.st_name s.st_gen s.st_bounds s.st_pub d value shaped (fun () -> `Struct s)) (derived s.st_derive)
      | IEnum e ->
        let value sp =
          match first_variant e with
          | Ok v ->
            let ex d = { edesc = d; espan = sp; ety = Types.TErr; einst = []; ecallee = None } in
            Some (ex (EField (ex (EVar e.en_name), v, sp)))
          | Error _ -> None
        in
        let shaped sp = e.en_variants <> [] && shapeless_variants ~seen:[ e.en_name ] t e sp = [] in
        List.concat_map (fun d -> one e.en_name e.en_gen e.en_bounds e.en_pub d value shaped (fun () -> `Enum e)) (derived e.en_derive)
      | _ -> [])
    items

(* ---------- `limen derive FILE` ---------- *)

let rec show_ty (t : ty_expr) =
  match t.tdesc with
  | TyUnit -> "()"
  | TyName (n, args) when is_tuple_name n -> "(" ^ String.concat ", " (List.map show_ty args) ^ ")"
  | TyName (n, []) -> n
  | TyName ("dyn", [ i ]) -> "dyn " ^ show_ty i
  | TyName (n, args) -> n ^ "[" ^ String.concat ", " (List.map show_ty args) ^ "]"
  | TyFn (ps, r) -> "fn(" ^ String.concat ", " (List.map show_ty ps) ^ ") -> " ^ show_ty r
  | TyInt n -> string_of_int n
  | TyMut t -> "mut " ^ show_ty t

(* An expression [written] makes, as source. *)
let rec show_expr (e : expr) =
  match e.edesc with
  | EInt n -> Int64.to_string n
  | EFloat _ -> "0.0"
  | EBool b -> string_of_bool b
  | EUnit -> "()"
  | EStr [] -> "\"\""
  | EStr _ -> "\"{self}\""
  | EList _ -> "[]"
  | ECall ({ edesc = EVar "map"; _ }, _) -> "map()"
  | ECall _ -> "default()"
  | EMethod (x, m, _, _) -> show_expr x ^ "." ^ m ^ "()"
  | EField (x, v, _) -> show_expr x ^ "." ^ v
  | EVar n -> n
  | EStruct (n, _, fs) when is_tuple_name n -> "(" ^ String.concat ", " (List.map (fun (_, _, x) -> show_expr x) fs) ^ ")"
  | EStruct (n, _, []) -> n ^ " {}"
  | EStruct (n, _, fs) -> n ^ " { " ^ String.concat ", " (List.map (fun (f, _, x) -> f ^ ": " ^ show_expr x) fs) ^ " }"
  | _ -> "..."

(* A name of the loaded program as a file writes it: a variant of
   `models.Pet` is `models.Dog`, and of `Pet`, `Pet.Dog`. *)
let variant_src enum v = match String.rindex_opt enum '.' with Some i -> String.sub enum 0 (i + 1) ^ v | None -> enum ^ "." ^ v

let str_src s =
  let b = Buffer.create (String.length s + 2) in
  String.iter
    (function
      | '\\' -> Buffer.add_string b "\\\\"
      | '"' -> Buffer.add_string b "\\\""
      | '{' -> Buffer.add_string b "\\{"
      | '\n' -> Buffer.add_string b "\\n"
      | '\t' -> Buffer.add_string b "\\t"
      | c -> Buffer.add_char b c)
    s;
  "\"" ^ Buffer.contents b ^ "\""

(* An expression of a `shape` function as source, its lines after the
   first indented by [ind]. The shape of another type with
   `@derive(shape)` is written as a program reaches it, `shape.of()` ([q]
   is the shape module's name). *)
let rec src q ind (e : expr) =
  let src = src q in
  let list es = String.concat ", " (List.map (src ind) es) in
  let pad = ind ^ "    " in
  match e.edesc with
  | EInt n -> Int64.to_string n
  | EStr [] -> "\"\""
  | EStr [ SPLit s ] -> str_src s
  | EVar n -> n
  | EList es -> "[" ^ list es ^ "]"
  | ECall (({ edesc = EField _; _ } as f), args) -> "(" ^ src ind f ^ ")(" ^ list args ^ ")"
  | ECall ({ edesc = EVar f; _ }, _) when Interp_util.find_sub f "shape$" 0 <> None -> q ^ ".of()"
  | ECall (f, args) -> src ind f ^ "(" ^ list args ^ ")"
  | EBin (Add, a, b) -> src ind a ^ " + " ^ src ind b
  | EMethod ({ edesc = EVar enum; _ }, v, _, args) -> variant_src enum v ^ "(" ^ list args ^ ")"
  | EField ({ edesc = EVar n; _ }, v, _) when String.contains n '.' -> variant_src n v
  | EField (x, f, _) -> src ind x ^ "." ^ f
  | EIndex (x, i) -> src ind x ^ "[" ^ src ind i ^ "]"
  | ETry (x, _) -> src ind x ^ "?"
  | EClosure (ps, body) ->
    "|" ^ String.concat ", " (List.map (fun (n, t, _) -> match t with Some t -> n ^ ": " ^ show_ty t | None -> n) ps) ^ "| " ^ src ind body
  | EStruct (n, _, fs) -> n ^ " { " ^ String.concat ", " (List.map (fun (f, _, x) -> f ^ ": " ^ src ind x) fs) ^ " }"
  | EBlock b -> "{\n" ^ String.concat "" (List.map (fun l -> pad ^ l ^ "\n") (block_src q pad b)) ^ ind ^ "}"
  | EMatch (x, arms) ->
    "match " ^ src ind x ^ " {\n"
    ^ String.concat "" (List.map (fun a -> pad ^ pat_src a.apat ^ " => " ^ src pad a.abody ^ ",\n") arms)
    ^ ind ^ "}"
  | _ -> "..."

and pat_src (p : pat) =
  match p.pdesc with
  | PInt n -> Int64.to_string n
  | PBind n -> n
  | PVariant (Some enum, v, []) -> variant_src enum v
  | PVariant (Some enum, v, ps) -> variant_src enum v ^ "(" ^ String.concat ", " (List.map pat_src ps) ^ ")"
  | _ -> "_"

(* A block's statements and its value, one line each. *)
and block_src q ind (b : block) =
  List.concat_map
    (fun s ->
      match s.sdesc with
      | SLet (_, n, _, _, e) -> [ "let " ^ n ^ " = " ^ src q ind e ]
      | SExpr { edesc = EIf (c, b, None); _ } -> [ "if " ^ src q ind c ^ " {" ] @ List.map (fun l -> "    " ^ l) (block_src q (ind ^ "    ") b) @ [ "}" ]
      | SReturn (Some e) -> [ "return " ^ src q ind e ]
      | _ -> [ "..." ])
    b.stmts
  @ match b.tail with Some e -> [ src q ind e ] | None -> []

(* A function [written] makes, as source: a method by its name, the
   default as `default`, which is how a program reaches it. *)
let show_fn (d : fn_decl) =
  let shape = Interp_util.find_sub d.fn_name "shape$" 0 <> None in
  let name =
    match Interp_util.find_sub d.fn_name "::" 0 with
    | Some i -> String.sub d.fn_name (i + 2) (String.length d.fn_name - i - 2)
    | None -> if shape then "shape" else "default"
  in
  let gen =
    if d.fn_gen = [] then ""
    else
      "["
      ^ String.concat ", "
          (List.map (fun g -> match List.assoc_opt g d.fn_bounds with Some bs -> g ^ ": " ^ String.concat " + " (List.map show_ty bs) | None -> g) d.fn_gen)
      ^ "]"
  in
  (* a shape's function is the shapes of its parts, then the `shape.Of`
     made of them, a field to a line *)
  let body =
    match d.fn_body.tail with
    | Some { edesc = EStruct (n, _, fs); _ } when shape ->
      let q = String.sub n 0 (String.length n - 3) in
      String.concat "\n    "
        (block_src q "    " { d.fn_body with tail = None }
        @ [ n ^ " {" ] @ List.map (fun (f, _, x) -> "    " ^ f ^ ": " ^ src q "        " x ^ ",") fs @ [ "}" ])
    | Some e -> show_expr e
    | None -> ""
  in
  Printf.sprintf "%sfn %s%s(%s) -> %s {\n    %s\n}"
    (if d.fn_pub then "pub " else "")
    name gen
    (String.concat ", " (List.map (fun p -> p.prm_name ^ ": " ^ show_ty p.prm_ty) d.fn_params))
    (match d.fn_ret with Some t -> show_ty t | None -> "()")
    body

(* What the `@derive`s of the types declared in [file] wrote, of the
   loaded and checked program [items]: `limen derive FILE` prints it. *)
let shown file (items : item list) =
  let fn_at name (sp : span) = List.find_map (function IFn d when d.fn_name = name && d.fn_span = sp -> Some d | _ -> None) items in
  let one n derive =
    let ns = derived derive in
    let head = Printf.sprintf "// @derive(%s) on %s" (String.concat ", " (List.map fst ns)) n in
    let built =
      List.filter_map
        (fun (k, _) ->
          match k with
          | "eq" -> Some (Printf.sprintf "// eq: built in, nothing written (every part of %s has `==`)" n)
          | "ord" -> Some (Printf.sprintf "// ord: built in, nothing written (every part of %s has `<`)" n)
          | "hash" -> Some (Printf.sprintf "// hash: built in, nothing written (every part of %s can be a map key)" n)
          | _ -> None)
        ns
    in
    let fns =
      List.filter_map
        (fun (k, sp) ->
          match k with
          | "show" -> Option.map show_fn (fn_at (n ^ "::to_str") sp)
          | "default" -> Option.map (fun d -> Printf.sprintf "// `default()`, where a %s is expected\n%s" n (show_fn d)) (fn_at (default_name n) sp)
          | "shape" -> (
            match fn_at (shape_name n) sp with
            | Some d -> Some (Printf.sprintf "// `shape.of()`, where the shape of %s is expected\n%s" n (show_fn d))
            | None -> Some "// shape: nothing written (the program does not use the shape module)")
          | _ -> None)
        ns
    in
    String.concat "\n\n" (String.concat "\n" (head :: built) :: fns)
  in
  let blocks =
    List.filter_map
      (function
        | IStruct ({ st_derive = Some _; _ } as s) when s.st_span.file = file -> Some (one s.st_name s.st_derive)
        | IEnum ({ en_derive = Some _; _ } as e) when e.en_span.file = file -> Some (one e.en_name e.en_derive)
        | _ -> None)
      items
  in
  if blocks = [] then "" else String.concat "\n\n" blocks ^ "\n"
