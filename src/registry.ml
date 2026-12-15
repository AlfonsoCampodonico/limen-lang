(* The package index: a searchable list of git URLs and tags, with the
   capabilities each package needs. Nothing is hosted: an entry points at a
   tag of a git repository, and `limen add` fetches it from there like any
   git dependency.

     [[package]]
     name = "color"
     git = "https://example.com/color.git"
     tag = "v1.2.0"
     commit = "8d022128f5f177019f1e6aed46f75c93c90815f1"
     description = "Colors for terminal output"
     caps = ["stdout"]

   One [[package]] table per version. `commit` is what the tag pointed at
   when the entry was written, so a tag moved since is caught. `caps` are
   written as in limen.toml, plus "foreign" for a package that calls C.

   The index is the git repository [default_index], cloned on each use.
   LIMEN_INDEX names another: a git URL, a directory (every .toml file at its
   top), or one file. A git index is fetched over the network only by
   `limen search` and `limen add`, which say so on stderr. *)

open Printf

type entry = { name : string; git : string; tag : string; commit : string; description : string; caps : string list }

exception Failed of string

let fail fmt = ksprintf (fun m -> raise (Failed m)) fmt

let default_index = "https://github.com/AlfonsoCampodonico/limen-index.git"

let help = "set LIMEN_INDEX to a package index: a git URL, or a directory or file of [[package]] entries"

let name_ok n =
  n <> "" && (match n.[0] with 'a' .. 'z' | '_' -> true | _ -> false)
  && String.for_all (function 'a' .. 'z' | '0' .. '9' | '_' -> true | _ -> false) n

let where (sp : Span.t) = let l, _ = Source.line_col sp.file sp.lo in sprintf "%s:%d" sp.file l

(* ---------- reading the index ---------- *)

(* A field this compiler does not know is skipped, so that an index can have
   new ones. *)
let parse_index file src : entry list =
  let bad sp m = raise (Package.Bad (sp, m)) in
  let entries =
    List.map
      (fun (tb : Package.table) ->
        if not (tb.tarray && tb.tname = "package") then bad tb.tspan "an index holds only [[package]] tables, one for each version of a package";
        let get k = List.find_map (fun (k', v, sp) -> if k' = k then Some (v, sp) else None) tb.keys in
        let str k =
          match get k with
          | Some (Package.VStr s, _) -> s
          | Some (_, sp) -> bad sp (sprintf "`%s` is a string" k)
          | None -> bad tb.tspan (sprintf "this entry has no `%s`" k)
        in
        let name = str "name" and git = str "git" and tag = str "tag" and commit = str "commit" in
        let sp k = match get k with Some (_, sp) -> sp | None -> tb.tspan in
        if not (name_ok name) then bad (sp "name") "a package name is lowercase letters, digits and `_`, as a module name";
        if not (Package.git_url_ok git) then bad (sp "git") "`git` must be an https://, http://, ssh://, git:// or file:// URL, or user@host:path";
        if not (Package.tag_ok tag) then bad (sp "tag") "bad tag";
        if not (Package.commit_ok commit) then bad (sp "commit") "`commit` is the commit the tag points at, in lowercase hex";
        let description = match get "description" with None -> "" | Some _ -> str "description" in
        let caps =
          match get "caps" with
          | None -> []
          | Some (Package.VArr cs, sp) ->
            List.iter
              (fun c ->
                if not (List.mem c (Package.cap_grants @ [ "foreign" ])) then
                  bad sp (sprintf "unknown capability `%s`; use %s or foreign" c (String.concat ", " Package.cap_grants)))
              cs;
            cs
          | Some (_, sp) -> bad sp "`caps` is a list of strings"
        in
        ({ name; git; tag; commit; description; caps }, tb.tspan))
      (Package.read file src)
  in
  List.iteri
    (fun i (e, sp) ->
      if List.exists (fun (e', _) -> e'.name = e.name && e'.tag = e.tag) (List.filteri (fun j _ -> j < i) entries) then
        bad sp (sprintf "%s %s is in the index twice" e.name e.tag))
    entries;
  List.map fst entries

(* [files] are (path to read, name to show in errors). *)
let read_files files =
  List.concat_map
    (fun (path, shown) ->
      let src = try In_channel.with_open_bin path In_channel.input_all with Sys_error m -> fail "cannot read the package index: %s" m in
      try parse_index shown src with Package.Bad (sp, m) -> fail "%s: %s" (where sp) m)
    files

let toml_files dir =
  List.filter (fun f -> Filename.check_suffix f ".toml") (List.sort compare (Array.to_list (Sys.readdir dir)))

let load () : entry list =
  let loc, default =
    match Sys.getenv_opt "LIMEN_INDEX" with
    | Some loc when String.trim loc <> "" -> (loc, false)
    | _ -> (default_index, true)
  in
  if Sys.file_exists loc then
    if Sys.is_directory loc then begin
      let fs = toml_files loc in
      if fs = [] then fail "the package index %s has no .toml files" loc;
      read_files (List.map (fun f -> (Filename.concat loc f, Filename.concat loc f)) fs)
    end
    else read_files [ (loc, loc) ]
  else if Package.git_url_ok loc then begin
    let tmp = Filename.concat (Filename.get_temp_dir_name ()) (sprintf "limen-index-%d-%d" (Unix.getpid ()) (Random.bits ())) in
    prerr_endline ("limen: fetching the package index from " ^ loc);
    Fun.protect
      ~finally:(fun () -> try Package.rm_rf tmp with _ -> ())
      (fun () ->
        (try ignore (Package.git [ "clone"; "--quiet"; "--depth"; "1"; "--"; loc; tmp ])
         with Package.Fetch m ->
           fail "cannot reach the package index at %s: %s%s" loc m
             (if default then "; to use another index, " ^ help else ""));
        let fs = toml_files tmp in
        if fs = [] then fail "the package index at %s has no .toml files at its top" loc;
        read_files (List.map (fun f -> (Filename.concat tmp f, loc ^ " " ^ f)) fs))
  end
  else fail "LIMEN_INDEX is `%s`, which is neither a directory, a file nor a git URL; %s" loc help

(* ---------- versions ---------- *)

(* The versions of [name], newest first. *)
let versions entries name = List.sort (fun a b -> Versions.compare_tags b.tag a.tag) (List.filter (fun e -> e.name = name) entries)

let caps_text caps =
  let plain = List.filter (( <> ) "foreign") caps in
  match (plain, List.mem "foreign" caps) with
  | [], false -> "none (pure)"
  | [], true -> "none, but it calls C"
  | cs, false -> String.concat ", " cs
  | cs, true -> String.concat ", " cs ^ ", and it calls C"

(* ---------- limen search ---------- *)

let search words =
  let entries = load () in
  let words = List.map String.lowercase_ascii words in
  let names = List.sort_uniq compare (List.map (fun e -> e.name) entries) in
  let found =
    List.filter_map
      (fun n ->
        let all = versions entries n in
        let latest = List.hd all in
        let text = String.lowercase_ascii (n ^ " " ^ latest.description) in
        if List.for_all (fun w -> Interp_util.find_sub text w 0 <> None) words then Some (latest, List.tl all) else None)
      names
  in
  if found = [] then print_endline (if words = [] then "the index is empty" else "no package matches " ^ String.concat " " words)
  else
    List.iter
      (fun (e, older) ->
        printf "%s %s%s\n" e.name e.tag (if e.description = "" then "" else ": " ^ e.description);
        printf "  caps: %s\n" (caps_text e.caps);
        if older <> [] then printf "  older: %s\n" (String.concat ", " (List.map (fun e -> e.tag) older)))
      found

(* ---------- what a package uses ---------- *)

(* Check package [name], one of [deps], as a dependency of an empty program
   that uses it and lists all of [deps]. Returns the program, its functions'
   capabilities, and what the load warned of. *)
let examine (deps : Package.dep list) name =
  let main = Filename.concat (Filename.concat (Filename.get_temp_dir_name ()) (sprintf "limen-package-%d" (Unix.getpid ()))) "main.lmn" in
  let src = sprintf "use %s\n\nfn main(root: Root) {\n}\n" name in
  let failed ds = fail "`%s` does not check:\n%s" name (String.concat "" (List.map Diag.render ds)) in
  let deps = List.map (fun (d : Package.dep) -> { d with listed = true }) deps in
  match Modules.load ~deps ~root:(Filename.dirname main) main src with
  | [], (_ :: _ as ds) -> failed ds
  | items, warnings ->
    let ds, infos = Check.check_program items in
    let ds = Diag.errors ds in
    let ds =
      if ds = [] then Package.enforce ~std:true (Lazy.force Package.std_manifest) !Modules.std_loaded infos else ds
    in
    if ds <> [] then failed ds;
    (items, infos, warnings)

(* The modules of the program [examine] loaded that belong to [name]. *)
let modules_of name = List.filter (fun (_, p) -> p = name) !Modules.module_pkg

let in_package mine (i : Check.fn_info) =
  match String.index_opt i.name '.' with Some k -> List.mem_assoc (String.sub i.name 0 k) mine | None -> false

(* The capabilities the package's functions take, written as in limen.toml,
   plus "foreign" when it calls C. *)
let caps_used mine (infos : Check.fn_info list) =
  let infos = List.filter (in_package mine) infos in
  (match List.find_opt (fun (i : Check.fn_info) -> List.mem Types.Root i.caps) infos with
   | Some i -> fail "`%s` takes Root, which no dependency can be given" i.name
   | None -> ());
  let caps = List.concat_map (fun (i : Check.fn_info) -> i.caps) infos in
  let first = List.concat_map (fun c -> if c = Types.Conn then [] else match Package.grant_of c with g :: _ -> [ g ] | [] -> []) caps in
  (* Conn comes with either net or listen *)
  let first = if List.mem Types.Conn caps && not (List.mem "net" first || List.mem "listen" first) then "net" :: first else first in
  List.filter (fun g -> List.mem g first) (Package.cap_grants @ [ "foreign" ])

let quote s =
  let b = Buffer.create (String.length s + 2) in
  Buffer.add_char b '"';
  String.iter (function '"' -> Buffer.add_string b "\\\"" | '\\' -> Buffer.add_string b "\\\\" | '\n' -> Buffer.add_string b "\\n" | c -> Buffer.add_char b c) s;
  Buffer.add_char b '"';
  Buffer.contents b

let list l = "[" ^ String.concat ", " (List.map quote l) ^ "]"

(* ---------- limen index entry ---------- *)

let entry dir =
  let dir = try Unix.realpath dir with Unix.Unix_error _ -> fail "no such directory %s" dir in
  let git args = Package.git ([ "-C"; dir ] @ args) in
  let top =
    try Unix.realpath (git [ "rev-parse"; "--show-toplevel" ])
    with Package.Fetch _ | Unix.Unix_error _ -> fail "%s is not in a git repository; an index entry is a tag of a git repository" dir
  in
  if top <> dir then fail "run this at the top of the repository (%s): a git dependency is the whole repository" top;
  let toml = Filename.concat dir "limen.toml" in
  let package_key k =
    if not (Sys.file_exists toml) then None
    else
      let src = In_channel.with_open_bin toml In_channel.input_all in
      match Package.read toml src with
      | exception Package.Bad (sp, m) -> fail "%s: %s" (where sp) m
      | tables ->
        List.find_map
          (fun (t : Package.table) ->
            if t.tname <> "package" then None else List.find_map (fun (k', v, _) -> match v with Package.VStr s when k' = k -> Some s | _ -> None) t.keys)
          tables
  in
  let name = match package_key "name" with Some n -> n | None -> Filename.basename dir in
  if not (name_ok name) then fail "`%s` cannot be a package name: use lowercase letters, digits and `_` ([package] name in limen.toml)" name;
  let file = Filename.concat dir (name ^ ".lmn") in
  if not (Sys.file_exists file) then fail "there is no %s.lmn in %s: a package is a directory holding NAME.lmn" name dir;
  if git [ "status"; "--porcelain"; "--untracked-files=no" ] <> "" then
    fail "%s has uncommitted changes; commit them and tag the commit, so the entry describes what is in the tag" dir;
  let tag =
    try git [ "describe"; "--tags"; "--exact-match"; "HEAD" ]
    with Package.Fetch _ -> fail "the current commit has no tag; tag this version first, for example `git tag v1.0.0`"
  in
  let commit = git [ "rev-parse"; "HEAD" ] in
  let url = try git [ "remote"; "get-url"; "origin" ] with Package.Fetch _ -> "" in
  let url = if url <> "" && url.[0] = '/' then "file://" ^ url else url in
  let url = if Package.git_url_ok url then url else "" in
  (* its own dependencies, as its limen.toml lists them *)
  let deps = match Package.load file with Ok (Some p) -> p.deps | Ok None -> [] | Error d -> fail "%s" (Diag.render d) in
  List.iter
    (fun (d : Package.dep) ->
      let real p = try Unix.realpath p with Unix.Unix_error _ -> p in
      if d.source = Package.Path && not (String.starts_with ~prefix:(dir ^ "/") (real d.dir ^ "/")) then
        fail "its dependency `%s` is at %s, outside the repository, where nobody who fetches it with git has it: give it as `git`, with a `tag`" d.dname d.dir)
    deps;
  let needs = List.filter_map (fun (d : Package.dep) -> if d.listed then Some d.dname else None) deps in
  let self = { Package.dname = name; dir; caps = []; dspan = Span.dummy; source = Package.Path; listed = true; by = []; needs } in
  let _, infos, warnings = examine (self :: List.filter (fun (d : Package.dep) -> d.dname <> name) deps) name in
  (match List.find_opt (fun (d : Diag.t) -> d.code = "W0005") warnings with
   | Some d -> fail "%s%s" d.message (String.concat "" (List.map (fun n -> "\n" ^ n) d.notes))
   | None -> ());
  let caps = caps_used (modules_of name) infos in
  print_endline "[[package]]";
  printf "name = %s\n" (quote name);
  if url = "" then print_endline "# no git remote named origin: put the repository's public URL here";
  printf "git = %s\n" (quote url);
  printf "tag = %s\n" (quote tag);
  printf "commit = %s\n" (quote commit);
  printf "description = %s\n" (quote (Option.value ~default:"" (package_key "description")));
  printf "caps = %s\n" (list caps);
  prerr_endline "limen: to publish this version, add the entry above to the package index, for example in a pull request to its repository"

(* ---------- limen add ---------- *)

(* [line] added at the end of table [\[table\]] of limen.toml's text. *)
let insert_line table old line =
  let header = "[" ^ table ^ "]" in
  if String.trim old = "" then header ^ "\n" ^ line ^ "\n"
  else
    let lines = Array.of_list (String.split_on_char '\n' old) in
    let n = Array.length lines in
    let is_header i = let t = String.trim lines.(i) in t <> "" && t.[0] = '[' in
    let rec find i = if i >= n then None else if String.starts_with ~prefix:header (String.trim lines.(i)) then Some i else find (i + 1) in
    match find 0 with
    | None -> old ^ (if String.ends_with ~suffix:"\n" old then "" else "\n") ^ "\n" ^ header ^ "\n" ^ line ^ "\n"
    | Some h ->
      let rec next i = if i >= n || is_header i then i else next (i + 1) in
      let j = ref (next (h + 1)) in
      while !j - 1 > h && String.trim lines.(!j - 1) = "" do decr j done;
      let before = Array.to_list (Array.sub lines 0 !j) and after = Array.to_list (Array.sub lines !j (n - !j)) in
      String.concat "\n" (before @ [ line ] @ after)

(* limen.toml's text without the bytes of [sp], a key and its value, and the
   rest of its line. *)
let remove_line old (sp : Span.t) =
  let stop = match String.index_from_opt old (min sp.hi (String.length old)) '\n' with Some i -> i + 1 | None -> String.length old in
  String.sub old 0 sp.lo ^ String.sub old stop (String.length old - stop)

let add spec =
  let name, version =
    match String.index_opt spec '@' with
    | Some i -> (String.sub spec 0 i, Some (String.sub spec (i + 1) (String.length spec - i - 1)))
    | None -> (spec, None)
  in
  let entries = load () in
  let all = versions entries name in
  if all = [] then fail "the index has no package named `%s`; try `limen search %s`" name name;
  let e =
    match version with
    | None -> List.hd all
    | Some v -> (
      match List.find_opt (fun e -> e.tag = v || e.tag = "v" ^ v) all with
      | Some e -> e
      | None -> fail "the index has no version %s of `%s`; it has %s" v name (String.concat ", " (List.map (fun e -> e.tag) all)))
  in
  (* the program's limen.toml: the nearest one, or a new one here *)
  let here = Filename.concat (Sys.getcwd ()) "main.lmn" in
  let toml = match Package.find here with Some p -> p | None -> Filename.concat (Sys.getcwd ()) "limen.toml" in
  let old = if Sys.file_exists toml then In_channel.with_open_bin toml In_channel.input_all else "" in
  let pkg =
    if old = "" then None
    else match Package.load here with Ok p -> p | Error d -> fail "%s" (Diag.render d)
  in
  let existing = match pkg with Some p -> p.deps | None -> [] in
  if List.exists (fun (d : Package.dep) -> d.dname = name && d.listed) existing then
    fail "`%s` is already a dependency in %s; to change its version, edit its tag there" name toml;
  (* the tag must still point where it did when the package was indexed *)
  let commit = try Package.fetch name e.git (Package.Tag e.tag) with Package.Fetch m -> fail "cannot fetch `%s` from %s: %s" name e.git m in
  if not (String.starts_with ~prefix:e.commit commit) then
    fail
      "tag %s of %s now points at commit %s, but the index recorded %s: the tag was moved after the package was indexed. Not adding it; ask its author or the index which commit is right"
      e.tag e.git commit e.commit;
  let dir = Package.commit_dir e.git commit in
  let caps = List.filter (( <> ) "foreign") e.caps and calls_c = List.mem "foreign" e.caps in
  let line = sprintf "%s = { git = %s, tag = %s, caps = %s }" name (quote e.git) (quote e.tag) (list caps) in
  (* a package others brought until now has its caps on its own line *)
  let old =
    match Option.bind pkg (fun (p : Package.t) -> List.find_opt (fun (n, _, _) -> n = name) p.pkg_caps) with
    | Some (_, _, sp) -> remove_line old sp
    | None -> old
  in
  let text = insert_line "dependencies" old line in
  (* the packages of the program with it in, at the versions it will get *)
  let locked = { Package.lname = name; lurl = e.git; lrev = Package.rev_text (Package.Tag e.tag); lcommit = commit; lhash = Package.content_hash dir } in
  let with_it text =
    match Package.resolve ~known:[ locked ] (Package.parse toml text) with
    | exception Package.Bad (sp, m) -> fail "could not add `%s` to %s: %s: %s" name toml (where sp) m
    | exception Package.Lock_error (code, sp, m, notes) -> fail "could not add `%s`:\n%s" name (Diag.render (Diag.make ~notes code sp m))
    | p -> p.deps
  in
  let deps = with_it text in
  let got = List.find (fun (d : Package.dep) -> d.dname = name) deps in
  let items, infos, _ = examine (List.map (fun (d : Package.dep) -> if d.dname = name then { d with dir } else d) deps) name in
  let mine = modules_of name in
  (* the package at that tag may use no more than the index lists: the same
     check as for any dependency, with exactly those caps *)
  let dep = { got with caps } in
  let as_listed = { Package.pname = ""; file = toml; deps = [ dep ]; grants = []; trust = (if calls_c then [ name ] else []); embed_roots = []; pkg_caps = [] } in
  (match Package.enforce as_listed mine infos with
   | [] -> ()
   | d :: _ ->
     let extra = List.filter (fun c -> not (List.mem c e.caps)) (try caps_used mine infos with Failed _ -> []) in
     fail "`%s` %s %s, which the index does not list (it lists %s). The index entry does not match the code at that tag, so it was not added"
       name e.tag
       (if extra = [] then "fails the capability check: " ^ d.message else "uses " ^ String.concat ", " extra)
       (if e.caps = [] then "none" else String.concat ", " e.caps));
  (* what it brings that was not there, and what that takes *)
  let was_there n = List.exists (fun (d : Package.dep) -> d.dname = n) existing in
  let rec reach seen = function
    | [] -> seen
    | n :: rest when List.mem n seen -> reach seen rest
    | n :: rest -> reach (n :: seen) ((match List.find_opt (fun (d : Package.dep) -> d.dname = n) deps with Some d -> d.needs | None -> []) @ rest)
  in
  let reached = reach [] [ name ] in
  let brought =
    List.filter_map
      (fun (d : Package.dep) ->
        if d.listed || was_there d.dname || not (List.mem d.dname reached) then None
        else Some (d, List.filter (( <> ) "foreign") (caps_used (modules_of d.dname) infos)))
      deps
  in
  let text =
    List.fold_left (fun text ((d : Package.dep), cs) -> if cs = [] then text else insert_line "caps" text (sprintf "%s = %s" d.dname (list cs))) text brought
  in
  (* pin the commits that were checked, so the first build does not fetch them again *)
  Package.write_lock := true;
  ignore (with_it text);
  (try Out_channel.with_open_bin toml (fun oc -> output_string oc text) with Sys_error m -> fail "cannot write %s" m);
  printf "added %s %s (%s) to %s\n" name e.tag e.git toml;
  if caps = [] then printf "%s may use no capabilities: it is pure\n" name
  else begin
    printf "%s may use: %s\n" name (String.concat ", " caps);
    if brought = [] then print_endline "these are what you grant it; it gets each one only when your code passes it in"
  end;
  if Package.version_text got <> e.tag then printf "the program gets %s %s, which %s asks for\n" name (Package.version_text got) (String.concat " and " got.by);
  if brought <> [] then begin
    printf "it brings %s:\n" (match brought with [ _ ] -> "1 package" | l -> sprintf "%d packages" (List.length l));
    let named = List.map (fun ((d : Package.dep), cs) -> (String.trim (d.dname ^ " " ^ Package.version_text d), cs)) brought in
    let width = List.fold_left (fun w (n, _) -> max w (String.length n)) 0 named in
    List.iter (fun (n, cs) -> printf "  %-*s  %s\n" width n (if cs = [] then "no capabilities" else String.concat ", " cs ^ ", written to [caps]")) named;
    if caps <> [] || List.exists (fun (_, cs) -> cs <> []) brought then
      print_endline "these are what you grant; each gets one only when your code, or a package you gave it to, passes it in"
  end;
  let libs n = Option.value ~default:[] (List.assoc_opt n (Modules.c_users items)) in
  let users = (if calls_c then [ name ] else []) @ List.filter_map (fun ((d : Package.dep), _) -> if libs d.dname = [] then None else Some d.dname) brought in
  if users <> [] then begin
    List.iter
      (fun n ->
        printf "%s calls C%s. Calling C is full trust, so it was not granted:\n" n
          (match libs n with [] -> "" | ls -> " (" ^ String.concat ", " ls ^ ")"))
      users;
    printf "if you trust %s with everything your program can do, add this to limen.toml yourself:\n\n[trust]\nforeign = %s\n" (String.concat " and " users)
      (list users)
  end
