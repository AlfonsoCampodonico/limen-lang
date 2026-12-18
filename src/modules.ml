(* Modules: `use NAME` loads NAME.lmn (next to the importing file, then at
   the package's root, then a limen.toml dependency, then the standard
   library), `use util/strings` loads util/strings.lmn from the package's
   root and nothing else, `use PATH as NAME` gives it the file's own name,
   and loading merges everything into
   one flat program. Every item of module M is renamed `M.item`; the main file
   keeps its names. References are rewritten scope-aware, so the checker and
   both backends see a single program with qualified names.

   A standard library module's `use NAME` always means the standard library's
   NAME, whatever the program has. So a program can hold its own module NAME
   (a file or a dependency) and the standard library's at once: the program's
   is `NAME`, and the standard library's is then named `std/NAME`, in its
   items' qualified names, in messages and in `limen caps`.

   A module is one file, and belongs to the package it was found in, so two
   packages can each have a private module `util`. Each file's `use util`
   means the one it finds. When modules of one name meet, the program's own
   keeps the name, then the package of that name; a package's other modules
   are then named `PKG/NAME` ([display_names]).

   Inside module M, an unqualified name that is one of M's items means that
   item. `m.f(...)`, `m.f`, `m.Type`, `m.Type { ... }`, `m.Variant(...)` and the
   pattern `m.Variant(...)` refer to module m, which the file must `use`. Only
   `pub` items can be used from another module. *)
open Ast

type modinfo = {
  mname : string; (* "" for the main file *)
  mfile : string;
  mitems : item list;
  muses : use_decl list;
  mroot : string; (* the package's root: the directory of the main file, or of a package's own module; "" for the standard library *)
  mdir : string; (* its directory under mroot: "" or "util" *)
  mpkg : string option; (* the limen.toml dependency it belongs to *)
  mmain : bool; (* the module a dependency is named after *)
}

(* module name -> dependency, for the last program loaded *)
let module_pkg : (string * string) list ref = ref []

(* the standard library modules in the last program loaded: the name the
   program gives each (`std/NAME` when the program has a module NAME of its
   own) and its name in the standard library *)
let std_loaded : (string * string) list ref = ref []

(* every package of the last program loaded, the program's own lines first *)
let packages : Package.dep list ref = ref []

let is_std (m : modinfo) = String.starts_with ~prefix:"<std>" m.mfile

(* A standard library module's name in the standard library: its file's. *)
let std_name (m : modinfo) = Filename.remove_extension (Filename.basename m.mfile)

let std_modules : (string * string) list ref = ref Std_text.modules (* name -> source *)

(* A method is a function whose first parameter is `self`; it is named
   `Type::name` and called as `value.name(...)`, never by its bare name. *)
let is_method = function
  | IFn { fn_test = None; fn_params = { prm_name = "self"; _ } :: _; _ } -> true
  | _ -> false

let item_name = function IFn d -> d.fn_name | IStruct s -> s.st_name | IEnum e -> e.en_name | IIface i -> i.if_name | IType a -> a.ty_name
let item_span = function IFn d -> d.fn_span | IStruct s -> s.st_span | IEnum e -> e.en_span | IIface i -> i.if_span | IType a -> a.ty_span
let item_pub = function IFn d -> d.fn_pub | IStruct s -> s.st_pub | IEnum e -> e.en_pub | IIface i -> i.if_pub | IType a -> a.ty_pub

(* A module's items by bare name, methods left out. *)
let own_items (items : item list) =
  let own = Hashtbl.create 16 in
  List.iter
    (fun i ->
      if not (is_method i) then begin
        Hashtbl.replace own (item_name i) i;
        (* the functions a contract is checked by, written in loading *)
        match i with
        | IFn { fn_contracts = _ :: _; fn_name; _ } ->
          List.iter (fun h -> Hashtbl.replace own (fn_name ^ "$" ^ h) i) [ "requires"; "ensures"; "body"; "post" ]
        | IIface { if_contracts; if_name; if_span; if_pub; _ } ->
          (* and those of an interface method's contracts (expand_table),
             functions that do not exist yet: each stands for itself *)
          let fn name =
            IFn
              { fn_name = name; fn_span = if_span; fn_gen = []; fn_params = []; fn_ret = None; fn_body = { stmts = []; tail = None; bspan = if_span };
                fn_test = None; fn_bench = false; fn_virtual = false; fn_table = None; fn_forall = []; fn_contracts = []; fn_pub = if_pub; fn_bounds = [];
                fn_foreign = None; fn_deprecated = None; fn_convert = None }
          in
          List.iter
            (fun (m, _) ->
              let via = if_name ^ "$" ^ m ^ "$via" in
              Hashtbl.replace own via (fn via);
              List.iter (fun h -> Hashtbl.replace own (via ^ "$" ^ h) (fn (via ^ "$" ^ h))) [ "requires"; "ensures"; "body"; "post" ])
            if_contracts
        | _ -> ()
      end)
    items;
  own

let errors : Diag.t list ref = ref []
let err ?(notes = []) code sp msg = errors := Diag.make ~notes code sp msg :: !errors

(* Warnings found while loading (W0003 for an alias, which loading
   expands), returned beside the items: they never stop a program. *)
let load_warnings : Diag.t list ref = ref []

(* ---------- loading ---------- *)

(* Text to use instead of a file on disk, by path: the editor's unsaved
   buffers, or a rename being tried out. *)
let overlay : (string * string) list ref = ref []

let read_file path =
  match List.assoc_opt path !overlay with
  | Some t -> Some t
  | None -> try Some (In_channel.with_open_bin path In_channel.input_all) with Sys_error _ -> None

(* deps: name -> directory holding NAME.lmn (from limen.toml) *)
(* Returns the path, the text, and whether it came from a dependency. *)
let same_file a b = try Unix.realpath a = Unix.realpath b with Unix.Unix_error _ -> false

type found = {
  at : string;
  rel : string; (* a file of the package: its path from the root, without .lmn (`util/strings`) *)
  text : string option; (* None: it cannot be read *)
  dep : bool; (* from a package, as its main module *)
  undeclared : bool; (* the package that uses it does not list it, the program does *)
}

(* [pkg] is the package the file belongs to, None the program itself. A
   package uses the ones its own limen.toml lists, then the standard
   library. One it does not list but the program does is still found, so
   that the loader can refuse it with E0401 saying which line is missing. *)
let find_module ~(deps : Package.dep list) ~pkg ~from ?(root = "") ?(rel = "") dir name =
  let file d = Filename.concat d (name ^ ".lmn") in
  (* a file never imports itself: `use http` in http.lmn means another http *)
  let usable p = (Sys.file_exists p || List.mem_assoc p !overlay) && not (same_file p from) in
  let local p rel = Some { at = p; rel; text = read_file p; dep = false; undeclared = false } in
  (* `use util/strings`: from the package's root, and nowhere else *)
  if String.contains name '/' then
    let base = if root = "" then dir else root in
    if base <> "" && usable (file base) then local (file base) name else None
  else if dir <> "" && usable (file dir) then local (file dir) (if rel = "" then name else rel ^ "/" ^ name)
  (* a file in a subdirectory finds the package's root modules too *)
  else if root <> "" && dir <> "" && root <> dir && usable (file root) then local (file root) name
  else
    let named n = List.find_opt (fun (d : Package.dep) -> d.dname = n) deps in
    let listed = match named name with Some d when d.listed -> Some d | _ -> None in
    let mine =
      match Option.map named pkg with
      | None -> listed
      | Some p -> if (match p with Some p -> List.mem name p.needs | None -> false) then named name else None
    in
    let from_dep undeclared (d : Package.dep) =
      let p = Filename.concat d.dir (name ^ ".lmn") in
      Some { at = p; rel = name; text = read_file p; dep = true; undeclared }
    in
    match (mine, List.assoc_opt name !std_modules) with
    | Some d, _ -> from_dep false d
    | None, Some src -> Some { at = "<std>/" ^ name ^ ".lmn"; rel = name; text = Some src; dep = false; undeclared = false }
    | None, None -> Option.bind listed (from_dep true)

(* What to say about [name], which no file or package the program [pkg] may
   use has: another package may bring it. *)
let brought ~(deps : Package.dep list) name =
  match List.find_opt (fun (d : Package.dep) -> d.dname = name && not d.listed) deps with
  | None -> []
  | Some d ->
    let line =
      match d.source with
      | Package.Path -> Printf.sprintf "%s = { path = \"%s\" }" name d.dir
      | Git (url, Tag t) -> Printf.sprintf "%s = { git = \"%s\", tag = \"%s\" }" name url t
      | Git (url, Commit c) -> Printf.sprintf "%s = { git = \"%s\", commit = \"%s\" }" name url c
    in
    [ Printf.sprintf "%s brings a package `%s`, which only a file whose own limen.toml lists it can use; add to [dependencies]: %s"
        (String.concat " and " (List.map (fun b -> "`" ^ b ^ "`") d.by)) name line ]

(* Files parsed before, by path: the text each was parsed from and the
   parse, marshalled, so each use gets its own copy (the checker changes
   the tree it checks). The language server keeps one across checks, so a
   change parses again only the files whose text changed. *)
type parse_cache = (string, string * string) Hashtbl.t

let parse_cache () : parse_cache = Hashtbl.create 64
let cache : parse_cache option ref = ref None

(* files actually parsed, for the tests *)
let parse_count = ref 0

let parse path src =
  Source.add path src;
  let fresh () = incr parse_count; Parser.parse_file path src in
  match !cache with
  | None -> fresh ()
  | Some c -> (
    match Hashtbl.find_opt c path with
    | Some (t, m) when String.equal t src -> (Marshal.from_string m 0 : Ast.file)
    | _ ->
      let f = fresh () in
      Hashtbl.replace c path (src, Marshal.to_string f []);
      f)

(* ---------- renaming ---------- *)

(* The `mut` parameters [muts] that [e] reads, in the order it first reads them. *)
let old_reads muts (e : expr) =
  let names = ref [] in
  Derive.iter_expr (fun (y : expr) -> match y.edesc with EVar n when List.mem n muts && not (List.mem n !names) -> names := !names @ [ n ] | _ -> ()) e;
  !names


type env = {
  self : modinfo;
  mods : (string, modinfo) Hashtbl.t;
  own : (string, item) Hashtbl.t; (* this module's items by bare name *)
  gens : string list; (* type parameters in scope *)
  fresh : bool; (* give every expression a new node, even one renaming leaves alone *)
  olds : string list;
      (* in a contract's `f$ensures`, the `mut` parameters whose values on
         entry it is given, as `old$m`: `old(e)` is read as
         `{ let m = old$m; e }` for those `e` reads (Modules.contracts) *)
}

(* Renaming keeps the parts of the tree it leaves alone, so a large program
   is not copied whole: [map_same f l] is [List.map f l], or [l] itself when
   [f] returned every element unchanged (and likewise [opt_same] for an
   option). Both call [f] in the order List.map and Option.map do. *)
let rec map_same f l =
  match l with
  | [] -> l
  | x :: rest ->
    let y = f x in
    let rest' = map_same f rest in
    if y == x && rest' == rest then l else y :: rest'

let opt_same f o = match o with None -> o | Some x -> let y = f x in if y == x then o else Some y

(* Built-in types a file can add methods to. *)
let builtin_method_types = [ "Int"; "Float"; "Bool"; "Str"; "Bytes"; "List"; "Map"; "Option"; "Result"; "IoError" ]

let qual (m : modinfo) n = if m.mname = "" then n else m.mname ^ "." ^ n

let module_of env a sp =
  if List.exists (fun u -> use_name u = a) env.self.muses then Hashtbl.find_opt env.mods a
  else begin
    ignore sp;
    None
  end

let is_module env locals a = (not (List.mem a locals)) && List.exists (fun u -> use_name u = a) env.self.muses

(* Look up item [n] of module [m] from another module, checking it is pub. *)
let member _env (m : modinfo) n sp =
  match List.find_opt (fun i -> item_name i = n && not (is_method i)) m.mitems with
  | Some i ->
    if not (item_pub i) then err "E0402" sp (Printf.sprintf "`%s` is private to module `%s`" n m.mname)
        ~notes:[ Printf.sprintf "mark it `pub fn`, `pub struct` or `pub enum` in %s to export it" m.mfile ];
    Some i
  | None -> None

(* A pub enum of [m] that has variant [v]. *)
let variant_enum (m : modinfo) v =
  List.find_map
    (function IEnum e when List.exists (fun (n, _, _) -> n = v) e.en_variants -> Some e | _ -> None)
    m.mitems

let no_member (m : modinfo) n sp =
  let names = List.filter_map (fun i -> if item_pub i && not (is_method i) then Some (item_name i) else None) m.mitems in
  err "E0403" sp (Printf.sprintf "module `%s` has no `%s`" m.mname n)
    ~notes:(if names = [] then [] else [ "it exports: " ^ String.concat ", " (List.sort compare names) ])

(* aliases already reported as referring to themselves, so each is reported once *)
let cyclic : (string, unit) Hashtbl.t = Hashtbl.create 4

(* Where each alias is written, by its qualified name, from the last load:
   expanding it removes the name from the program, so find-references and
   rename read its uses from here. *)
let alias_uses : (string * Span.t) list ref = ref []

(* A type with module names resolved and aliases expanded. [seen]: the
   aliases being expanded around this one, to catch `type A = List[A]`. *)
let rec ty ?(seen = []) env (t : ty_expr) : ty_expr =
  match t.tdesc with
  | TyName (n0, args0) -> (
    let n = n0 in
    let args = map_same (ty ~seen env) args0 in
    let named n = if n == n0 && args == args0 then t else { t with tdesc = TyName (n, args) } in
    match String.index_opt n '.' with
    | Some i -> (
      let a = String.sub n 0 i and b = String.sub n (i + 1) (String.length n - i - 1) in
      match module_of env a t.tspan with
      | Some m -> (
        match member env m b t.tspan with
        | Some (IType { ty_where = Some _; _ }) -> named (qual m b)
        | Some (IType al) -> expand ~seen env m al args t
        | Some (IStruct _ | IEnum _ | IIface _) -> named (qual m b)
        | _ -> no_member m b t.tspan; named n)
      | None -> err "E0401" t.tspan (Printf.sprintf "unknown module `%s`; add `use %s` at the top of the file" a a); named n)
    | None -> (
      if List.mem n env.gens then named n
      else
        match Hashtbl.find_opt env.own n with
        | Some (IType { ty_where = Some _; _ }) -> named (qual env.self n)
        | Some (IType al) -> expand ~seen env env.self al args t
        | Some (IStruct _ | IEnum _ | IIface _) -> named (qual env.self n)
        | _ -> named n))
  | TyFn (ps, r) ->
    let r' = ty ~seen env r in
    let ps' = map_same (ty ~seen env) ps in
    if r' == r && ps' == ps then t else { t with tdesc = TyFn (ps', r') }
  | TyMut x ->
    let x' = ty ~seen env x in
    if x' == x then t else { t with tdesc = TyMut x' }
  | TyUnit | TyInt _ -> t

(* alias [al] of module [m], used at [t] with [args] (already resolved): its
   body, resolved in [m], with the arguments put in for its parameters *)
and expand ~seen env (m : modinfo) (al : alias_decl) args (t : ty_expr) : ty_expr =
  let key = qual m al.ty_name in
  alias_uses := (key, t.tspan) :: !alias_uses;
  (* W0003: an alias is expanded here, so the checker never sees its uses *)
  (match al.ty_deprecated with
   | Some (msg, asp) when asp.file <> t.tspan.file && not (List.exists (fun (d : Diag.t) -> d.span = t.tspan) !load_warnings) ->
     load_warnings := Diag.make ~severity:Diag.Warning "W0003" t.tspan (Printf.sprintf "`%s` is deprecated: %s" al.ty_name msg) :: !load_warnings
   | _ -> ());
  let bad = { t with tdesc = TyName (key, []) } in
  if List.mem key seen then begin
    if not (Hashtbl.mem cyclic key) then begin
      Hashtbl.replace cyclic key ();
      err "E0116" al.ty_span (Printf.sprintf "type alias `%s` refers to itself" al.ty_name)
        ~notes:[ "an alias is only another name; for a type that contains itself, declare a struct or enum" ]
    end;
    bad
  end
  else if List.length args <> List.length al.ty_gen then begin
    let k = List.length al.ty_gen in
    err "E0109" t.tspan
      (Printf.sprintf "`%s` takes %d type argument%s, found %d" al.ty_name k (if k = 1 then "" else "s") (List.length args));
    bad
  end
  else
    let aenv = { env with self = m; own = (if m == env.self then env.own else own_items m.mitems); gens = al.ty_gen } in
    let body = ty ~seen:(key :: seen) aenv al.ty_body in
    let pairs = List.combine al.ty_gen args in
    let rec subst (x : ty_expr) =
      match x.tdesc with
      | TyName (g, []) when List.mem_assoc g pairs -> List.assoc g pairs
      | TyName (n, xs) -> { x with tdesc = TyName (n, List.map subst xs) }
      | TyFn (ps, r) -> { x with tdesc = TyFn (List.map subst ps, subst r) }
      | TyMut t -> { x with tdesc = TyMut (subst t) }
      | TyUnit | TyInt _ -> x
    in
    (* errors about the expanded type point where the alias is used *)
    { (subst body) with tspan = t.tspan }

let mk d sp = { edesc = d; espan = sp; ety = Types.TErr; einst = []; ecallee = None }

(* ---------- embed ---------- *)

(* `embed("page.html")` and `embed_bytes("logo.png")` are read by the compiler
   and become a literal, so a program that serves its own files needs no `Fs`.
   The path is relative to the file that names it and must stay inside that
   file's package (the directory of its limen.toml, or of the main file when
   there is none; a dependency's own directory): otherwise a dependency could
   bake `../../.ssh/id_rsa` into the binary, a read no grant allows. The
   program's own limen.toml (never a dependency's) can add directories its
   files may embed from too, its embed roots: `[embed] roots = ["../assets"]`. *)

(* the main package's root, its embed roots (as written, and the path), and
   the dependencies' directories, for this load *)
let main_root = ref ""
let embed_roots : (string * string) list ref = ref []
let dep_dirs : (string * string) list ref = ref []

(* embedded files for this load: (module, path as written, size) *)
let embedded : (string * string * int) list ref = ref []

(* What each embedded file held, as a digest, by the module and path that
   read it: with the sources the loader read (Source.table) it is all a
   build's C is made from (Native.program_key). *)
let embed_digests : string list ref = ref []

let note_embed m path text = embed_digests := (m ^ "\000" ^ path ^ "\000" ^ Digest.to_hex (Digest.string text)) :: !embed_digests

(* The directories a module's embedded files may come from: its
   dependency's, or the main package's and then its embed roots. *)
let embed_dirs (m : modinfo) =
  if String.starts_with ~prefix:"<std>" m.mfile then None
  else
    match m.mpkg with
    | Some dep -> Option.map (fun d -> [ d ]) (List.assoc_opt dep !dep_dirs)
    | None -> Some (!main_root :: List.map snd !embed_roots)

let inside_of root r = String.starts_with ~prefix:(if root = "/" then root else root ^ "/") r || r = root

(* The real path of the first of [roots] that holds the real path [real]
   (the first root must exist), or the message saying [path] is outside
   them all. *)
let pick_root roots real path =
  let reals = List.filter_map (fun r -> try Some (Unix.realpath r) with Unix.Unix_error _ -> None) (List.tl roots) in
  let first = Unix.realpath (List.hd roots) in
  match List.find_opt (fun r -> inside_of r real) (first :: reals) with
  | Some r -> Ok r
  | None ->
    if reals = [] then
      Error (Printf.sprintf "`%s` is outside this package (%s); a program can embed only its own package's files" path first)
    else
      Error
        (Printf.sprintf "`%s` is outside this package (%s) and its embed roots (%s); a program can embed only its own package's files and those under the roots its limen.toml declares"
           path first (String.concat ", " reals))

(* The message for a path outside every root. *)
let outside_msg roots path = match pick_root roots "" path with Error m -> m | Ok _ -> ""

let embed_file (m : modinfo) name path sp : expr_desc option =
  let fail msg = err "E0405" sp msg; None in
  match embed_dirs m with
  | None -> fail (Printf.sprintf "the standard library cannot use `%s`" name)
  | Some roots ->
    if path = "" || not (Filename.is_relative path) then
      fail (Printf.sprintf "`%s` takes a path relative to this file, not `%s`" name path)
    else (
      let full = Filename.concat (Filename.dirname m.mfile) path in
      match (Unix.realpath full, Unix.realpath (List.hd roots)) with
      | exception Unix.Unix_error _ -> fail (Printf.sprintf "cannot find `%s` (looked for %s)" path full)
      | real, _ ->
        match pick_root roots real path with
        | Error msg -> fail msg
        (* a single file is never a root itself *)
        | Ok r when r = real -> fail (outside_msg roots path)
        | Ok _ ->
        if Sys.is_directory real then fail (Printf.sprintf "`%s` is a directory, not a file" path)
        else
          match In_channel.with_open_bin real In_channel.input_all with
          | exception Sys_error e -> fail (Printf.sprintf "cannot read `%s`: %s" path e)
          | text ->
            if name = "embed" && not (String.is_valid_utf_8 text) then
              fail (Printf.sprintf "`%s` is not UTF-8 text; use `embed_bytes(\"%s\")` for a Bytes value" path path)
            else (
              embedded := (m.mname, path, String.length text) :: !embedded;
              note_embed m.mname path text;
              let lit = mk (EStr [ SPLit text ]) sp in
              Some (if name = "embed" then lit.edesc else EMethod (lit, "to_bytes", sp, []))))

(* `embed_dir("public")`: every file under a directory, read at compile time,
   as a `Map[Str, Bytes]` from the path inside the directory ("css/site.css")
   to the contents, in sorted path order. Names starting with `.` are left
   out (.git, .DS_Store); every file and subdirectory must stay inside the
   package, as for `embed`. *)
let embed_dir (m : modinfo) path sp : expr_desc option =
  let name = "embed_dir" in
  let fail msg = err "E0405" sp msg; None in
  match embed_dirs m with
  | None -> fail (Printf.sprintf "the standard library cannot use `%s`" name)
  | Some roots ->
    if path = "" || not (Filename.is_relative path) then
      fail (Printf.sprintf "`%s` takes a path relative to this file, not `%s`" name path)
    else (
      let full = Filename.concat (Filename.dirname m.mfile) path in
      match (Unix.realpath full, Unix.realpath (List.hd roots)) with
      | exception Unix.Unix_error _ -> fail (Printf.sprintf "cannot find `%s` (looked for %s)" path full)
      | real, _ ->
        match pick_root roots real path with
        | Error msg -> fail msg
        | Ok root ->
        let inside = inside_of root in
        if not (Sys.is_directory real) then fail (Printf.sprintf "`%s` is a file, not a directory; use `embed` or `embed_bytes` for one file" path)
        else
          (* (key, contents) for every file, or the first problem *)
          let rec walk dir key_prefix acc =
            match acc with
            | Error _ -> acc
            | Ok _ ->
              let names = Sys.readdir dir |> Array.to_list |> List.filter (fun n -> n <> "" && n.[0] <> '.') |> List.sort compare in
              List.fold_left
                (fun acc n ->
                  match acc with
                  | Error _ -> acc
                  | Ok _ -> (
                    let key = if key_prefix = "" then n else key_prefix ^ "/" ^ n in
                    match Unix.realpath (Filename.concat dir n) with
                    | exception Unix.Unix_error _ -> Error (Printf.sprintf "cannot read `%s/%s`" path key)
                    | r when not (inside r) ->
                      Error (Printf.sprintf "`%s/%s` points outside this package (%s); a program can embed only its own package's files" path key root)
                    | r when Sys.is_directory r -> walk r key acc
                    | r -> (
                      match In_channel.with_open_bin r In_channel.input_all with
                      | exception Sys_error e -> Error (Printf.sprintf "cannot read `%s/%s`: %s" path key e)
                      | text -> ( match acc with Ok fs -> Ok ((key, text) :: fs) | e -> e))))
                acc names
          in
          match walk real "" (Ok []) with
          | Error msg -> fail msg
          | Ok [] -> fail (Printf.sprintf "`%s` has no files to embed (names starting with `.` are left out)" path)
          | Ok files ->
            let files = List.rev files in
            List.iter (fun (k, text) -> embedded := (m.mname, path ^ "/" ^ k, String.length text) :: !embedded; note_embed m.mname (path ^ "/" ^ k) text) files;
            let pair (k, text) =
              mk (EStruct (tuple_name 2, sp, [ ("0", sp, mk (EStr [ SPLit k ]) sp); ("1", sp, mk (EMethod (mk (EStr [ SPLit text ]) sp, "to_bytes", sp, [])) sp) ])) sp
            in
            Some (ECall (mk (EVar "map") sp, [ mk (EList (List.map pair files)) sp ])))

let rec pat_binds (p : pat) acc =
  match p.pdesc with
  | PBind n -> n :: acc
  | PRest (Some n) -> n :: acc
  | PVariant (_, _, ps) | PTuple ps | PList ps | POr ps -> List.fold_left (fun acc p -> pat_binds p acc) acc ps
  | PStruct (_, _, fs, _) -> List.fold_left (fun acc (_, _, p) -> pat_binds p acc) acc fs
  | PAs (q, n, _) -> pat_binds q (n :: acc)
  | _ -> acc

(* The qualified name of the struct a literal or a pattern names: `geo.Point`
   from module geo, or `Point` of this module. *)
let struct_name env locals n sp =
  match String.index_opt n '.' with
  | Some i -> (
    let a = String.sub n 0 i and b = String.sub n (i + 1) (String.length n - i - 1) in
    match if List.mem a locals then None else module_of env a sp with
    | Some m -> (
      match member env m b sp with
      | Some (IStruct _) -> qual m b
      | _ -> no_member m b sp; n)
    | None -> err "E0401" sp (Printf.sprintf "unknown module `%s`; add `use %s` at the top of the file" a a); n)
  | None -> ( match Hashtbl.find_opt env.own n with Some (IStruct _) -> qual env.self n | _ -> n)

let rec pat env locals (p : pat) : pat =
  match p.pdesc with
  | PStruct (n0, nsp, fs, rest) ->
    let n = struct_name env locals n0 nsp in
    let fs' = map_same (fun ((f, fsp, q) as fl) -> let q' = pat env locals q in if q' == q then fl else (f, fsp, q')) fs in
    if n == n0 && fs' == fs then p else { p with pdesc = PStruct (n, nsp, fs', rest) }
  | PAs (q, n, nsp) ->
    let q' = pat env locals q in
    if q' == q then p else { p with pdesc = PAs (q', n, nsp) }
  | PVariant (Some q, v, ps) ->
    let ps = List.map (pat env locals) ps in
    let q =
      if is_module env locals q then
        match Hashtbl.find_opt env.mods q with
        | Some m -> (
          match variant_enum m v with
          | Some e ->
            ignore (member env m e.en_name p.pspan);
            Some (qual m e.en_name)
          | None -> no_member m v p.pspan; Some q)
        | None -> Some q
      else
        match Hashtbl.find_opt env.own q with Some (IEnum _) -> Some (qual env.self q) | _ -> Some q
    in
    { p with pdesc = PVariant (q, v, ps) }
  | PVariant (None, v, ps) ->
    let ps' = map_same (pat env locals) ps in
    if ps' == ps then p else { p with pdesc = PVariant (None, v, ps') }
  | PTuple ps ->
    let ps' = map_same (pat env locals) ps in
    if ps' == ps then p else { p with pdesc = PTuple ps' }
  | PList ps ->
    let ps' = map_same (pat env locals) ps in
    if ps' == ps then p else { p with pdesc = PList ps' }
  | POr ps ->
    let ps' = map_same (pat env locals) ps in
    if ps' == ps then p else { p with pdesc = POr ps' }
  | _ -> p

(* A loop around the statement being renamed: its label, whether a jump
   from a loop inside it reaches it, and the labels of the loops further out
   that jumps from inside it leave to, latest first. *)
type loop = { label : (string * Span.t) option; mutable target : bool; mutable exits : string list }

(* the loops around the statement being renamed, innermost first, up to the
   nearest closure, `group` or `defer` *)
let loops : loop list ref = ref []

(* `Port.from(v)`, for a refined type `Port` (qualified [q], written [tn]):
   a call of the function written for it. A refined type has no other. *)
let refined_call q tn tsp name nsp args (e : expr) =
  if name = "from" then ECall (mk (EVar (q ^ "$from")) (Span.merge tsp nsp), args)
  else begin
    err "E0108" (Span.merge tsp nsp)
      (Printf.sprintf "`%s` is a refined type; its one function is `%s.from`, which checks a value" tn tn);
    e.edesc
  end

(* `Port.from` without a call: the function written for it, as a value,
   so it can be passed on (`p.int_as("port", Port.from)`). *)
let refined_value q tn tsp name nsp (e : expr) =
  if name = "from" then EVar (q ^ "$from")
  else begin
    err "E0108" (Span.merge tsp nsp)
      (Printf.sprintf "`%s` is a refined type; its one function is `%s.from`, which checks a value" tn tn);
    e.edesc
  end

(* The name a module that declares a refined type with a pattern gives
   the standard library's regex module, which its `from` calls: one no
   program can write, so it never meets the module's own names. *)
let regex_use = "regex$"

let rec expr env locals (e : expr) : expr =
  let ex = expr env locals in
  let d =
    match e.edesc with
    | EInt _ | EFloat _ | EBool _ | EUnit -> e.edesc
    | EStr parts ->
      let parts' = map_same (function SPLit _ as p -> p | SPExpr x as p -> let y = ex x in if y == x then p else SPExpr y) parts in
      if parts' == parts then e.edesc else EStr parts'
    | EVar _ when e.espan = Prelude.made -> e.edesc (* the prelude's `Some` or `None` *)
    | EVar n ->
      if List.mem n locals then e.edesc
      else (
        match Hashtbl.find_opt env.own n with
        | Some (IFn _) -> EVar (qual env.self n)
        | _ -> if is_module env locals n then (err "E0404" e.espan (Printf.sprintf "module `%s` is not a value; use one of its items, such as `%s.name`" n n); e.edesc) else e.edesc)
    | EList es -> let es' = map_same ex es in if es' == es then e.edesc else EList es'
    | EPipe (x, rhs) -> (
      (* `x |> f(a)` is `f(x, a)` from here on *)
      match pipe_call x rhs with
      | Some d -> (ex { e with edesc = d }).edesc
      | None -> e.edesc (* the parser rejects it *))
    | EBin (op, a, b) ->
      let b' = ex b in
      let a' = ex a in
      if a' == a && b' == b then e.edesc else EBin (op, a', b')
    | EUn (op, a) -> let a' = ex a in if a' == a then e.edesc else EUn (op, a')
    | ECall ({ edesc = EVar "old"; _ }, [ inner ]) when env.olds <> [] && (not (List.mem "old" locals)) && old_reads env.olds inner <> [] ->
      (* `old(e)` in a contract's `ensures`: `e` on the values on entry *)
      let lets = List.map (fun n -> { sdesc = SLet (false, n, inner.espan, None, mk (EVar ("old$" ^ n)) inner.espan); sspan = inner.espan }) (old_reads env.olds inner) in
      (ex { e with edesc = EBlock { stmts = lets; tail = Some inner; bspan = e.espan } }).edesc
    | ECall ({ edesc = EVar (("embed" | "embed_bytes" | "embed_dir") as name); _ }, args)
      when (not (List.mem name locals)) && not (Hashtbl.mem env.own name) -> (
      let literal = match args with [ { edesc = EStr [ SPLit p ]; _ } ] -> Some p | [ { edesc = EStr []; _ } ] -> Some "" | _ -> None in
      match literal with
      | Some path when name = "embed_dir" -> (
        match embed_dir env.self path e.espan with
        | Some d -> d
        | None -> ECall (mk (EVar "map") e.espan, [ mk (EList [ mk (EStruct (tuple_name 2, e.espan, [ ("0", e.espan, mk (EStr []) e.espan); ("1", e.espan, mk (EMethod (mk (EStr []) e.espan, "to_bytes", e.espan, [])) e.espan) ])) e.espan ]) e.espan ]))
      | Some path -> ( match embed_file env.self name path e.espan with Some d -> d | None -> EStr [])
      | None ->
        err "E0405" e.espan
          (Printf.sprintf "`%s` takes one argument, a string literal with the path, as in `%s(\"page.html\")`" name name);
        EStr [])
    | ECall ({ edesc = EVar a; espan = asp; _ }, ([ { edesc = EMethod (_, "template$", _, []); _ } ] as args)) when is_module env locals a ->
      (* `sql"..."` with `sql` a module calls its `tag` *)
      (ex { e with edesc = EMethod (mk (EVar a) asp, "tag", asp, args) }).edesc
    | ECall (c, args) ->
      let args' = map_same ex args in
      let c' = ex c in
      if c' == c && args' == args then e.edesc else ECall (c', args')
    | ENamed (n, sp, a) -> let a' = ex a in if a' == a then e.edesc else ENamed (n, sp, a')
    | EMut a -> let a' = ex a in if a' == a then e.edesc else EMut a'
    | EMethod ({ edesc = EVar a; espan = asp; _ }, name, nsp, args) when is_module env locals a -> (
      let args = List.map ex args in
      match Hashtbl.find_opt env.mods a with
      | None -> e.edesc
      | Some m -> (
        let sp = Span.merge asp nsp in
        match member env m name nsp with
        | Some (IFn _) -> ECall (mk (EVar (qual m name)) sp, args)
        | Some _ -> err "E0108" sp (Printf.sprintf "`%s.%s` is a type, not a function" a name); e.edesc
        | None -> (
          match variant_enum m name with
          | Some en ->
            ignore (member env m en.en_name nsp);
            EMethod (mk (EVar (qual m en.en_name)) asp, name, nsp, args)
          | None -> no_member m name nsp; e.edesc)))
    | EMethod ({ edesc = EField ({ edesc = EVar a; _ }, tn, _); espan = tsp; _ }, name, nsp, args)
      when is_module env locals a
           && (match Hashtbl.find_opt env.mods a with Some m -> (match member env m tn nsp with Some (IType { ty_where = Some _; _ }) -> true | _ -> false) | None -> false) ->
      let m = Hashtbl.find env.mods a in
      refined_call (qual m tn) tn tsp name nsp (List.map ex args) e
    | EMethod ({ edesc = EVar tn; espan = tsp; _ }, name, nsp, args)
      when (not (List.mem tn locals)) && (match Hashtbl.find_opt env.own tn with Some (IType { ty_where = Some _; _ }) -> true | _ -> false) ->
      refined_call (qual env.self tn) tn tsp name nsp (List.map ex args) e
    | EMethod (({ edesc = EVar en; _ } as r), name, nsp, args)
      when (not (List.mem en locals)) && (match Hashtbl.find_opt env.own en with Some (IEnum _) -> true | _ -> false) ->
      EMethod ({ r with edesc = EVar (qual env.self en) }, name, nsp, List.map ex args)
    | EMethod (r, name, nsp, args) ->
      let args' = map_same ex args in
      let r' = ex r in
      if r' == r && args' == args then e.edesc else EMethod (r', name, nsp, args')
    | EField ({ edesc = EField ({ edesc = EVar a; _ }, tn, _); espan = tsp; _ }, name, nsp)
      when is_module env locals a
           && (match Hashtbl.find_opt env.mods a with Some m -> (match member env m tn nsp with Some (IType { ty_where = Some _; _ }) -> true | _ -> false) | None -> false) ->
      refined_value (qual (Hashtbl.find env.mods a) tn) tn tsp name nsp e
    | EField ({ edesc = EVar tn; espan = tsp; _ }, name, nsp)
      when (not (List.mem tn locals)) && (match Hashtbl.find_opt env.own tn with Some (IType { ty_where = Some _; _ }) -> true | _ -> false) ->
      refined_value (qual env.self tn) tn tsp name nsp e
    | EField ({ edesc = EVar a; espan = asp; _ }, name, nsp) when is_module env locals a -> (
      match Hashtbl.find_opt env.mods a with
      | None -> e.edesc
      | Some m -> (
        match member env m name nsp with
        | Some (IFn _) -> EVar (qual m name)
        | Some _ -> err "E0404" (Span.merge asp nsp) (Printf.sprintf "`%s.%s` is a type, not a value" a name); e.edesc
        | None -> (
          match variant_enum m name with
          | Some en ->
            ignore (member env m en.en_name nsp);
            EField (mk (EVar (qual m en.en_name)) asp, name, nsp)
          | None -> no_member m name nsp; e.edesc)))
    | EField (({ edesc = EVar en; _ } as r), name, nsp)
      when (not (List.mem en locals)) && (match Hashtbl.find_opt env.own en with Some (IEnum _) -> true | _ -> false) ->
      EField ({ r with edesc = EVar (qual env.self en) }, name, nsp)
    | EField (r, name, nsp) -> let r' = ex r in if r' == r then e.edesc else EField (r', name, nsp)
    | EIndex (a, i) ->
      let i' = ex i in
      let a' = ex a in
      if a' == a && i' == i then e.edesc else EIndex (a', i')
    | ETry (a, c) ->
      let c' = opt_same ex c in
      let a' = ex a in
      if a' == a && c' == c then e.edesc else ETry (a', c')
    | EIf (c, b, el) ->
      let el' = opt_same ex el in
      let b' = block env locals b in
      let c' = ex c in
      if c' == c && b' == b && el' == el then e.edesc else EIf (c', b', el')
    | EIfLet (cs, b, els) -> (ex { e with edesc = if_let cs b els }).edesc
    | EMatch (s, arms) ->
      let arms' =
        map_same
          (fun a ->
            let inner = pat_binds a.apat locals in
            let abody = expr env inner a.abody in
            let aguard = opt_same (expr env inner) a.aguard in
            let apat = pat env locals a.apat in
            if apat == a.apat && aguard == a.aguard && abody == a.abody then a else { apat; aguard; abody })
          arms
      in
      let s' = ex s in
      if s' == s && arms' == arms then e.edesc else EMatch (s', arms')
    | EBlock b -> let b' = block env locals b in if b' == b then e.edesc else EBlock b'
    | EClosure (ps, body) ->
      let locals' = List.fold_left (fun acc (n, _, _) -> n :: acc) locals ps in
      let body' = no_loops (fun () -> expr env locals' body) in
      let ps' = map_same (fun ((n, t, sp) as p) -> let t' = opt_same (ty env) t in if t' == t then p else (n, t', sp)) ps in
      if ps' == ps && body' == body then e.edesc else EClosure (ps', body')
    | EStruct (n0, sp, fields) ->
      let n = struct_name env locals n0 sp in
      let fields' = map_same (fun ((f, fsp, x) as fl) -> let y = ex x in if y == x then fl else (f, fsp, y)) fields in
      if n == n0 && fields' == fields then e.edesc else EStruct (n, sp, fields')
    | EGroup (g, il, until, b) ->
      let b' = no_loops (fun () -> block env (g :: locals) b) in
      let until' =
        opt_same
          (function
           | UAfter (c, ms) as u -> let ms' = ex ms in let c' = ex c in if c' == c && ms' == ms then u else UAfter (c', ms')
           | URecv ch as u -> let ch' = ex ch in if ch' == ch then u else URecv ch')
          until
      in
      if b' == b && until' == until then e.edesc else EGroup (g, il, until', b')
    | EWith (b, fields) ->
      let fields' = map_same (fun ((f, fsp, x) as fl) -> let y = ex x in if y == x then fl else (f, fsp, y)) fields in
      let b' = ex b in
      if b' == b && fields' == fields then e.edesc else EWith (b', fields')
    | ESafe (b, x, rest, flat) ->
      let rest' = expr env (x :: locals) rest in
      let b' = ex b in
      if b' == b && rest' == rest then e.edesc else ESafe (b', x, rest', flat)
    | EDyn (x, i) -> let x' = ex x in if x' == x then e.edesc else EDyn (x', i)
    | ESelect arms ->
      ESelect
        (List.map
           (fun a ->
             let a = { a with sguard = Option.map ex a.sguard } in
             match a.sop with
             | SelRecv (b, c) ->
               let locals' = match b with Some (n, _) -> n :: locals | None -> locals in
               { a with sop = SelRecv (b, ex c); sbody = expr env locals' a.sbody }
             | SelSend (c, v) -> { a with sop = SelSend (ex c, ex v); sbody = ex a.sbody }
             | SelAfter (c, ms) -> { a with sop = SelAfter (ex c, ex ms); sbody = ex a.sbody }
             | SelDefault -> { a with sbody = ex a.sbody })
           arms)
  in
  if d == e.edesc && not env.fresh then e else { e with edesc = d }

(* `let (a, (b, _)) = e` becomes `let t = e; let a = t.0; let u = t.1; let b = u.0`,
   and `for (k, v) in xs { body }` becomes `for t in xs { let (k, v) = t; body }`.
   A struct pattern checks the value's type with a match that cannot fail:
   `let Point { x, y: (a, _) } = e` becomes
   `let t = match e { Point { x: _, y: _ } as s => s }; let x = t.x; ...`,
   so the checker reports a wrong type, an unknown field or a missing `..`
   at the pattern, as it does in `match`. *)
and unpack_counter = ref 0

and unpack (p : pat) (e : expr) : stmt list =
  incr unpack_counter;
  let tmp = "tuple$" ^ string_of_int !unpack_counter in
  let mk d = { edesc = d; espan = p.pspan; ety = Types.TErr; einst = []; ecallee = None } in
  let part name (sub : pat) =
    let field = mk (EField (mk (EVar tmp), name, sub.pspan)) in
    match sub.pdesc with
    | PBind n -> [ { sdesc = SLet (false, n, sub.pspan, None, field); sspan = sub.pspan } ]
    | PWild -> []
    | _ -> unpack sub field
  in
  match p.pdesc with
  | PStruct (name, nsp, fields, rest) ->
    let whole = "struct$" ^ string_of_int !unpack_counter in
    let shape = { p with pdesc = PStruct (name, nsp, List.map (fun (f, fsp, q) -> (f, fsp, { q with pdesc = PWild })) fields, rest) } in
    let arm = { apat = { p with pdesc = PAs (shape, whole, p.pspan) }; aguard = None; abody = mk (EVar whole) } in
    { sdesc = SLet (false, tmp, p.pspan, None, mk (EMatch (e, [ arm ]))); sspan = p.pspan }
    :: List.concat_map (fun (f, _, q) -> part f q) fields
  | _ ->
    let first = { sdesc = SLet (false, tmp, p.pspan, None, e); sspan = p.pspan } in
    let rest =
      match p.pdesc with
      | PTuple ps -> List.concat (List.mapi (fun i sub -> part (string_of_int i) sub) ps)
      | PBind n -> [ { sdesc = SLet (false, n, p.pspan, None, mk (EVar tmp)); sspan = p.pspan } ]
      | _ -> []
    in
    first :: rest

(* Conditions with a `let`, and `let ... else`, become `match`es:

     if let P = e { A } else { B }          match e { P => A, _ => B }
     if let P = e && c { A } else { B }     match e { P if c => A, _ => B }
     if let P = a && let Q = b { A }        match a { P => match b { Q => A, _ => () }, _ => () }
     if let P = a && let Q = b { A }        match match a { P => match b { Q => Some(A), _ => None }, _ => None } {
     else { B }                                 Some(if$1) => if$1, _ => B }
     while let P = e { A }                  while true { match e { P => A, _ => { break } } }
     let P = e else { B }                   let (x, y) = match e { P => { (x, y) }, _ => B }

   with `B` there once however many parts the condition has. What is not in
   the source has the span [Prelude.made]: no source has that file, so the
   checker can tell a made-up arm, and the `Some` and `None` are the
   prelude's in a file that has its own. *)
and made_expr d = { edesc = d; espan = Prelude.made; ety = Types.TErr; einst = []; ecallee = None }

and otherwise (body : expr) = { apat = { pdesc = PWild; pspan = Prelude.made }; aguard = None; abody = body }

and and_all (c : expr) (cs : expr list) =
  List.fold_left
    (fun (a : expr) (b : expr) -> { edesc = EBin (And, a, b); espan = Span.merge a.espan b.espan; ety = Types.TErr; einst = []; ecallee = None })
    c cs

(* [yes] when every part holds. [no ()] is the value otherwise: what an
   `if`'s `else` gives, and a `match`'s last arm. *)
and nested (cs : cond list) (yes : expr) ~if_no ~match_no : expr =
  let mk d sp = { edesc = d; espan = sp; ety = Types.TErr; einst = []; ecallee = None } in
  let rec go = function
    | [] -> yes
    | CExpr c :: rest ->
      let b = match go rest with { edesc = EBlock b; _ } -> b | x -> { stmts = []; tail = Some x; bspan = x.espan } in
      mk (EIf (c, b, if_no ())) c.espan
    | CLet (sp, p, e) :: rest ->
      let body = go rest in
      mk (EMatch (e, [ { apat = p; aguard = None; abody = body }; otherwise (match_no ()) ])) (Span.merge sp e.espan)
  in
  go cs

and if_let cs (b : block) els : expr_desc =
  let yes = { edesc = EBlock b; espan = b.bspan; ety = Types.TErr; einst = []; ecallee = None } in
  let plain = List.filter_map (function CExpr c -> Some c | CLet _ -> None) in
  match (els, cs) with
  | None, _ -> (nested cs yes ~if_no:(fun () -> None) ~match_no:(fun () -> made_expr EUnit)).edesc
  | Some els, CLet (_, p, e) :: rest when List.length (plain rest) = List.length rest ->
    let guard = match plain rest with [] -> None | c :: cs -> Some (and_all c cs) in
    EMatch (e, [ { apat = p; aguard = guard; abody = yes }; otherwise els ])
  | Some els, _ ->
    incr unpack_counter;
    let v = "if$" ^ string_of_int !unpack_counter in
    let none () = made_expr (EVar "None") in
    let some = { (made_expr (ECall (made_expr (EVar "Some"), [ yes ]))) with espan = b.bspan } in
    let inner = nested cs some ~if_no:(fun () -> Some (none ())) ~match_no:none in
    let got = { pdesc = PVariant (None, "Some", [ { pdesc = PBind v; pspan = Prelude.made } ]); pspan = Prelude.made } in
    EMatch (inner, [ { apat = got; aguard = None; abody = made_expr (EVar v) }; otherwise els ])

(* [b] with its value dropped. *)
and no_value (b : block) =
  { b with stmts = (b.stmts @ match b.tail with Some e -> [ { sdesc = SExpr e; sspan = e.espan } ] | None -> []); tail = None }

and while_let (sp : Span.t) cs (b : block) : stmt_desc =
  let word = { sp with hi = sp.lo + 5 } in
  let body = { (made_expr (EBlock (no_value b))) with espan = b.bspan } in
  let leave () = made_expr (EBlock { stmts = [ { sdesc = SBreak; sspan = word } ]; tail = None; bspan = Prelude.made }) in
  let cond, rest = match cs with CExpr c :: rest -> (c, rest) | _ -> ({ (made_expr (EBool true)) with espan = word }, cs) in
  SWhile (cond, { stmts = []; tail = Some (nested rest body ~if_no:(fun () -> Some (leave ())) ~match_no:leave); bspan = b.bspan })

and let_else (sp : Span.t) (p : pat) (e : expr) els : stmt list =
  let word = { sp with hi = sp.lo + 3 } in
  let mk d sp = { edesc = d; espan = sp; ety = Types.TErr; einst = []; ecallee = None } in
  let m value =
    let names = mk (EBlock { stmts = []; tail = Some value; bspan = Prelude.made }) value.espan in
    let miss = match els with Some (b : block) -> [ otherwise (mk (EBlock (no_value b)) b.bspan) ] | None -> [] in
    mk (EMatch (e, { apat = p; aguard = None; abody = names } :: miss)) sp
  in
  (* the names go out in a tuple, of at most 8 items: more than 8 names are
     7 and a tuple of the rest *)
  let rec pack = function
    | [ (n, nsp) ] -> mk (EVar n) nsp
    | names ->
      let items = if List.length names <= 8 then List.map (fun x -> pack [ x ]) names else List.map (fun x -> pack [ x ]) (List.take 7 names) @ [ pack (List.drop 7 names) ] in
      mk (EStruct (tuple_name (List.length items), word, List.mapi (fun i x -> (string_of_int i, word, x)) items)) word
  in
  let rec take names (from : expr) =
    incr unpack_counter;
    let tmp = "tuple$" ^ string_of_int !unpack_counter in
    let item i sp = mk (EField (mk (EVar tmp) word, string_of_int i, sp)) word in
    let name i (n, nsp) = { sdesc = SLet (false, n, nsp, None, item i nsp); sspan = word } in
    { sdesc = SLet (false, tmp, word, None, from); sspan = sp }
    :: (if List.length names <= 8 then List.mapi name names else List.mapi name (List.take 7 names) @ take (List.drop 7 names) (item 7 word))
  in
  match pat_names p with
  | [] -> [ { sdesc = SExpr (m (mk EUnit word)); sspan = sp } ]
  | [ (n, nsp) ] as names -> [ { sdesc = SLet (false, n, nsp, None, m (pack names)); sspan = sp } ]
  | names -> take names (m (pack names))

(* `(a, (b, _)) = e` becomes `let $assign1 = e; a = $assign1.0;
   let $assign2 = $assign1.1; b = $assign2.0`: the right side first, then
   each target, left to right. Each `let` carries the tuple's type name with
   no arguments (`#tuple2`) as its annotation, which says how many parts the
   left side takes; the checker checks the right side against it. *)
and assign_parts (lhs : expr) (e : expr) (sp : Span.t) : stmt list =
  match lhs.edesc with
  | EStruct (n, _, fields) when is_tuple_name n ->
    incr unpack_counter;
    let tmp = "$assign" ^ string_of_int !unpack_counter in
    let ann = { tdesc = TyName (n, []); tspan = lhs.espan } in
    let first = { sdesc = SLet (false, tmp, lhs.espan, Some ann, e); sspan = sp } in
    let part i (_, _, (target : expr)) =
      let mk d = { edesc = d; espan = target.espan; ety = Types.TErr; einst = []; ecallee = None } in
      match target.edesc with
      | EVar "_" -> []
      | _ -> assign_parts target (mk (EField (mk (EVar tmp), string_of_int i, target.espan))) target.espan
    in
    first :: List.concat (List.mapi part fields)
  | _ -> [ { sdesc = SAssign (lhs, e); sspan = sp } ]

and is_tuple_assign (s : stmt) =
  match s.sdesc with SAssign ({ edesc = EStruct (n, _, _); _ }, _) -> is_tuple_name n | _ -> false

and expand_stmts (ss : stmt list) : stmt list =
  if not (List.exists (fun (s : stmt) -> match s.sdesc with SLetPat _ | SForPat _ | SLetElse _ | SWhileLet _ | SLabelled (_, _, { sdesc = SForPat _ | SWhileLet _; _ }) -> true | _ -> is_tuple_assign s) ss) then ss
  else
  List.concat_map
    (fun (s : stmt) ->
      match s.sdesc with
      | SLabelled (l, lsp, inner) -> (match expand_stmts [ inner ] with [ inner' ] -> [ { s with sdesc = SLabelled (l, lsp, inner') } ] | _ -> [ s ])
      | SAssign (lhs, e) when is_tuple_assign s -> assign_parts lhs e s.sspan
      | SLetPat (p, e) -> unpack p e
      | SLetElse (p, e, els) -> let_else s.sspan p e els
      | SWhileLet (cs, b) -> [ { s with sdesc = while_let s.sspan cs b } ]
      | SForPat (p, it, body) ->
        incr unpack_counter;
        let tmp = "item$" ^ string_of_int !unpack_counter in
        let v = { edesc = EVar tmp; espan = p.pspan; ety = Types.TErr; einst = []; ecallee = None } in
        [ { s with sdesc = SFor (tmp, p.pspan, it, { body with stmts = unpack p v @ body.stmts }) } ]
      | _ -> [ s ])
    ss

and block env locals (b0 : block) : block =
  let expanded = expand_stmts b0.stmts in
  let b = if expanded == b0.stmts then b0 else { b0 with stmts = expanded } in
  let locals = ref locals in
  let rec rename ?label (s : stmt) : stmt_desc =
          match s.sdesc with
          | SLet (m, n, sp, t, x) ->
            let x' = expr env !locals x in
            locals := n :: !locals;
            let t' = opt_same (ty env) t in
            if x' == x && t' == t then s.sdesc else SLet (m, n, sp, t', x')
          | SAssign (a, b) ->
            let b' = expr env !locals b in
            let a' = expr env !locals a in
            if a' == a && b' == b then s.sdesc else SAssign (a', b')
          | SExpr x -> let x' = expr env !locals x in if x' == x then s.sdesc else SExpr x'
          | SYield x -> let x' = expr env !locals x in if x' == x then s.sdesc else SYield x'
          | SReturn x -> let x' = opt_same (expr env !locals) x in if x' == x then s.sdesc else SReturn x'
          | SWhile (c, body) ->
            let lp, body' = in_loop label (fun () -> block env !locals body) in
            let c' = expr env !locals c in
            after_loop lp label s.sspan (if c' == c && body' == body then s.sdesc else SWhile (c', body'))
          | SFor (n, sp, it, body) ->
            let lp, body' = in_loop label (fun () -> block env (n :: !locals) body) in
            let it' = expr env !locals it in
            after_loop lp label s.sspan (if it' == it && body' == body then s.sdesc else SFor (n, sp, it', body'))
          | SBreak | SContinue -> s.sdesc
          | SLabelled (l, lsp, inner) ->
            if List.exists (fun lp -> match lp.label with Some (n, _) -> n = l | None -> false) !loops then
              err "E0208" lsp (Printf.sprintf "a loop around this one is already labelled `%s`" l) ~notes:[ "give this loop a label of its own" ];
            rename ~label:(l, lsp) inner
          | SBreakTo (l, lsp) -> jump true l lsp s.sspan
          | SContinueTo (l, lsp) -> jump false l lsp s.sspan
          | SDefer body -> let body' = no_loops (fun () -> block env !locals body) in if body' == body then s.sdesc else SDefer body'
          | SLetPat _ | SForPat _ | SLetElse _ | SWhileLet _ -> s.sdesc (* already expanded *)
  in
  let stmts =
    map_same
      (fun (s : stmt) ->
        let d = rename s in
        if d == s.sdesc then s else { s with sdesc = d })
      b.stmts
  in
  let tail = opt_same (expr env !locals) b.tail in
  if stmts == b.stmts && tail == b.tail then b else { b with stmts; tail }

(* `break outer` and `continue outer` become plain jumps here. A jump to
   the loop it is in is `break` or `continue`. A jump further out sets the
   target loop's `label$outer` (1: break, 2: continue) and breaks; after each
   loop it leaves, a check goes on: `if label$outer != 0 { break }` while the
   target is further out still, and in the target's own body
   `if label$outer == 1 { break }` and
   `if label$outer == 2 { label$outer = 0; continue }`. The target is
   declared, `let mut label$outer = 0`, in a block with the loop, so each
   run of the loop starts from 0. Defers, drops and the checks of every loop
   on the way out then work as for plain jumps. *)
and in_loop label body =
  let lp = { label; target = false; exits = [] } in
  let saved = !loops in
  loops := lp :: saved;
  match body () with
  | x -> loops := saved; (lp, x)
  | exception ex -> loops := saved; raise ex

and after_loop lp label (sp : Span.t) (d : stmt_desc) : stmt_desc =
  let mk d = { edesc = d; espan = sp; ety = Types.TErr; einst = []; ecallee = None } in
  let st d = { sdesc = d; sspan = sp } in
  let flag l = mk (EVar ("label$" ^ l)) in
  let int k = mk (EInt (Int64.of_int k)) in
  let if_ c body = st (SExpr (mk (EIf (c, { stmts = body; tail = None; bspan = sp }, None)))) in
  let checks =
    List.concat_map
      (fun l ->
        match !loops with
        | { label = Some (o, _); _ } :: _ when o = l ->
          [ if_ (mk (EBin (Eq, flag l, int 1))) [ st SBreak ]; if_ (mk (EBin (Eq, flag l, int 2))) [ st (SAssign (flag l, int 0)); st SContinue ] ]
        | _ -> [ if_ (mk (EBin (Ne, flag l, int 0))) [ st SBreak ] ])
      (List.rev lp.exits)
  in
  let decl = match label with Some (l, lsp) when lp.target -> [ st (SLet (true, "label$" ^ l, lsp, None, int 0)) ] | _ -> [] in
  if checks = [] && decl = [] then d else SExpr (mk (EBlock { stmts = decl @ (st d :: checks); tail = None; bspan = sp }))

and jump brk l (lsp : Span.t) (sp : Span.t) : stmt_desc =
  let plain = if brk then SBreak else SContinue in
  let rec find k = function
    | [] -> None
    | lp :: rest -> if (match lp.label with Some (n, _) -> n = l | None -> false) then Some (k, lp) else find (k + 1) rest
  in
  match find 0 !loops with
  | None ->
    err "E0208" lsp
      (Printf.sprintf "no loop labelled `%s` around this `%s`" l (if brk then "break" else "continue"))
      ~notes:[ "a label is written before its loop, `outer: for x in xs { ... }`, and reaches the `break` and `continue` in that loop's body, but not in a closure, `group` or `defer` there" ];
    plain
  | Some (0, _) -> plain
  | Some (k, target) ->
    target.target <- true;
    List.iteri (fun i lp -> if i < k && not (List.mem l lp.exits) then lp.exits <- l :: lp.exits) !loops;
    let mk d = { edesc = d; espan = sp; ety = Types.TErr; einst = []; ecallee = None } in
    let st d = { sdesc = d; sspan = sp } in
    SExpr (mk (EBlock { stmts = [ st (SAssign (mk (EVar ("label$" ^ l)), mk (EInt (if brk then 1L else 2L)))); st SBreak ]; tail = None; bspan = sp }))

(* a closure's, `group`'s or `defer`'s body: the loops around it are out of
   its reach *)
and no_loops : 'a. (unit -> 'a) -> 'a = fun body ->
  let saved = !loops in
  loops := [];
  match body () with
  | x -> loops := saved; x
  | exception ex -> loops := saved; raise ex

(* The functions a function's contracts become (contracts, below). *)
let contract_parts = [ "$requires"; "$ensures"; "$post"; "$body" ]

let is_contract_part n = List.exists (fun k -> String.ends_with ~suffix:k n) contract_parts

let rename_item ?(fresh = false) mods (m : modinfo) own (it : item) : item =
  loops := [];
  match it with
  | IFn d ->
    let olds =
      if String.ends_with ~suffix:"$ensures" d.fn_name then
        List.filter_map (fun p -> if String.starts_with ~prefix:"old$" p.prm_name then Some (String.sub p.prm_name 4 (String.length p.prm_name - 4)) else None) d.fn_params
      else []
    in
    let env = { self = m; mods; own; gens = d.fn_gen; fresh; olds } in
    let locals = List.map (fun p -> p.prm_name) d.fn_params in
    let params = List.map (fun p -> { p with prm_ty = ty env p.prm_ty }) d.fn_params in
    let name =
      if d.fn_test <> None then d.fn_name
      else if String.contains d.fn_name '$' && ((not (is_contract_part d.fn_name)) || Check.in_via d.fn_name) then
        qual m d.fn_name (* an interface's default method, or a part of its contracts' `I$m$via` *)
      else if is_method it then
        match params with
        | { prm_ty = { tdesc = TyName (tn, _); _ }; _ } :: _ when List.mem tn builtin_method_types ->
          (* a method on a built-in type belongs to its file: keyed by module *)
          qual m (tn ^ "::" ^ d.fn_name)
        | { prm_ty = { tdesc = TyName (tn, _); _ }; _ } :: _ -> tn ^ "::" ^ d.fn_name
        | _ -> qual m d.fn_name (* the checker reports the bad `self` *)
      else qual m d.fn_name
    in
    IFn
      { d with
        fn_name = name;
        (* bounds name interfaces, qualified and expanded like types *)
        fn_bounds = List.map (fun (g, bs) -> (g, List.map (ty env) bs)) d.fn_bounds;
        fn_params = params;
        fn_ret = Option.map (ty env) d.fn_ret;
        fn_body = block env locals d.fn_body;
        (* a standard library module trusted with C (src/std/limen.toml [trust]) *)
        fn_foreign =
          Option.map
            (fun (fo : foreign) ->
              { fo with ftrusted = is_std m && List.mem (std_name m) (Lazy.force Package.std_manifest).trust })
            d.fn_foreign }
  | IStruct s ->
    let env = { self = m; mods; own; gens = s.st_gen; fresh; olds = [] } in
    IStruct
      { s with
        st_name = qual m s.st_name;
        st_fields = List.map (fun (f, sp, t) -> (f, sp, ty env t)) s.st_fields;
        st_foreign = Option.map (fun (l, ts) -> (l, List.map (ty env) ts)) s.st_foreign;
        st_bounds = List.map (fun (g, bs) -> (g, List.map (ty env) bs)) s.st_bounds }
  | IIface i ->
    let env = { self = m; mods; own; gens = i.if_gen; fresh; olds = [] } in
    IIface
      { i with
        if_name = qual m i.if_name;
        if_methods =
          List.map
            (fun (n, sp, ps, r) -> (n, sp, List.map (fun p -> { p with prm_ty = ty env p.prm_ty }) ps, Option.map (ty env) r))
            i.if_methods }
  | IEnum e ->
    let env = { self = m; mods; own; gens = e.en_gen; fresh; olds = [] } in
    IEnum
      { e with
        en_name = qual m e.en_name;
        en_variants = List.map (fun (v, sp, ts) -> (v, sp, List.map (ty env) ts)) e.en_variants;
        en_bounds = List.map (fun (g, bs) -> (g, List.map (ty env) bs)) e.en_bounds }
  | IType a ->
    (* expanded where it is used; kept, expanded, so the checker checks its
       body even if nothing uses it *)
    let env = { self = m; mods; own; gens = a.ty_gen; fresh; olds = [] } in
    IType { a with ty_name = qual m a.ty_name; ty_body = ty ~seen:[ qual m a.ty_name ] env a.ty_body }

(* The two functions a refined type `type Port = Int where 1..=65535`
   comes with, its `@decode` and `@encode` (so json, yaml, toml and sql
   check it where a value comes in): `Port$from(v: Int) -> Result[Port, Str]`,
   which `Port.from(v)` calls, and `Port$to(x: Port) -> Int`. Inside
   `Port$from`, `#refine(v)` is `v` as a `Port`, which no program can write. *)
and refined_fns (a : alias_decl) (r : refine) : item list =
  let sp = r.rf_span in
  let e d = { edesc = d; espan = sp; ety = Types.TErr; einst = []; ecallee = None } in
  let named n = { tdesc = TyName (n, []); tspan = sp } in
  let self_ty = named a.ty_name in
  let v = e (EVar "v") in
  let measured = if r.rf_len then e (EMethod (v, "len", sp, [])) else v in
  let n x = e (EInt x) in
  let conds =
    (match r.rf_lo with Some l -> [ e (EBin (Ge, measured, n l)) ] | None -> [])
    @ match r.rf_hi with Some h -> [ e (EBin (Le, measured, n h)) ] | None -> []
  in
  let cond = match conds with [ c ] -> c | [ c1; c2 ] -> e (EBin (And, c1, c2)) | _ -> e (EBool true) in
  let s = Int64.to_string in
  let what = if r.rf_len then "a length" else "a whole number" in
  let range =
    match (r.rf_lo, r.rf_hi) with
    | Some l, Some h -> Printf.sprintf "%s from %s to %s" what (s l) (s h)
    | Some l, None -> Printf.sprintf "%s of at least %s" what (s l)
    | None, Some h -> Printf.sprintf "%s of at most %s" what (s h)
    | None, None -> what
  in
  let msg = e (EStr [ SPLit ("expected " ^ range ^ ", found "); SPExpr measured ]) in
  let ok =
    e (EBlock { stmts = [ { sdesc = SLet (false, "r", sp, Some self_ty, e (ECall (e (EVar "#refine"), [ v ]))); sspan = sp } ];
                tail = Some (e (ECall (e (EVar "Ok"), [ e (EVar "r") ]))); bspan = sp })
  in
  let block x = { stmts = []; tail = Some x; bspan = sp } in
  let fail m = e (ECall (e (EVar "Err"), [ m ])) in
  (* a pattern: `regex.must(p).matches(v)`, through the module's own name
     for regex, [regex_use] *)
  let ok =
    match r.rf_pat with
    | None -> ok
    | Some (p, _) ->
      let re = e (EMethod (e (EVar regex_use), "must", sp, [ e (EStr (if p = "" then [] else [ SPLit p ])) ])) in
      let pmsg = e (EStr [ SPLit ("expected a string that matches `" ^ p ^ "`") ]) in
      e (EIf (e (EMethod (re, "matches", sp, [ v ])), block ok, Some (fail pmsg)))
  in
  let body =
    if conds = [] then block ok
    else block (e (EIf (cond, block ok, Some (fail msg))))
  in
  let fn name p pty ret body conv =
    IFn
      { fn_name = a.ty_name ^ "$" ^ name; fn_span = a.ty_span; fn_gen = []; fn_params = [ { prm_name = p; prm_span = sp; prm_ty = pty; prm_default = None; prm_mut = false } ];
        fn_ret = Some ret; fn_body = body; fn_test = None; fn_bench = false; fn_virtual = false; fn_table = None; fn_pub = true; fn_bounds = [];
        fn_foreign = None; fn_deprecated = None; fn_convert = Some (conv, sp); fn_forall = []; fn_contracts = [] }
  in
  [ fn "from" "v" a.ty_body { tdesc = TyName ("Result", [ self_ty; named "Str" ]); tspan = sp } body "decode";
    fn "to" "x" self_ty a.ty_body { stmts = []; tail = Some (e (EVar "x")); bspan = sp } "encode" ]

(* Examples in doc comments, run by `limen test` as tests: a block of `//`
   lines fenced by "```" lines (bare or "```limen"; a fence naming another
   language is left alone), checked with `assert` like any test. One above an
   item is named for it, "example: join" ("example: join 2" for its second),
   others "example". Each becomes a test whose body is the block, parsed
   where it is written, so a mistake in one points into the comment. Only the
   main file's examples are loaded, as only its tests run. *)
let examples path (src : string) (items : item list) : item list =
  let lines =
    let rec go i acc =
      match String.index_from_opt src i '\n' with
      | Some j -> go (j + 1) ((i, j) :: acc)
      | None -> List.rev (if i < String.length src then (i, String.length src) :: acc else acc)
    in
    Array.of_list (go 0 [])
  in
  let n = Array.length lines in
  let text k = let a, b = lines.(k) in String.sub src a (b - a) in
  let marks k = (* where `//` starts on line k, when it is a comment line *)
    let a, b = lines.(k) in
    let rec go i = if i + 1 < b && (src.[i] = ' ' || src.[i] = '\t') then go (i + 1) else i in
    let i = go a in
    if i + 1 < b && src.[i] = '/' && src.[i + 1] = '/' then Some i else None
  in
  let fence k =
    match marks k with
    | None -> None
    | Some i ->
      let _, b = lines.(k) in
      let rest = String.trim (String.sub src (i + 2) (b - i - 2)) in
      if String.length rest >= 3 && String.sub rest 0 3 = "```" then
        Some (String.trim (String.sub rest 3 (String.length rest - 3)), String.index_from src i '`')
      else None
  in
  let name_at k =
    let rec skip k =
      if k < n && (marks k <> None || (let t = String.trim (text k) in String.length t > 0 && t.[0] = '@')) then skip (k + 1) else k
    in
    let k = skip k in
    if k >= n then None
    else
      let a, b = lines.(k) in
      let on (sp : Span.t) = sp.lo >= a && sp.lo <= b in
      List.find_map
        (function
          | IFn d when on d.fn_span -> Some (match d.fn_test with Some t -> t | None -> d.fn_name)
          | IStruct s when on s.st_span -> Some s.st_name
          | IEnum e when on e.en_span -> Some e.en_name
          | IIface i when on i.if_span -> Some i.if_name
          | IType t when on t.ty_span -> Some t.ty_name
          | _ -> None)
        items
  in
  let seen = Hashtbl.create 4 in
  let out = ref [] in
  let rec scan k =
    if k < n then
      match fence k with
      | None -> scan (k + 1)
      | Some (lang, tick) ->
        let rec close j = if j >= n || marks j = None then None else if fence j <> None then Some j else close (j + 1) in
        (match close (k + 1) with
         | None ->
           raise
             (Diag.Fatal
                (Diag.make "E0003" Span.{ file = path; lo = tick; hi = tick + 3 } "this example in a comment is not closed"
                   ~notes:[ "end it with a line of its own holding ```" ]))
         | Some j ->
           if lang = "" || lang = "limen" then begin
             let base = fst lines.(k) and hi = snd lines.(j) in
             let b = Bytes.of_string (String.sub src base (hi - base)) in
             let blank l = Bytes.set b (l - base) ' ' in
             for m = k to j do
               let a, e = lines.(m) in
               let i = Option.get (marks m) in
               if m = k || m = j then begin
                 for l = a to e - 1 do if src.[l] <> '\r' then blank l done;
                 let t = Option.get (Option.map snd (fence m)) in
                 Bytes.set b (t - base) (if m = k then '{' else '}')
               end
               else for l = a to i + 1 do blank l done
             done;
             let body = Parser.parse_example path src base (Bytes.to_string b) in
             let name =
               match name_at (j + 1) with
               | None -> "example"
               | Some s ->
                 let c = 1 + Option.value ~default:0 (Hashtbl.find_opt seen s) in
                 Hashtbl.replace seen s c;
                 if c = 1 then "example: " ^ s else Printf.sprintf "example: %s %d" s c
             in
             let sp = Span.{ file = path; lo = tick; hi = tick + 3 } in
             out :=
               IFn
                 { fn_name = Printf.sprintf "example#%d" (List.length !out + 1); fn_span = sp; fn_gen = []; fn_params = []; fn_ret = None; fn_body = body;
                   fn_test = Some name; fn_bench = false; fn_virtual = false; fn_table = None; fn_forall = []; fn_contracts = []; fn_pub = false; fn_bounds = [];
                   fn_foreign = None; fn_deprecated = None; fn_convert = None }
               :: !out
           end;
           scan (j + 1))
  in
  scan 0;
  List.rev !out

(* A property test, `test "rev" (fs: Fs) for all (xs: List[Int], n: Int) { body }`,
   becomes a test that takes the runner's seeded `rand: Rand` too (unless
   it takes one already) and calls the standard library's `prop.check`
   (src/std/prop.lmn): with a seed from that Rand, the inputs' names, their
   shape (`shape.of()`; one input's type, or nested pairs `(A, (B, C))` for
   several) and the body as a function of them. When `check` says
   something failed, the test panics with what it said, at the test's name.
   [load] makes a file with a property test use `prop` and `shape`. *)
let property (d : fn_decl) (inputs : param list) =
  let sp = d.fn_span in
  let e x = mk x sp in
  let st x = { sdesc = x; sspan = sp } in
  let bind (p : param) = { pdesc = PBind p.prm_name; pspan = p.prm_span } in
  let rec nest = function
    | [ p ] -> (p.prm_ty, bind p)
    | p :: rest ->
      let t, q = nest rest in
      ({ tdesc = TyName (tuple_name 2, [ p.prm_ty; t ]); tspan = p.prm_span }, { pdesc = PTuple [ bind p; q ]; pspan = p.prm_span })
    | [] -> invalid_arg "property"
  in
  let t, pat = nest inputs in
  let input = "prop$input" and said = "prop$failed" in
  let takes_rand = List.exists (fun p -> match p.prm_ty.tdesc with TyName ("Rand", []) -> true | _ -> false) d.fn_params in
  let rand = match List.find_opt (fun p -> match p.prm_ty.tdesc with TyName ("Rand", []) -> true | _ -> false) d.fn_params with Some p -> p.prm_name | None -> "rand" in
  let params =
    if takes_rand then d.fn_params
    else d.fn_params @ [ { prm_name = rand; prm_span = sp; prm_ty = { tdesc = TyName ("Rand", []); tspan = sp }; prm_default = None; prm_mut = false } ]
  in
  let unpack =
    match inputs with
    | [ p ] -> SLet (false, p.prm_name, p.prm_span, None, e (EVar input))
    | _ -> SLetPat (pat, e (EVar input))
  in
  let b = d.fn_body in
  let body = { stmts = st unpack :: b.stmts @ (match b.tail with Some x -> [ { sdesc = SExpr x; sspan = x.espan } ] | None -> []); tail = None; bspan = b.bspan } in
  let first = List.hd inputs and last = List.nth inputs (List.length inputs - 1) in
  let shape_sp = Span.{ first.prm_span with hi = last.prm_ty.tspan.hi } in
  let seed = e (EMethod (e (EVar rand), "int", sp, [ e (EInt 0L); e (EBin (Shl, e (EInt 1L), e (EInt 62L))) ])) in
  let names = e (EList (List.map (fun (p : param) -> e (EStr [ SPLit p.prm_name ])) inputs)) in
  let shape_of = mk (EMethod (mk (EVar "shape") shape_sp, "of", shape_sp, [])) shape_sp in
  let check = e (EMethod (e (EVar "prop"), "check", sp, [ seed; names; shape_of; e (EClosure ([ (input, Some t, sp) ], e (EBlock body))) ])) in
  let fail = { stmts = [ st (SExpr (e (ECall (e (EVar "panic"), [ e (EVar said) ])))) ]; tail = None; bspan = sp } in
  { d with
    fn_params = params;
    fn_forall = [];
    fn_body = { stmts = [ st (SLet (false, said, sp, None, check)); st (SExpr (e (EIf (e (EBin (Ne, e (EVar said), e (EStr []))), fail, None)))) ]; tail = None; bspan = b.bspan } }

(* Contracts (SPEC 4). `fn f(ps) -> R requires c1 ensures c2 { body }`
   becomes, with p the parameters:

     fn f$requires(ps) -> Str     "" when every `requires` holds, else the
                                  message of the first that does not
     fn f$ensures(ps, result: R, old$m: M...) -> Str   the same for `ensures`
     fn f(ps) -> R                { panic unless f$requires(ps) is ""; f$post(ps) }
     fn f$post(ps) -> R           { let result = f$body(ps); panic unless
                                    f$ensures(ps, result, ...) is ""; result }
     fn f$body(ps) -> R           { body }

   leaving out what a function without one kind does not need: with no
   `ensures` the body is f$post's, with no `requires` f is f$post. A direct
   call of f is lowered to the f$requires check, made at the call (so a
   failure is reported there), and a call of f$post; Lower drops the check
   when it can show the conditions hold. Every other way of reaching f (a
   function value, an interface) goes through f, which checks. A condition
   is split at its top-level `&&`s, each part checked on its own, in order.
   `old(e)` in an `ensures` is `e` as it was on entry, which only differs
   for a `mut` parameter `m`: the wrapper keeps `old$m`, its value on entry,
   and `old(e)` is read as `{ let m = old$m; e }`. *)
let rec conjuncts (c : expr) = match c.edesc with EBin (And, a, b) -> conjuncts a @ conjuncts b | _ -> [ c ]

(* The values a failed condition's message shows: the operands of its
   comparisons that are not literals, each once, those it was sure to have
   evaluated (both sides of a false `||`; not past an `&&` or a `!`, where
   it may have stopped early or a part held). *)
let contract_leaves (c : expr) =
  let rec go (e : expr) =
    match e.edesc with
    | EBin ((Eq | Ne | Lt | Le | Gt | Ge), a, b) -> operand a @ operand b
    | EBin (Or, a, b) -> go a @ go b
    | _ -> []
  and operand (e : expr) =
    match e.edesc with EInt _ | EFloat _ | EBool _ | EStr _ | EUnit -> [] | EUn (Neg, { edesc = EInt _ | EFloat _; _ }) -> [] | _ -> [ e ]
  in
  let seen = Hashtbl.create 4 in
  List.filter
    (fun (e : expr) ->
      let t = Source.one_line e.espan in
      if t = "" || Hashtbl.mem seen t || t = Source.one_line c.espan then false else (Hashtbl.replace seen t (); true))
    (go c)

(* `requires failed: TEXT (a = {a}, xs.len() = {xs.len()})` *)
let contract_message kind (c : expr) : expr =
  let leaves = contract_leaves c in
  let parts =
    [ SPLit (kind ^ " failed: " ^ Source.one_line c.espan) ]
    @ (if leaves = [] then []
       else
         SPLit " ("
         :: List.concat (List.mapi (fun i (l : expr) -> [ SPLit ((if i > 0 then ", " else "") ^ Source.one_line l.espan ^ " = "); SPExpr l ]) leaves)
         @ [ SPLit ")" ])
  in
  mk (EStr parts) c.espan

let contracts ?(plain_calls = false) (d : fn_decl) : item list =
  let sp = d.fn_span in
  let e x = mk x sp in
  let st x = { sdesc = x; sspan = sp } in
  let reqs = List.filter_map (fun (ens, c) -> if ens then None else Some c) d.fn_contracts in
  let enss = List.filter_map (fun (ens, c) -> if ens then Some c else None) d.fn_contracts in
  let method_ = (not plain_calls) && match d.fn_params with { prm_name = "self"; _ } :: _ -> true | _ -> false in
  let muts = List.filter_map (fun p -> if p.prm_mut then Some p.prm_name else None) d.fn_params in
  (* what a condition may not do *)
  List.iter
    (fun (_, c) ->
      Derive.iter_expr
        (fun (x : expr) ->
          match x.edesc with
          | ETry _ -> err "E0142" x.espan "a contract cannot use `?`: a condition is a `Bool`" ~notes:[ "match on the value instead, or test it with `is_ok()` or `is_some()`" ]
          | EMut _ -> err "E0142" x.espan "a contract cannot pass a `mut` place: a condition only computes"
          | EGroup _ | ESelect _ -> err "E0142" x.espan "a contract cannot run tasks: a condition only computes"
          | _ -> ())
        c)
    d.fn_contracts;
  List.iter
    (fun c ->
      Derive.iter_expr
        (fun (x : expr) ->
          match x.edesc with
          | ECall ({ edesc = EVar "old"; _ }, _) ->
            err "E0143" x.espan "`old` is only for an `ensures`: a `requires` is checked on entry, when nothing has changed"
          | _ -> ())
        c)
    reqs;
  (* each `old(e)` must read a `mut` parameter, and hold no other `old`;
     those it reads are kept on entry, and renaming reads `old(e)` as
     `{ let m = old$m; e }` (rename's [olds]) *)
  let olds = ref [] in
  List.iter
    (fun c ->
      Derive.iter_expr
        (fun (x : expr) ->
          match x.edesc with
          | ECall ({ edesc = EVar "old"; _ }, [ inner ]) ->
            let names = old_reads muts inner in
            let nested = ref None in
            Derive.iter_expr (fun (y : expr) -> match y.edesc with ECall ({ edesc = EVar "old"; _ }, _) when !nested = None -> nested := Some y.espan | _ -> ()) inner;
            (match !nested with
             | Some nsp -> err "E0143" nsp "`old` inside `old` means nothing more: write `old(...)` once"
             | None ->
               if names = [] then
                 err "E0143" x.espan "`old(...)` only means something for a `mut` parameter: every other parameter is the same on entry and on return"
                   ~notes:[ (if muts = [] then "this function has no `mut` parameter, so write the expression without `old`" else "write the expression without `old`, or read a `mut` parameter in it") ]);
            List.iter (fun n -> if not (List.mem n !olds) then olds := !olds @ [ n ]) names
          | ECall ({ edesc = EVar "old"; _ }, _) -> err "E0143" x.espan "`old` takes one expression: `old(xs.len())`"
          | _ -> ())
        c)
    enss;
  if enss <> [] then begin
    List.iter
      (fun p -> if p.prm_name = "result" then err "E0143" p.prm_span "a function with an `ensures` cannot have a parameter named `result`: in the `ensures`, `result` is the value it returns" ~notes:[ "rename the parameter" ])
      d.fn_params;
    let rec has_yield (b : block) =
      List.exists
        (fun s ->
          match s.sdesc with
          | SYield _ -> true
          | SWhile (_, b) | SFor (_, _, _, b) | SForPat (_, _, b) | SWhileLet (_, b) | SDefer b -> has_yield b
          | SLabelled (_, _, s) -> has_yield { stmts = [ s ]; tail = None; bspan = s.sspan }
          | _ -> false)
        b.stmts
    in
    if has_yield d.fn_body then
      err "E0144" (List.hd enss).espan "a generator cannot have an `ensures`: it hands out its values after the call has returned"
        ~notes:[ "check the values where they are read, or with `requires` what the generator is given" ]
  end;
  (* the type parameters a helper's types use, and their bounds *)
  let rec ty_names (t : ty_expr) =
    match t.tdesc with TyName (n, args) -> n :: List.concat_map ty_names args | TyFn (ps, r) -> List.concat_map ty_names (r :: ps) | TyMut t -> ty_names t | TyUnit | TyInt _ -> []
  in
  let gens_of tys =
    (* and those the bounds of those name, as `T` in `Self: Store[T]` *)
    let rec close used =
      let g = List.filter (fun n -> List.mem n used) d.fn_gen in
      let more = List.concat_map (fun (n, bs) -> if List.mem n g then List.concat_map ty_names bs else []) d.fn_bounds in
      if List.for_all (fun n -> List.mem n used) more then g else close (used @ more)
    in
    let g = close (List.concat_map ty_names tys) in
    (g, List.filter (fun (n, _) -> List.mem n g) d.fn_bounds)
  in
  let unit_ty = { tdesc = TyUnit; tspan = sp } in
  let ret = Option.value ~default:unit_ty d.fn_ret in
  let plain p = { p with prm_mut = false; prm_default = None } in
  let helper name params r body =
    let gen, bounds = gens_of (r :: List.map (fun p -> p.prm_ty) params) in
    IFn { d with fn_name = d.fn_name ^ name; fn_gen = gen; fn_bounds = bounds; fn_params = params; fn_ret = Some r; fn_body = body; fn_contracts = []; fn_deprecated = None; fn_convert = None; fn_foreign = None }
  in
  (* a call of helper [name] with the parameters, `mut` where they are *)
  let call ?(by_value = false) name extra =
    let arg p = if p.prm_mut && not by_value then e (EMut (e (EVar p.prm_name))) else e (EVar p.prm_name) in
    match d.fn_params with
    | self :: rest when method_ -> e (EMethod (e (EVar self.prm_name), d.fn_name ^ name, sp, List.map arg rest @ extra))
    | ps -> e (ECall (e (EVar (d.fn_name ^ name)), List.map arg ps @ extra))
  in
  let checks kind conds =
    let one c = st (SExpr (e (EIf (mk (EUn (Not, c)) c.espan, { stmts = [ st (SReturn (Some (contract_message kind c))) ]; tail = None; bspan = sp }, None)))) in
    { stmts = List.map one (List.concat_map conjuncts conds); tail = Some (e (EStr [])); bspan = sp }
  in
  let fail_unless msg_var check rest =
    [ st (SLet (false, msg_var, sp, None, check));
      st (SExpr (e (EIf (e (EBin (Ne, e (EVar msg_var), e (EStr []))), { stmts = [ st (SExpr (e (ECall (e (EVar "panic"), [ e (EVar msg_var) ])))) ]; tail = None; bspan = sp }, None)))) ]
    @ rest
  in
  let str_ty = { tdesc = TyName ("Str", []); tspan = sp } in
  let old_param n = let p = List.find (fun p -> p.prm_name = n) d.fn_params in { (plain p) with prm_name = "old$" ^ n } in
  if d.fn_foreign <> None then begin
    (* A foreign function has no body to wrap: it keeps its declaration,
       and gets `f$requires` and `f$ensures` alone, which Lower calls
       around each call of it. They take the parameters a call passes and
       a condition can read: not the `Foreign`, which is passed but not
       declared, not an `Out`, which has no value until C returns (it is
       in `result`), and not a callback, which is a function. *)
    let skipped p = match p.prm_ty.tdesc with TyName ("Out", _) -> Some "an `Out` parameter has no value before C writes it: read it from `result`" | TyFn _ -> Some "a callback is a function, which a condition cannot read" | _ -> None in
    List.iter
      (fun (_, c) ->
        Derive.iter_expr
          (fun (x : expr) ->
            match x.edesc with
            | EVar n -> (
              match List.find_opt (fun p -> p.prm_name = n) d.fn_params with
              | Some p -> Option.iter (fun why -> err "E0142" x.espan (Printf.sprintf "a contract cannot read `%s`: %s" n why)) (skipped p)
              | None -> ())
            | _ -> ())
          c)
      d.fn_contracts;
    let ps = List.filter (fun p -> skipped p = None) d.fn_params in
    let outs = List.filter_map (fun p -> match p.prm_ty.tdesc with TyName ("Out", [ t ]) -> Some t | _ -> None) d.fn_params in
    (* what a call gives: the result, then each `Out` (SPEC 9) *)
    let ret =
      match (d.fn_ret, outs) with
      | r, [] -> Option.value ~default:unit_ty r
      | None, [ t ] -> t
      | r, ts -> let all = Option.to_list r @ ts in { tdesc = TyName (tuple_name (List.length all), all); tspan = sp }
    in
    let requires_fn = if reqs = [] then [] else [ helper "$requires" (List.map plain ps) str_ty (checks "requires" reqs) ] in
    let ensures_fn =
      if enss = [] then []
      else
        let result = { prm_name = "result"; prm_span = sp; prm_ty = ret; prm_default = None; prm_mut = false } in
        [ helper "$ensures" (List.map plain ps @ [ result ] @ List.map old_param !olds) str_ty (checks "ensures" enss) ]
    in
    requires_fn @ ensures_fn @ [ IFn { d with fn_contracts = [] } ]
  end
  else
  let requires_fn = if reqs = [] then [] else [ helper "$requires" (List.map plain d.fn_params) str_ty (checks "requires" reqs) ] in
  let ensures_fns, post_body =
    if enss = [] then ([], d.fn_body)
    else
      let result = { prm_name = "result"; prm_span = sp; prm_ty = ret; prm_default = None; prm_mut = false } in
      let ens = helper "$ensures" (List.map plain d.fn_params @ [ result ] @ List.map old_param !olds) str_ty (checks "ensures" enss) in
      let body = helper "$body" (List.map (fun p -> { p with prm_default = None }) d.fn_params) ret d.fn_body in
      let keep = List.map (fun n -> st (SLet (false, "old$" ^ n, sp, None, e (EVar n)))) !olds in
      let wrapper =
        { stmts =
            keep
            @ [ st (SLet (false, "result", sp, None, call "$body" [])) ]
            @ fail_unless "ens$failed" (call ~by_value:true "$ensures" (e (EVar "result") :: List.map (fun n -> e (EVar ("old$" ^ n))) !olds)) [];
          tail = Some (e (EVar "result")); bspan = sp }
      in
      ([ ens; body ], wrapper)
  in
  if reqs = [] then requires_fn @ ensures_fns @ [ IFn { d with fn_body = post_body; fn_contracts = [] } ]
  else
    let post = IFn { d with fn_name = d.fn_name ^ "$post"; fn_params = List.map (fun p -> { p with prm_default = None }) d.fn_params; fn_body = post_body; fn_contracts = []; fn_deprecated = None; fn_convert = None } in
    let entry = { stmts = fail_unless "req$failed" (call ~by_value:true "$requires" []) []; tail = Some (call "$post" []); bspan = sp } in
    requires_fn @ ensures_fns @ [ post; IFn { d with fn_body = entry; fn_contracts = [] } ]

(* A table test, `test "add" for (a, b, want) in [(1, 2, 3), (2, 2, 4)] { body }`,
   becomes one test per case, named by the case's text ("add (1, 2, 3)"),
   whose body starts with `let (a, b, want) = (1, 2, 3)`. Each copy is renamed
   on its own afterwards, which gives every copy fresh expression nodes. A
   bench's value is passed to `keep`. *)
(* A module that declares a refined type with a pattern uses the standard
   library's regex module, under [regex_use], for the type's `from`. *)
let with_regex (items : item list) (uses : use_decl list) =
  match List.find_map (function IType { ty_where = Some { rf_pat = Some _; rf_span; _ }; _ } -> Some rf_span | _ -> None) items with
  | Some span when not (List.exists (fun u -> u.u_as = Some regex_use) uses) -> uses @ [ { u_path = "regex"; u_as = Some regex_use; u_span = span } ]
  | _ -> uses

let rec expand_table (it : item) : item list =
  match it with
  | IType ({ ty_where = Some r; _ } as a) -> IType a :: refined_fns a r
  | IIface ({ if_bodies = _ :: _; _ } as i) | IIface ({ if_contracts = _ :: _; _ } as i) ->
    (* a default method, `fn describe(self) -> Str { ... }` in `Shape`,
       becomes `fn Shape$describe[Self: Shape](self: Self) -> Str { ... }`:
       a type that has the other methods and not its own `describe` gets
       this one, through a bound or a `dyn Shape` *)
    let default (m, msp, ps, r) =
      Option.map
        (fun body ->
          let named n = { tdesc = TyName (n, []); tspan = msp } in
          let self = { prm_name = "self"; prm_span = msp; prm_ty = named "Self"; prm_default = None; prm_mut = List.mem m i.if_mut_self } in
          IFn
            { fn_name = i.if_name ^ "$" ^ m; fn_span = msp; fn_gen = "Self" :: i.if_gen; fn_params = self :: ps; fn_ret = r; fn_body = body;
              fn_test = None; fn_bench = false; fn_virtual = false; fn_table = None; fn_forall = []; fn_contracts = []; fn_pub = i.if_pub;
              fn_bounds = [ ("Self", [ { tdesc = TyName (i.if_name, List.map named i.if_gen); tspan = msp } ]) ];
              fn_foreign = None; fn_deprecated = None; fn_convert = None })
        (List.assoc_opt m i.if_bodies)
    in
    (* a method with contracts, `fn area(self) -> Float ensures result >=
       0.0` in `Shape`, becomes `fn Shape$area$via[Self: Shape](self: Self)
       -> Float ensures result >= 0.0 { self.area() }`, its contracts
       expanded as any function's; a call of `area` through the interface
       calls it instead (Check.iface_calls), so the interface's contracts
       hold around whichever method runs, the type's own contracts as well *)
    let via (m, msp, ps, r) =
      Option.map
        (fun cs ->
          let named n = { tdesc = TyName (n, []); tspan = msp } in
          let e x = mk x msp in
          let self = { prm_name = "self"; prm_span = msp; prm_ty = named "Self"; prm_default = None; prm_mut = List.mem m i.if_mut_self } in
          let arg p = if p.prm_mut then e (EMut (e (EVar p.prm_name))) else e (EVar p.prm_name) in
          let body = { stmts = []; tail = Some (e (EMethod (e (EVar "self"), m, msp, List.map arg ps))); bspan = msp } in
          contracts ~plain_calls:true
            { fn_name = i.if_name ^ "$" ^ m ^ "$via"; fn_span = msp; fn_gen = "Self" :: i.if_gen; fn_params = self :: ps; fn_ret = r; fn_body = body;
              fn_test = None; fn_bench = false; fn_virtual = false; fn_table = None; fn_forall = []; fn_contracts = cs; fn_pub = i.if_pub;
              fn_bounds = [ ("Self", [ { tdesc = TyName (i.if_name, List.map named i.if_gen); tspan = msp } ]) ];
              fn_foreign = None; fn_deprecated = None; fn_convert = None })
        (List.assoc_opt m i.if_contracts)
    in
    (IIface { i with if_bodies = []; if_contracts = [] } :: List.filter_map default i.if_methods) @ List.concat (List.filter_map via i.if_methods)
  | IFn ({ fn_forall = _ :: _ as inputs; fn_test = Some _; _ } as d) -> expand_table (IFn (property d inputs))
  | IFn ({ fn_contracts = _ :: _; _ } as d) -> contracts d
  | IFn ({ fn_table = Some (p, { edesc = EList cases; _ }); fn_test = Some base; _ } as d) ->
    List.mapi
      (fun i (c : expr) ->
        let text = Source.one_line c.espan in
        let name = if base = "" then text else base ^ " " ^ text in
        let unpack = { sdesc = SLetPat (p, c); sspan = c.espan } in
        IFn
          { d with
            fn_name = Printf.sprintf "%s/%d" d.fn_name i;
            fn_test = Some name;
            fn_table = Some (p, c); (* the one case this copy runs, for the checker's notes *)
            fn_body = { d.fn_body with stmts = unpack :: d.fn_body.stmts } })
      cases
  | IFn ({ fn_bench = true; fn_body = { tail = Some e; _ }; _ } as d) ->
    (* a benchmark's value is kept, so the work that made it is not optimized away *)
    let keep = mk (ECall (mk (EVar "keep") e.espan, [ e ])) e.espan in
    [ IFn { d with fn_body = { d.fn_body with tail = Some keep } } ]
  | _ -> [ it ]

(* An alias may not take a name another item of its module or a built-in
   type has. *)
let builtin_type_names =
  [ "Int"; "Int8"; "Int16"; "Int32"; "Int64"; "UInt8"; "UInt16"; "UInt32"; "UInt64"; "Float"; "Float32"; "Bool"; "Str"; "Bytes"; "List"; "Map"; "Array"; "Simd"; "Option"; "Result"; "IoError"; "Chan"; "Atomic"; "Shared"; "Root"; "Net";
    "Fs"; "Listen"; "Listener"; "Conn"; "Env"; "Exec"; "Foreign"; "Revoker"; "Signals"; "UdpConn"; "UdpListener"; "UdpPeer"; "Stdout"; "Stderr"; "Stdin"; "Clock"; "Rand"; "Handle"; "Out"; "Kept" ]

let check_aliases (m : modinfo) =
  List.iter
    (function
      | IType a as it ->
        if List.mem a.ty_name builtin_type_names then
          err "E0106" a.ty_span (Printf.sprintf "`%s` is a built-in type; name the alias something else" a.ty_name)
        else if List.exists (fun i -> i != it && (not (is_method i)) && item_name i = a.ty_name) m.mitems then
          err "E0106" a.ty_span (Printf.sprintf "type `%s` is defined more than once" a.ty_name)
      | _ -> ())
    m.mitems

(* The modules found, by key, each with the name the program shows it by.
   When several have one name, the plain name goes to the program's own,
   else to the package of that name, else to the only one that is not the
   standard library's; the others are `std/NAME` and `PKG/NAME`. *)
let display_names (mods : (string, modinfo) Hashtbl.t) : (string, modinfo) Hashtbl.t =
  let named = Hashtbl.create 8 in
  Hashtbl.iter
    (fun key (m : modinfo) ->
      let same = Hashtbl.fold (fun k (o : modinfo) acc -> if o.mname = m.mname then (k, o) :: acc else acc) mods [] in
      let others = List.filter (fun (_, o) -> not (is_std o)) same in
      let first p = List.find_opt (fun (_, o) -> p o) others in
      let plain =
        match (same, first (fun o -> o.mpkg = None), first (fun o -> o.mmain)) with
        | [ _ ], _, _ -> Some key
        | _, Some (k, _), _ | _, None, Some (k, _) -> Some k
        | _ -> ( match others with [ (k, _) ] -> Some k | _ -> None)
      in
      let mname =
        if plain = Some key then m.mname
        else if is_std m then "std/" ^ m.mname
        else match m.mpkg with Some p -> p ^ "/" ^ m.mname | None -> m.mname
      in
      Hashtbl.replace named key { m with mname })
    mods;
  named

(* ---------- entry point ---------- *)

(* The root and directory the main file at [path] is loaded from. A file
   with no `main` cannot be a program, only a module, so in a subdirectory
   of a package (a limen.toml above it, not beside it) `check` and `test`
   load it as the package does: from the root, the directory of that
   limen.toml, with `util` its directory. `use util/more` and a plain
   `use` then find what they find when the program loads it. Otherwise the
   main file is its own root. *)
let main_place path (items : item list) =
  let d = Filename.dirname path in
  let plain = (d, "") in
  if List.exists (function IFn { fn_name = "main"; fn_test = None; _ } -> true | _ -> false) items then plain
  else
    match Package.find path with
    | None -> plain
    | Some toml ->
      let t = Filename.dirname toml in
      if t = d then plain
      else
        (* up from the file's directory to the root, one name at a time,
           taking the same steps on the path as written *)
        let rec up a d rel =
          if a = t then Some (d, String.concat "/" rel)
          else
            let parent = Filename.dirname a in
            if parent = a then None
            else
              let b = Filename.basename a in
              let d =
                if d = "." then ".."
                else if Filename.basename d = b then Filename.dirname d
                else Filename.concat d ".."
              in
              up parent d (b :: rel)
        in
        let a = if d = "." then Sys.getcwd () else if Filename.is_relative d then Filename.concat (Sys.getcwd ()) d else d in
        Option.value ~default:plain (up a d [])


(* Load the main file at [path] (whose text is [src]) and every module it uses.
   Returns the flat program, or the diagnostics. *)
let load ?cache:c ?(deps : Package.dep list = []) ?root ?roots path src : item list * Diag.t list =
  errors := [];
  load_warnings := [];
  cache := c;
  (* without one (the editor, the agent server), the limen.toml around the
     file decides, as in a build; finding it fetches nothing *)
  main_root :=
    (match root with
     | Some r -> r
     | None -> ( match Package.find path with Some toml -> Filename.dirname toml | None -> Filename.dirname path));
  (embed_roots :=
     match roots with
     | Some rs -> rs
     | None -> (
       (* the same for the embed roots: a limen.toml that cannot be read declares none *)
       match Package.find path with
       | Some toml -> (
         try
           let p = Package.parse toml (In_channel.with_open_bin toml In_channel.input_all) in
           List.map (fun (r, full, _) -> (r, full)) p.embed_roots
         with _ -> [])
       | None -> []));
  packages := deps;
  dep_dirs := List.map (fun (d : Package.dep) -> (d.dname, d.dir)) deps;
  embedded := [];
  embed_digests := [];
  Hashtbl.reset cyclic;
  alias_uses := [];
  module_pkg := [];
  std_loaded := [];
  (* modules by key: the standard library's by "<std>" ^ name, the others
     by their file (through any links) and name, so a file is one module
     however many packages hold it, and each package has its own `util` *)
  let mods : (string, modinfo) Hashtbl.t = Hashtbl.create 8 in
  (* what each `use` means: (the file that says it, the name) -> the key *)
  let resolved : (string * string, string) Hashtbl.t = Hashtbl.create 8 in
  let warned : (string * string, unit) Hashtbl.t = Hashtbl.create 4 in
  let std_key name = "<std>" ^ name in
  let file_key p name = (try Unix.realpath p with Unix.Unix_error _ -> p) ^ "\000" ^ name in
  (* the main file's examples in comments are tests of it *)
  match (let f = parse path src in { f with items = f.items @ examples path src f.items }) with
  | exception Diag.Fatal d -> ([], [ d ])
  | f -> (
    let mroot, mdir = main_place path f.items in
    (* a property test calls `prop.check` with `shape.of()`: the file uses both *)
    let uses =
      if not (List.exists (function IFn { fn_forall = _ :: _; _ } -> true | _ -> false) f.items) then f.uses
      else
        let span = List.find_map (function IFn { fn_forall = p :: _; _ } -> Some p.prm_span | _ -> None) f.items |> Option.get in
        f.uses
        @ List.filter_map
            (fun m -> if List.exists (fun u -> use_name u = m) f.uses then None else Some { u_path = m; u_as = None; u_span = span })
            [ "prop"; "shape" ]
    in
    let main = { mname = ""; mfile = path; mitems = f.items; muses = with_regex f.items uses; mroot; mdir; mpkg = None; mmain = false } in
    let rec visit (m : modinfo) =
      let dir = if is_std m then "" else Filename.dirname m.mfile in
      (* two uses that give one name to two modules *)
      ignore
        (List.fold_left
           (fun seen (u : use_decl) ->
             let n = use_name u in
             (match List.assoc_opt n seen with
              | Some p when p <> u.u_path ->
                err "E0407" u.u_span (Printf.sprintf "`%s` already names module `%s` in this file" n p)
                  ~notes:[ Printf.sprintf "give one of them another name with `as`: `use %s as other`" u.u_path ]
              | _ -> ());
             if List.mem_assoc n seen then seen else (n, u.u_path) :: seen)
           [] m.muses);
      List.iter
        (fun (u : use_decl) ->
          let name = use_name u and path = u.u_path and sp = u.u_span in
          (* the standard library uses only itself *)
          let found =
            if Hashtbl.mem resolved (m.mfile, name) then None
            else if is_std m then
              Some
                (match List.assoc_opt path !std_modules with
                 | Some src -> Some { at = "<std>/" ^ path ^ ".lmn"; rel = path; text = Some src; dep = false; undeclared = false }
                 | None -> None)
            else Some (find_module ~deps ~pkg:m.mpkg ~from:m.mfile ~root:m.mroot ~rel:m.mdir dir path)
          in
          match found with
          | None -> ()
          | Some None ->
              if String.contains path '/' then
                err "E0401" sp (Printf.sprintf "cannot find module `%s`" path)
                  ~notes:[ Printf.sprintf "a path with `/` is a file of the package, from its root: looked for %s" (Filename.concat m.mroot (path ^ ".lmn")) ]
              else
              err "E0401" sp (Printf.sprintf "cannot find module `%s`" path)
                ~notes:
                  (Printf.sprintf "looked for %s%s, the dependencies in limen.toml and the standard library" (Filename.concat dir (path ^ ".lmn"))
                     (if m.mroot <> "" && m.mroot <> dir then ", " ^ Filename.concat m.mroot (path ^ ".lmn") else "")
                  :: brought ~deps path)
          | Some (Some { at = p; text = None; _ }) -> err "E0401" sp (Printf.sprintf "cannot read module `%s` at %s" path p)
          | Some (Some { at = p; rel; text = Some src; dep = from_dep; undeclared }) ->
              (match m.mpkg with
               | Some pkg when undeclared && not (Hashtbl.mem warned (pkg, path)) ->
                 Hashtbl.replace warned (pkg, path) ();
                 let toml = Filename.concat (Option.value ~default:"" (List.assoc_opt pkg !dep_dirs)) "limen.toml" in
                 err "E0401" sp
                   (Printf.sprintf "package `%s` uses `%s`, which its own limen.toml does not list" pkg path)
                   ~notes:
                     [ Printf.sprintf "a package uses only what its own limen.toml lists, even when the program lists it too: add `%s` to [dependencies] in %s" path toml ]
               | _ -> ());
              let std = String.starts_with ~prefix:"<std>" p in
              let key = if std then std_key path else file_key p rel in
              Hashtbl.replace resolved (m.mfile, name) key;
              if not (Hashtbl.mem mods key) then begin
              let f = parse p src in
              (* tests and main belong to the program being run, not its modules *)
              let items = List.filter (function IFn { fn_test = Some _; _ } -> false | _ -> true) f.items in
              let mpkg = if from_dep then Some path else if std then None else m.mpkg in
              let mroot = if std then "" else if from_dep then Filename.dirname p else m.mroot in
              let mdir = if std || from_dep then "" else match Filename.dirname rel with "." -> "" | d -> d in
              let mi = { mname = rel; mfile = p; mitems = items; muses = with_regex items f.uses; mroot; mdir; mpkg; mmain = from_dep } in
              Hashtbl.replace mods key mi;
              visit mi
              end)
        m.muses
    in
    let parsed = !parse_count in
    match visit main with
    | exception Diag.Fatal d -> ([], [ d ])
    | () ->
      Phase.mark "parse" ~note:(Printf.sprintf "%d files" (!parse_count - parsed + 1));
      if !errors <> [] then ([], List.rev !errors)
      else begin
        let named = display_names mods in
        (* each module sees the modules it uses by the names it uses them by *)
        let view (m : modinfo) =
          let v : (string, modinfo) Hashtbl.t = Hashtbl.create 8 in
          List.iter
            (fun u ->
              let name = use_name u in
              match Option.bind (Hashtbl.find_opt resolved (m.mfile, name)) (Hashtbl.find_opt named) with
              | Some u -> Hashtbl.replace v name u
              | None -> ())
            m.muses;
          v
        in
        let all = main :: List.sort (fun a b -> compare a.mname b.mname) (List.of_seq (Hashtbl.to_seq_values named)) in
        module_pkg := List.filter_map (fun m -> Option.map (fun p -> (m.mname, p)) m.mpkg) all;
        Check.outside := List.map fst !module_pkg;
        std_loaded := List.filter_map (fun m -> if is_std m then Some (m.mname, std_name m) else None) all;
        let items =
          List.concat_map
            (fun m ->
              let own = own_items m.mitems in
              let mods = view m in
              check_aliases m;
              List.concat_map
                (fun it ->
                  (* the copies of a table test share their body until renaming makes each its own *)
                  let fresh = match it with IFn { fn_table = Some _; _ } | IFn { fn_contracts = _ :: _; _ } -> true | _ -> false in
                  List.map (rename_item ~fresh mods m own) (expand_table it))
                m.mitems)
            (List.rev all)
        in
        (* methods promoted through struct embedding, so interfaces see them *)
        if !errors <> [] then ([], List.rev !errors)
        else
          (* what the `@derive`s ask for, before the forwarders: a derived
             method is promoted like any other *)
          let shape = List.find_map (fun m -> if is_std m && std_name m = "shape" then Some m.mname else None) all in
          let items = items @ Deriving.written ?shape items in
          let items = items @ Embed.forwarders items in
          Phase.mark "rename";
          (items, List.rev !load_warnings)
      end)

(* Who calls C: (dependency, libraries) for each dependency whose modules
   declare foreign blocks, from the module each declaration came from. *)
let c_users (items : item list) : (string * string list) list =
  List.fold_left
    (fun acc it ->
      match it with
      | IFn { fn_name; fn_foreign = Some fo; _ } -> (
        match String.index_opt fn_name '.' with
        | Some k -> (
          match List.assoc_opt (String.sub fn_name 0 k) !module_pkg with
          | Some dep ->
            let libs = Option.value ~default:[] (List.assoc_opt dep acc) in
            if List.mem fo.flib libs then acc else (dep, libs @ [ fo.flib ]) :: List.remove_assoc dep acc
          | None -> acc)
        | None -> acc)
      | _ -> acc)
    [] items

(* Load a program with the limen.toml around it (if any), then type-check it
   and enforce the capabilities of each standard library module and each
   dependency. *)
let load_and_check path src : item list * Diag.t list * Check.fn_info list =
  Phase.start ();
  match Package.load path with
  | Error d -> ([], [ d ], [])
  | Ok pkg -> (
    Phase.mark "manifest";
    let deps = match pkg with Some p -> p.deps | None -> [] in
    let root = match pkg with Some p -> Filename.dirname p.file | None -> Filename.dirname path in
    let roots = match pkg with Some p -> List.map (fun (r, full, _) -> (r, full)) p.embed_roots | None -> [] in
    match load ~deps ~root ~roots path src with
    | [], (_ :: _ as ds) -> ([], ds, [])
    | items, loading ->
      let ds, infos = Check.check_program items in
      (* `json.encode` and `json.decode`, and yaml's, get their conversions
         written once the types are known, and the program is checked again
         with them *)
      let items, ds, infos =
        let loaded name = Option.map fst (List.find_opt (fun (_, std) -> std = name) !std_loaded) in
        (* the modules that read rows into structs, in this order *)
        let rows = List.filter_map loaded [ "sql"; "postgres" ] in
        let yaml = loaded "yaml" in
        let toml = loaded "toml" in
        let proto = loaded "protobuf" in
        let grpc = loaded "grpc" in
        let shape = loaded "shape" in
        (* the `@encode` and `@decode` functions, checked once the program has *)
        match if Diag.errors ds = [] then Derive.conversions items else (Hashtbl.create 1, []) with
        | _, (_ :: _ as errs) -> (items, errs @ ds, infos)
        | convs, [] -> (
        match loaded "json" with
        | json when Diag.errors ds = [] -> (
          let expanded = Derive.expand ?json ?yaml ?toml ~rows ?proto ?grpc ?shape ~convs items in
          Phase.mark "derive";
          match expanded with
          | None -> (items, ds, infos)
          | Some (items, (_ :: _ as errs)) -> (items, errs @ ds, infos)
          | Some (items, []) ->
            Phase.check_name := "recheck";
            let ds, infos = Fun.protect ~finally:(fun () -> Phase.check_name := "check") (fun () -> Check.check_program items) in
            (items, ds, infos))
        | _ -> (items, ds, infos))
      in
      (* standard library modules are checked against src/std/limen.toml,
         with or without a limen.toml of the program's own *)
      let warnings = Diag.warnings ds in
      let ds = Diag.errors ds in
      let ds = if ds = [] then Package.enforce ~std:true (Lazy.force Package.std_manifest) !std_loaded infos else ds in
      let ds = match pkg with Some p when ds = [] -> Package.enforce p !module_pkg infos | _ -> ds in
      let ds =
        match pkg with
        | Some p when ds = [] -> Package.check_foreign_lock p (c_users items)
        | _ -> ds
      in
      Phase.mark "caps";
      (items, ds @ loading @ warnings, infos))
