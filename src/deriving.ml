(* `@derive(...)` on a struct or an enum (SPEC 4): what the compiler writes
   for a type that asks.

   Limen already compares, orders, keys and prints every value by its shape,
   so three of the five names write nothing. `eq`, `ord` and `hash` are
   promises the checker holds the declaration to (E0132): the type has `==`,
   has `<`, can be a map key, and stays that way when a field is added.

   The other two write a function, once per declaration, when modules have
   loaded and before checking, so the checker and the backends see ordinary
   code ([written], beside [Embed.forwarders]):

   - `show`: the method `to_str`, which built-in types have and structs and
     enums do not: `fn to_str(self: T) -> Str { "{self}" }`.
   - `default`: a function without parameters that makes the type's default
     value, a struct with each field's default, an enum's first variant. No
     program can name it (`default$T`); `default()` reaches it where a value
     of the type is expected, which `Derive.expand` settles once the program
     has checked.

   A field's default is decided by its type as written, [default_of]; the
   checker reports the fields that have none with the same function, so the
   two cannot disagree. `limen derive FILE` prints what is written here. *)
open Ast

(* Why a type has no default. *)
type lack =
  | Param of string (* a type parameter: nothing says what it will be *)
  | Underived of string (* a struct or enum without `@derive(default)` *)
  | Payload of string (* the enum's own first variant, which holds values *)
  | Never of ty_expr (* a function, a capability, a channel, an array, a `dyn` value, a type of the prelude *)
  | Broken (* a type whose own `@derive(default)` cannot be written, reported there *)

(* The function `default()` calls for type [n]: `default$Config`, in the
   type's module (`shapes.default$Config`). *)
let default_name n =
  match String.rindex_opt n '.' with
  | Some i -> String.sub n 0 (i + 1) ^ "default$" ^ String.sub n (i + 1) (String.length n - i - 1)
  | None -> "default$" ^ n

let has what d = List.mem_assoc what (derived d)

type tables = { structs : (string, struct_decl) Hashtbl.t; enums : (string, enum_decl) Hashtbl.t }

let tables (items : item list) =
  let t = { structs = Hashtbl.create 16; enums = Hashtbl.create 16 } in
  List.iter (function IStruct s -> Hashtbl.replace t.structs s.st_name s | IEnum e -> Hashtbl.replace t.enums e.en_name e | _ -> ()) items;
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

let fn_item name sp gen bounds pub params ret tail =
  IFn
    { fn_name = name; fn_span = sp; fn_gen = gen; fn_params = params; fn_ret = Some ret; fn_body = { stmts = []; tail = Some tail; bspan = sp };
      fn_test = None; fn_bench = false; fn_virtual = false; fn_table = None; fn_pub = pub; fn_bounds = bounds; fn_foreign = None;
      fn_deprecated = None; fn_convert = None }

(* The functions the loaded program's `@derive`s ask for, in the order of
   the declarations and of the names in each. A `show` on a type that has
   its own `to_str`, and a `default` the type cannot have, write nothing:
   the checker reports both (E0106, E0132). *)
let written (items : item list) : item list =
  let t = tables (Prelude.items () @ items) in
  let fns = Hashtbl.create 64 in
  List.iter (function IFn d -> Hashtbl.replace fns d.fn_name () | _ -> ()) items;
  let self_ty n gen sp = { tdesc = TyName (n, List.map (fun g -> { tdesc = TyName (g, []); tspan = sp }) gen); tspan = sp } in
  let one n gen bounds pub (what, sp) value =
    let ex d = { edesc = d; espan = sp; ety = Types.TErr; einst = []; ecallee = None } in
    match what with
    | "show" when not (Hashtbl.mem fns (n ^ "::to_str")) ->
      let self = { prm_name = "self"; prm_span = sp; prm_ty = self_ty n gen sp; prm_default = None; prm_mut = false } in
      [ fn_item (n ^ "::to_str") sp gen bounds pub [ self ] { tdesc = TyName ("Str", []); tspan = sp } (ex (EStr [ SPExpr (ex (EVar "self")) ])) ]
    | "default" -> ( match value sp with Some e -> [ fn_item (default_name n) sp gen bounds pub [] (self_ty n gen sp) e ] | None -> [])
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
        List.concat_map (fun d -> one s.st_name s.st_gen s.st_bounds s.st_pub d value) (derived s.st_derive)
      | IEnum e ->
        let value sp =
          match first_variant e with
          | Ok v ->
            let ex d = { edesc = d; espan = sp; ety = Types.TErr; einst = []; ecallee = None } in
            Some (ex (EField (ex (EVar e.en_name), v, sp)))
          | Error _ -> None
        in
        List.concat_map (fun d -> one e.en_name e.en_gen e.en_bounds e.en_pub d value) (derived e.en_derive)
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

(* A function [written] makes, as source: a method by its name, the
   default as `default`, which is how a program reaches it. *)
let show_fn (d : fn_decl) =
  let name =
    match Interp_util.find_sub d.fn_name "::" 0 with
    | Some i -> String.sub d.fn_name (i + 2) (String.length d.fn_name - i - 2)
    | None -> "default"
  in
  let gen =
    if d.fn_gen = [] then ""
    else
      "["
      ^ String.concat ", "
          (List.map (fun g -> match List.assoc_opt g d.fn_bounds with Some bs -> g ^ ": " ^ String.concat " + " (List.map show_ty bs) | None -> g) d.fn_gen)
      ^ "]"
  in
  Printf.sprintf "%sfn %s%s(%s) -> %s {\n    %s\n}"
    (if d.fn_pub then "pub " else "")
    name gen
    (String.concat ", " (List.map (fun p -> p.prm_name ^ ": " ^ show_ty p.prm_ty) d.fn_params))
    (match d.fn_ret with Some t -> show_ty t | None -> "()")
    (match d.fn_body.tail with Some e -> show_expr e | None -> "")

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
