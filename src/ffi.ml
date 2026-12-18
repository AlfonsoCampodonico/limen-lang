(* Foreign functions: what crosses the boundary to C, shared by the checker
   and both backends.

   A `foreign "lib" { fn name(p: T, ...) -> R }` declaration names a C
   function in library [lib]. Each parameter and the result has one of these
   boundary types:

     Limen type      C type          notes
     Int (Int64)    int64_t
     Int8 .. Int32  int8_t .. int32_t
     UInt8 .. UInt64 uint8_t .. uint64_t
     Float          double
     Float32        float
     Bool           int             0 is false
     Str            const char *    the bytes, then a NUL; valid during the call only
     Bytes          const void *    likewise; pass the length yourself
     mut b: Bytes   void *          b's own bytes, which C may write (not past its length)
     Handle         void *          an opaque pointer, `Handle { addr }` in Limen
     Out[T]         T *             T is an integer, Float or Handle: an out-parameter
     mut p: T       T *             T is an integer, Float, Bool, Handle or a C struct: in and out
     a C struct     struct { ... }  declared in the block, passed and returned by value
     fn(A) -> R     function ptr    a callback: a top-level Limen function C calls
     Kept[fn(A)]    function ptr    a callback C keeps: a channel each call sends A on

   A Str result is copied from a NUL-terminated C string (NULL gives ""). A
   function's Limen type takes a Foreign capability first, then the parameters
   that are not Out; its value is the C result (unless it returns nothing)
   followed by the Out values, as a tuple when there is more than one.

   A `...` among the parameters makes the function variadic: the parameters
   before it are the C function's own, the ones after it the variadic
   arguments this declaration passes (C's default promotions apply: Int8 to
   Int32, UInt8, UInt16 and Bool go as int, UInt32 as unsigned int, Float
   and Float32 as double). *)
open Types

type cty =
  | Int
  | Fixed of bool * int (* Int8 to Int32 (signed) and UInt8 to UInt64: C's intN_t and uintN_t *)
  | Float
  | Float32 (* C's float *)
  | Bool
  | Str
  | Bytes
  | Handle
  | Unit
  | Struct of string * (string * cty) list (* a C struct by value: its Limen name and its fields *)
  | Fn of cty list * cty (* a callback: C calls a top-level Limen function through it *)
  | Kept of cty list
      (* a callback C may keep and call at any time, from any thread: each
         call sends its arguments on a channel, and returns nothing *)

(* [inout]: declared `mut p: T`, so C gets a `T *` to a copy of the
   caller's place, which it reads and may write. *)
type param = { name : string; cty : cty; out : bool; inout : bool }

(* [trusted]: from a standard library module trusted to call C (see
   Ast.foreign); no Foreign capability is passed or checked. [fixed]: for a
   variadic function, how many parameters come before the `...`.
   [blocking]: declared `blocking fn`: natively the call runs on a thread of
   the blocking-call pool while the calling task waits (cgen.ml, "blocking
   calls"). *)
type csig = { lib : string; sym : string; params : param list; ret : cty; trusted : bool; fixed : int option; blocking : bool }

(* The limits of a foreign declaration, set when the OCaml interpreter's
   call stubs had to pass every call (they are gone; the limits stay until
   a release lifts them on purpose): at most 8 integer-like and 8 Float values, each
   field of a struct counting as one; a struct has 1 to 8 fields. A variadic
   function has 1 to 6 integer-like parameters before the `...` and at most
   8 after it. A callback takes at most 8 integer-like and 8 Float
   parameters. *)
let max_ints = 8
let max_floats = 8
let max_fields = 8
let max_fixed = 6
let max_varargs = 8

let handle_ty = TNamed ("Handle", [])

let rec limen_ty = function
  | Int -> TInt
  | Fixed (s, n) -> TFixed (s, n)
  | Float -> TFloat
  | Float32 -> TFloat32
  | Bool -> TBool
  | Str -> TStr
  | Bytes -> TBytes
  | Handle -> handle_ty
  | Unit -> TUnit
  | Struct (n, _) -> TNamed (n, [])
  | Fn (ps, r) -> TFn (List.map limen_ty ps, limen_ty r)
  | Kept ps -> TChan (kept_elem ps)

(* What a kept callback's channel carries: its one parameter, a tuple of
   several, or `()` for none. *)
and kept_elem ps =
  match ps with
  | [] -> TUnit
  | [ p ] -> limen_ty p
  | ps -> TNamed (Ast.tuple_name (List.length ps), List.map limen_ty ps)

let c_name = function
  | Int -> "int64_t"
  | Fixed (s, n) -> Printf.sprintf "%sint%d_t" (if s then "" else "u") n
  | Float -> "double"
  | Float32 -> "float"
  | Bool -> "int"
  | Str -> "const char *"
  | Bytes -> "const void *"
  | Handle -> "void *"
  | Unit -> "void"
  | Struct _ | Fn _ | Kept _ -> invalid_arg "Ffi.c_name" (* named by the native backend *)

(* The integer-like and Float values a parameter list passes, a struct's
   fields each counting as one. *)
let counts (ps : param list) =
  List.fold_left
    (fun (i, f) p ->
      if p.out || p.inout then (i + 1, f)
      else
        match p.cty with
        | Float | Float32 -> (i, f + 1)
        | Struct (_, fs) -> List.fold_left (fun (i, f) (_, t) -> if t = Float || t = Float32 then (i, f + 1) else (i + 1, f)) (i, f) fs
        | _ -> (i + 1, f))
    (0, 0) ps

(* A struct's C layout: each field at its natural alignment (its size: 4
   bytes for Bool, 1 to 8 for a fixed-size integer, 8 for the rest), the
   size rounded up to the largest. *)
let field_size = function Fixed (_, n) -> n / 8 | Bool | Float32 -> 4 | _ -> 8

let layout (fs : (string * cty) list) =
  let off = ref 0 and align = ref 1 in
  let offs =
    List.map
      (fun (_, t) ->
        let a = field_size t in
        align := max !align a;
        off := (!off + a - 1) / a * a;
        let o = !off in
        off := !off + a;
        o)
      fs
  in
  (offs, (!off + !align - 1) / !align * !align)

(* The values a call produces, in order: the result, then the out-parameters. *)
let results s = (if s.ret = Unit then [] else [ s.ret ]) @ List.filter_map (fun p -> if p.out then Some p.cty else None) s.params

let result_ty s =
  match results s with
  | [] -> TUnit
  | [ t ] -> limen_ty t
  | ts -> TNamed (Ast.tuple_name (List.length ts), List.map limen_ty ts)

let visible_params s =
  let ps = List.filter_map (fun p -> if p.out then None else Some (limen_ty p.cty)) s.params in
  if s.trusted then ps else TCap Foreign :: ps

(* A library name is a plain word: linked as -l<name>, loaded as lib<name>.so
   or lib<name>.dylib. "c" is the C library itself. *)
let lib_ok l =
  l <> ""
  && l.[0] <> '-'
  && String.for_all (fun c -> (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c = '_' || c = '.' || c = '+' || c = '-') l

let ident_ok s =
  s <> ""
  && (not (s.[0] >= '0' && s.[0] <= '9'))
  && String.for_all (fun c -> (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c = '_') s

let boundary_types =
  "Int, Int8 to Int32, UInt8 to UInt64, Float, Float32, Bool, Str, Bytes, Handle, a struct declared in a foreign block, a callback `fn(...) -> T`, a kept callback `Kept[fn(...)]`, or Out[T] of an integer, Float or Handle for a parameter"

(* An integer type's name: Int (Int64) or a fixed-size one. *)
let int_cty n = match n with "Int" | "Int64" -> Some Int | _ -> ( match fixed_of_name n with Some (TFixed (s, b)) -> Some (Fixed (s, b)) | _ -> None)

let field_cty (te : Ast.ty_expr) =
  match te.tdesc with
  | TyName (n, []) when int_cty n <> None -> int_cty n
  | TyName ("Float", []) -> Some Float
  | TyName ("Float32", []) -> Some Float32
  | TyName ("Bool", []) -> Some Bool
  | TyName ("Handle", []) -> Some Handle
  | _ -> None

(* The fields of a struct declared in a foreign block, or the errors in it. *)
let struct_fields (s : Ast.struct_decl) : ((string * cty) list, (Span.t * string) list) result =
  let tys = match s.st_foreign with Some (_, ts) -> ts | None -> invalid_arg "Ffi.struct_fields" in
  let errs = ref [] in
  let fs =
    List.filter_map
      (fun ((f, _, _), te) ->
        match field_cty te with
        | Some t -> Some (f, t)
        | None ->
          errs := (te.Ast.tspan, "a field of a C struct is an integer, Float, Float32, Bool or Handle") :: !errs;
          None)
      (List.combine s.st_fields tys)
  in
  if s.st_fields = [] then errs := (s.st_span, "a C struct needs at least one field") :: !errs;
  if List.length s.st_fields > max_fields then
    errs := (s.st_span, Printf.sprintf "a C struct has at most %d fields" max_fields) :: !errs;
  match !errs with [] -> Ok fs | es -> Error (List.rev es)

(* The runtime's helpers for trusted standard library modules, with the
   signature each must be declared with.
   - limen_copy(p, n): n bytes of C memory at p, as Bytes.
   - limen_handle_new(p) -> id: put a C pointer in the runtime's handle table
     under a fresh random id, so Limen values hold an id that cannot be forged
     into a pointer. limen_handle_acquire(id) gives the pointer back (NULL if
     the id is unknown or closed) and counts a use in progress;
     limen_handle_release(id) ends that use. limen_handle_close(id) closes the
     id; the pointer comes back (to free) from whichever of close and the
     last release happens last, and NULL from the others.
   - limen_sql_run(db, text, params, mode): run SQL on an SQLite connection
     as one blocking call (runtime/limen_sql.h, which describes the encoded
     parameters, the modes and the result). It calls the SQLite functions
     [sql_syms], which the module using it must declare.
   - limen_sql_open(root, name, flags): open the database `name` under the
     Fs root `root` (runtime/limen_sql.h); it calls [sql_syms] too.
   - limen_bytes_int(b, at), limen_bytes_float(b, at): the int64 or double
     at byte [at] of [b], in the machine's byte order; limen_float_bits(x):
     the bits of a Float, as an Int, and limen_float_from_bits(n) the Float
     of those bits.
   - limen_runtime_stats(): the runtime's own numbers (tasks, allocations,
     threads, memory, CPU time, descriptors, start time) as int64s, for the
     metrics module's `runtime` (w_runtime_stats in runtime/limen_rt.c).
   - limen_crypto(op, a, b, c, d): the crypto module's operations on
     OpenSSL (vcrypto in runtime/limen_tls.h), the result after a status
     byte. A program that calls it links OpenSSL, as a TLS program does.
   - limen_eprint(s): write s and a newline to stderr, as Stderr.print does,
     for what a trusted module reports but cannot return (http's line for a
     handler that panicked). Stderr is always granted, so this gives a
     module no authority a program lacks. *)
let runtime_fns =
  [ ("limen_copy", ([ Handle; Int ], Bytes)); ("limen_handle_new", ([ Handle ], Int)); ("limen_handle_acquire", ([ Int ], Handle));
    ("limen_handle_release", ([ Int ], Handle)); ("limen_handle_close", ([ Int ], Handle));
    ("limen_sql_run", ([ Handle; Str; Bytes; Int ], Bytes));
    ("limen_sql_open", ([ Str; Str; Int ], Bytes)); ("limen_bytes_int", ([ Bytes; Int ], Int));
    ("limen_bytes_float", ([ Bytes; Int ], Float)); ("limen_float_bits", ([ Float ], Int));
    ("limen_float_from_bits", ([ Int ], Float)); ("limen_runtime_stats", ([], Bytes));
    ("limen_crypto", ([ Int; Bytes; Bytes; Bytes; Bytes ], Bytes)); ("limen_eprint", ([ Str ], Unit)) ]

(* The SQLite functions limen_sql_run and limen_sql_open call, in the order of their table
   (the W_SQL_* enum in runtime/limen_sql.h). *)
let sql_syms =
  [ "sqlite3_prepare_v2"; "sqlite3_step"; "sqlite3_finalize"; "sqlite3_bind_parameter_count"; "sqlite3_bind_null";
    "sqlite3_bind_int64"; "sqlite3_bind_double"; "sqlite3_bind_text"; "sqlite3_bind_blob"; "sqlite3_column_count";
    "sqlite3_column_name"; "sqlite3_column_type"; "sqlite3_column_int64"; "sqlite3_column_double"; "sqlite3_column_text";
    "sqlite3_column_blob"; "sqlite3_column_bytes"; "sqlite3_errmsg"; "sqlite3_changes64"; "sqlite3_progress_handler"; "sqlite3_busy_handler";
    "sqlite3_open_v2"; "sqlite3_vfs_find"; "sqlite3_vfs_register" ]

(* The C signature of a foreign declaration, or the errors in it. [structs]
   finds a struct declaration by its (qualified) name. *)
let of_decl ?(structs : string -> Ast.struct_decl option = fun _ -> None) (d : Ast.fn_decl) : (csig, (Span.t * string) list) result =
  let lib, sym, trusted, variadic, blocking =
    match d.fn_foreign with Some fo -> (fo.flib, fo.fsym, fo.ftrusted, fo.fvariadic, fo.fblocking) | None -> invalid_arg "Ffi.of_decl"
  in
  let errs = ref [] in
  let err sp m = errs := (sp, m) :: !errs in
  let base (te : Ast.ty_expr) =
    match te.tdesc with
    | TyName (n, []) when int_cty n <> None -> int_cty n
    | TyName ("Float", []) -> Some Float
    | TyName ("Float32", []) -> Some Float32
    | TyName ("Bool", []) -> Some Bool
    | TyName ("Str", []) -> Some Str
    | TyName ("Bytes", []) -> Some Bytes
    | TyName ("Handle", []) -> Some Handle
    | TyName (n, []) -> (
      match structs n with
      | Some ({ st_foreign = Some _; _ } as s) ->
        (* a bad field is reported at the struct *)
        Some (Struct (n, match struct_fields s with Ok fs -> fs | Error _ -> [ ("0", Int) ]))
      | Some _ ->
        err te.tspan
          (Printf.sprintf "`%s` is not a C struct: a struct passed to C is declared in the foreign block, as in `struct %s { x: Int }`"
             (Option.value ~default:n (List.nth_opt (List.rev (String.split_on_char '.' n)) 0))
             (Option.value ~default:n (List.nth_opt (List.rev (String.split_on_char '.' n)) 0)));
        Some Int
      | None -> None)
    | _ -> None
  in
  (* a callback's parameter or result *)
  let callback (te : Ast.ty_expr) =
    match te.tdesc with
    | TyFn (ps, r) ->
      let ps =
        List.map
          (fun (p : Ast.ty_expr) ->
            match (p.tdesc, base p) with
            | TyMut _, _ ->
              err p.tspan "a callback to C cannot take a `mut` parameter: C would have to pass a pointer into memory it owns";
              Int
            | _, Some ((Int | Fixed _ | Float | Float32 | Bool | Str | Handle) as t) -> t
            | _ ->
              err p.tspan "a callback's parameter is an integer, Float, Bool, Str or Handle";
              Int)
          ps
      in
      let r =
        match r.tdesc with
        | TyUnit -> Unit
        | _ -> (
          match base r with
          | Some ((Int | Fixed _ | Float | Float32 | Bool | Handle) as t) -> t
          | Some Str -> err r.tspan "a callback cannot return Str: C would not know who frees it"; Unit
          | _ -> err r.tspan "a callback returns an integer, Float, Bool, Handle or nothing"; Unit)
      in
      let fl = List.length (List.filter (fun t -> t = Float || t = Float32) ps) in
      if List.length ps - fl > max_ints || fl > max_floats then
        err te.tspan (Printf.sprintf "a callback takes at most %d integer-like and %d Float parameters" max_ints max_floats);
      Some (Fn (ps, r))
    | _ -> None
  in
  let params =
    List.map
      (fun (p : Ast.param) ->
        let te = p.prm_ty in
        match te.tdesc with
        | _ when p.prm_mut -> (
          match base te with
          | Some ((Int | Fixed _ | Float | Float32 | Bool | Handle | Struct _ | Bytes) as t) -> { name = p.prm_name; cty = t; out = false; inout = true }
          | _ ->
            err te.tspan "a `mut` parameter of a foreign function is an integer, Float, Bool, Handle, Bytes or a C struct";
            { name = p.prm_name; cty = Int; out = false; inout = true })
        | TyName ("Out", [ inner ]) -> (
          match base inner with
          | Some ((Int | Fixed _ | Float | Float32 | Handle) as t) -> { name = p.prm_name; cty = t; out = true; inout = false }
          | _ ->
            err inner.tspan "an `Out` parameter holds an integer, Float or Handle";
            { name = p.prm_name; cty = Int; out = true; inout = false })
        | TyFn _ -> { name = p.prm_name; cty = Option.get (callback te); out = false; inout = false }
        | TyName ("Kept", [ ({ tdesc = TyFn (_, r); _ } as inner) ]) -> (
          match callback inner with
          | Some (Fn (ps, Unit)) -> { name = p.prm_name; cty = Kept ps; out = false; inout = false }
          | _ ->
            err r.tspan "a kept callback returns nothing: C gets no answer from a channel";
            { name = p.prm_name; cty = Kept []; out = false; inout = false })
        | TyName ("Kept", _) ->
          err te.tspan "`Kept` holds the callback's C type, as in `Kept[fn(Handle, Int32)]`";
          { name = p.prm_name; cty = Kept []; out = false; inout = false }
        | _ -> (
          match base te with
          | Some t -> { name = p.prm_name; cty = t; out = false; inout = false }
          | None ->
            err te.tspan ("this type cannot cross to C; use " ^ boundary_types);
            { name = p.prm_name; cty = Int; out = false; inout = false }))
      d.fn_params
  in
  (* "limen" is the runtime's own library of helpers for trusted standard
     library modules (see runtime_fns) *)
  let runtime_lib = lib = "limen" in
  if runtime_lib then begin
    if not trusted then err d.fn_span "library `limen` is the runtime's own, for the standard library; use `foreign.copy(p, n)` instead";
    if not (List.mem_assoc sym runtime_fns) then
      err d.fn_span (Printf.sprintf "library `limen` has no function `%s`; it has %s" sym (String.concat ", " (List.map fst runtime_fns)))
  end;
  let ret =
    match d.fn_ret with
    | None -> Unit
    | Some { tdesc = TyUnit; _ } -> Unit
    | Some te -> (
      match base te with
      | Some Bytes when runtime_lib -> Bytes
      | Some Bytes ->
        err te.tspan "a foreign function cannot return Bytes: C gives no length; return a Handle and copy with `foreign.copy(p, n)`";
        Unit
      | Some (Struct _) when variadic <> None -> err te.tspan "a variadic function cannot return a struct"; Unit
      | Some t -> t
      | None ->
        (match te.tdesc with
         | TyFn _ -> err te.tspan "a foreign function cannot return a function"
         | _ -> err te.tspan "a foreign function returns an integer, Float, Bool, Str, Handle, a C struct or nothing");
        Unit)
  in
  if not (lib_ok lib) then err d.fn_span (Printf.sprintf "`%s` is not a library name: use letters, digits, `_`, `.`, `+` and `-`" lib);
  if not (ident_ok sym) then err d.fn_span (Printf.sprintf "`%s` is not a C function name" sym);
  (match variadic with
   | None ->
     let ints, floats = counts params in
     if ints > max_ints || floats > max_floats then
       err d.fn_span
         (Printf.sprintf
            "a foreign function takes at most %d integer-like and %d Float values (an Out counts as integer-like, and each field of a struct as one)"
            max_ints max_floats)
   | Some k ->
     let fixed = List.filteri (fun i _ -> i < k) params and rest = List.filteri (fun i _ -> i >= k) params in
     let spans = Array.of_list (List.map (fun (p : Ast.param) -> p.prm_ty.tspan) d.fn_params) in
     if k = 0 then err d.fn_span "a variadic function needs a parameter before `...`, as in C";
     if k > max_fixed then err d.fn_span (Printf.sprintf "a variadic function takes at most %d parameters before `...`" max_fixed);
     List.iteri
       (fun i p ->
         match p.cty with
         | (Float | Float32 | Struct _) when not p.out ->
           err spans.(i) "a parameter before `...` is integer-like: not a Float or a struct"
         | _ -> ())
       fixed;
     if List.length rest > max_varargs then err d.fn_span (Printf.sprintf "a variadic function passes at most %d arguments after `...`" max_varargs);
     List.iteri
       (fun i p ->
         match p.cty with
         | (Struct _ | Fn _ | Kept _) when not p.out -> err spans.(k + i) "an argument after `...` is an integer, Float, Bool, Str, Bytes or Handle"
         | _ when p.out -> err spans.(k + i) "an `Out` parameter goes before `...`"
         | _ when p.inout -> err spans.(k + i) "a `mut` parameter goes before `...`"
         | _ -> ())
       rest);
  (match List.assoc_opt sym runtime_fns with
   | Some (ps, r) when runtime_lib && (List.map (fun p -> if p.out then Unit else p.cty) params <> ps || ret <> r) ->
     err d.fn_span (Printf.sprintf "`%s` is declared with the wrong types for the runtime's helper" sym)
   | _ -> ());
  (* a blocking call runs on another thread, where C cannot call back into the task *)
  if blocking && runtime_lib then err d.fn_span "library `limen` is the runtime's own: its helpers are never `blocking`";
  if blocking && List.exists (fun p -> match p.cty with Fn _ -> true | _ -> false) params then
    err d.fn_span "a `blocking` function cannot take a callback: C may call one only during the call, on the calling task's own thread";
  match !errs with [] -> Ok { lib; sym; params; ret; trusted; fixed = variadic; blocking } | es -> Error (List.rev es)

(* Libraries a program's foreign declarations name, each once, in order. *)
let libs (items : Ast.item list) =
  List.fold_left
    (fun acc it -> match it with Ast.IFn { fn_foreign = Some { flib = l; _ }; _ } when l <> "limen" && not (List.mem l acc) -> acc @ [ l ] | _ -> acc)
    [] items

let denied_msg lib = Printf.sprintf "foreign: library `%s` is not granted (grant it with --grant foreign=%s)" lib lib
