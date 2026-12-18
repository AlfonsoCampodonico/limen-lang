(* Checked program -> C source -> native binary (via the system C compiler). *)

let c_source ?(tests = false) items =
  Phase.start ();
  let prog, g = Lower.lower_program ~tests items in
  Phase.mark "lower";
  let prog = Own.program (Pure.cse prog) in
  Phase.mark "passes";
  let c = Cgen.program g prog in
  Phase.mark "cgen";
  c

(* Libraries named by `foreign "lib"` blocks, linked as -l<lib>. The C
   library itself ("c") is always linked. A library outside the compiler's
   default search path is found through LIBRARY_PATH. *)
let link_flags libs = List.filter_map (fun l -> if l = "c" then None else Some ("-l" ^ l)) libs

let cc () = match Sys.getenv_opt "CC" with Some c when c <> "" -> c | _ -> "cc"

(* Compile [c_text] to [exe]. Returns the compiler's output on failure. *)
(* No FMA contraction: float results must not depend on the C compiler. *)
(* A program that may use TLS (Cgen marks it) gets the TLS core pasted in
   ahead of the runtime and is linked with OpenSSL, as found when limen was
   built (Openssl_config). Without OpenSSL it still compiles, and its TLS
   operations fail with an error saying so. Returns the C text to compile and
   the extra compiler and linker flags. *)
let uses_tls c_text = Openssl_config.found && String.starts_with ~prefix:Cgen.tls_marker c_text

let tls_defines = "#ifndef _GNU_SOURCE\n#define _GNU_SOURCE\n#endif\n#define LIMEN_TLS 1\n"

let prepare c_text =
  if uses_tls c_text then (tls_defines ^ Tls_text.text ^ c_text, Openssl_config.cflags, Openssl_config.libs)
  else (c_text, [], [])

(* The compiler's command line, as argv. *)
(* -O3, as Rust's release builds use: it lets clang unroll small fixed-size
   loops (an `Array[T, N]` walked pair by pair). Small programs compile no
   slower; a large one takes about a quarter longer than at -O2 (the
   operator example, 23k lines of C with the http module: 2.7 s, not 2.1 s). *)
(* A development build: `limen run`, `limen test` (but
   not `--bench`) and `limen build --dev`. Without optimisation the C
   compiler is faster, and the program runs the same, only slower. Its C
   has `#line` directives (Lower.lines) and `-g` keeps them as debug
   information, so lldb, gdb, the sanitizers and crash traces show Limen
   files and lines. *)
let dev_flags = [ "-O0"; "-g" ]

let c_flags = [ "-fwrapv"; "-ffp-contract=off"; "-fstack-clash-protection"; "-fexceptions"; "-w" ]

let command ?(flags = [ "-O3" ]) ?(cflags = []) ?(libs = []) c_file exe =
  (cc () :: flags) @ cflags @ c_flags @ [ "-o"; exe; c_file ] @ libs @ [ "-lm" ]

(* A split build's commands: one piece to an object, and the objects to the
   program. *)
let object_command ?(flags = [ "-O3" ]) ?(cflags = []) c_file obj = (cc () :: flags) @ cflags @ c_flags @ [ "-c"; "-o"; obj; c_file ]

let link_command ?(flags = [ "-O3" ]) ?(libs = []) objs exe = (cc () :: flags) @ [ "-o"; exe ] @ objs @ libs @ [ "-lm" ]

(* ---------- the build cache ----------
   Compiling the generated C is nearly all of a build's time (the front end
   takes milliseconds), so binaries are kept by a digest of everything that
   decides them: the exact C text, the compiler's command line, which
   compiler it is, and the environment variables that change what it finds.
   A rebuild of an unchanged program copies the binary instead. LIMEN_CACHE
   names another directory, or `off` to compile every time. Failing to read
   or write the cache never fails a build: it just compiles. *)

let cache_dir () =
  match Sys.getenv_opt "LIMEN_CACHE" with
  | Some "off" -> None
  | Some d when d <> "" -> Some d
  | _ -> (
    match (Sys.getenv_opt "XDG_CACHE_HOME", Sys.getenv_opt "HOME") with
    | Some d, _ when d <> "" -> Some (Filename.concat d "limen")
    | _, Some h when h <> "" ->
      let mac = Filename.concat h "Library/Caches" in
      Some (if Sys.file_exists mac then Filename.concat mac "limen" else Filename.concat h ".cache/limen")
    | _ -> None)

(* The program `name` runs as, found on the PATH. *)
let which name =
  if String.contains name '/' then Some name
  else
    List.find_map
      (fun d -> let p = Filename.concat d name in if d <> "" && Sys.file_exists p then Some p else None)
      (String.split_on_char ':' (Option.value ~default:"" (Sys.getenv_opt "PATH")))

(* Which compiler this is, without starting it (`cc --version` costs 0.1 s
   on macOS): the file the PATH gives, and on macOS the clang behind the
   /usr/bin shim, in the developer directory xcode-select chose. Updating
   either replaces a file, which changes its size or its modification time
   (in milliseconds, as Fs.info gives them to the compiler written in
   Limen, which keys the cache the same way). *)
let compiler_id () =
  let stat p = try let st = Unix.stat p in Printf.sprintf "%s:%d:%d" p st.st_size (Caps.mtime_ms p) with Unix.Unix_error _ -> p ^ ":?" in
  let dev =
    match Sys.getenv_opt "DEVELOPER_DIR" with
    | Some d when d <> "" -> Some d
    | _ -> ( try Some (Unix.readlink "/var/db/xcode_select_link") with Unix.Unix_error _ -> None)
  in
  let behind =
    match dev with
    | Some d ->
      List.filter_map
        (fun rel -> let p = Filename.concat d rel in if Sys.file_exists p then Some (stat p) else None)
        [ "usr/bin/clang"; "Toolchains/XcodeDefault.xctoolchain/usr/bin/clang" ]
    | None -> []
  in
  String.concat "|" ((match which (cc ()) with Some p -> stat p | None -> cc ()) :: behind)

let cache_key c_text argv =
  let env = List.map (fun v -> v ^ "=" ^ Option.value ~default:"" (Sys.getenv_opt v))
      [ "LIBRARY_PATH"; "CPATH"; "C_INCLUDE_PATH"; "SDKROOT"; "MACOSX_DEPLOYMENT_TARGET"; "DEVELOPER_DIR" ] in
  Digest.to_hex (Digest.string (String.concat "\000" (c_text :: compiler_id () :: env @ argv)))

let copy_file src dst =
  let tmp = Printf.sprintf "%s.tmp%d" dst (Unix.getpid ()) in
  In_channel.with_open_bin src (fun ic -> Out_channel.with_open_gen [ Open_wronly; Open_creat; Open_trunc; Open_binary ] 0o755 tmp (fun oc ->
    let buf = Bytes.create 65536 in
    let rec go () = let n = In_channel.input ic buf 0 65536 in if n > 0 then (Out_channel.output oc buf 0 n; go ()) in
    go ()));
  Unix.chmod tmp 0o755;
  Unix.rename tmp dst

(* Keep the newest [keep] binaries; a hit refreshes its time, so this drops
   the least recently used. *)
let prune ?(ext = "") dir keep =
  try
    let entries =
      Sys.readdir dir |> Array.to_list
      |> List.filter_map (fun f ->
             let p = Filename.concat dir f in
             let kind = match String.rindex_opt f '.' with Some i -> String.sub f i (String.length f - i) | None -> "" in
             if kind <> ext then None else match Caps.mtime_ms p with -1 -> None | t -> Some (p, t))
      |> List.sort (fun (_, a) (_, b) -> compare b a)
    in
    List.iteri (fun i (p, _) -> if i >= keep then try Sys.remove p with Sys_error _ -> ()) entries
  with Sys_error _ -> ()

let cache_keep = 200

(* A header goes with its precompiled form, not by its own age: using a .pch
   touches it, but its .h must keep the time the .pch recorded, so pruning
   headers by age removed ones still in use, and the next build wrote them
   again, newer than their .pch, which clang then refused. A header is
   removed once its .pch is gone and it is older than every .pch kept (so
   not one a build is precompiling now). *)
let prune_headers dir keep =
  prune ~ext:".pch" dir keep;
  try
    let names = Sys.readdir dir |> Array.to_list in
    let has n = List.mem n names in
    let pchs = List.filter (fun n -> Filename.check_suffix n ".pch") names in
    let oldest = List.fold_left (fun m n -> match Caps.mtime_ms (Filename.concat dir n) with -1 -> m | t -> min m t) max_int pchs in
    let oldest = if pchs = [] then 0 else oldest in
    List.iter
      (fun n ->
        if Filename.check_suffix n ".h" && not (String.contains (Filename.chop_suffix n ".h") '.') then begin
          let base = Filename.chop_suffix n ".h" in
          let p = Filename.concat dir n in
          if (not (has (base ^ ".pch"))) && (not (has (base ^ ".nopch"))) then
            match Caps.mtime_ms p with -1 -> () | t -> if t < oldest then (try Sys.remove p with Sys_error _ -> ())
        end)
      names
  with Sys_error _ -> ()

(* In the keys of precompiled headers: 2 since pruning kept a .pch whose .h
   it removed, so caches an older limen left are not used. *)
let pch_version = "--limen-pch-2"


let rec mkdir_p d =
  if not (Sys.file_exists d) then begin
    mkdir_p (Filename.dirname d);
    try Unix.mkdir d 0o755 with Unix.Unix_error (Unix.EEXIST, _, _) -> ()
  end

let run_cc argv =
  let out, inp, err = Unix.open_process_args_full (cc ()) (Array.of_list argv) (Unix.environment ()) in
  close_out inp;
  let o = In_channel.input_all out in
  let e = In_channel.input_all err in
  match Unix.close_process_full (out, inp, err) with
  | Unix.WEXITED 0 -> Ok ()
  | _ -> Error (o ^ e)

(* What a native build says when OpenSSL isn't there for a TLS program. *)
let tls_missing = "limen: this program uses TLS, which needs OpenSSL's headers and libraries: on macOS `brew install openssl@3`, on Debian or Ubuntu `apt install libssl-dev`"


(* Where [sub] next occurs in [text] at or after [from]. *)
let find_sub text sub from =
  let n = String.length text and m = String.length sub in
  let rec at i =
    if i + m > n then None
    else
      let rec same j = j = m || (text.[i + j] = sub.[j] && same (j + 1)) in
      if same 0 then Some i else at (i + 1)
  in
  at from

(* Whether [text] contains [word]. *)
let mentions text word = find_sub text word 0 <> None

(* ---------- split builds ----------
   Compiling the generated C is nearly all of a build, and one C file
   compiles on one core. So a build compiles the runtime once, as an object
   kept in the build cache, and its declarations once, as a precompiled
   header (where the C compiler is clang); and it cuts the program into
   pieces of about [piece_lines] lines, which compile at the same time
   against a shared header: the program's types, constants, and a
   prototype for each function. A small program is one piece, as it was
   generated, compiled and linked in one step. todo_api (40,000 lines of C, most of them the http,
   json and sql modules) went from 4 s to under a second at -O3. *)

(* The runtime's functions are W_RT, `static` unless this says otherwise
   (limen_rt.h). *)
let object_mode = "#define W_RT\n"

let piece_lines = 3000

(* The change in brace depth over [line], outside strings, characters and
   comments. *)
let brace_delta_in line lo hi =
  let d = ref 0 and q = ref '\000' and i = ref lo in
  while !i < hi do
    let c = String.unsafe_get line !i in
    if !q <> '\000' then (if c = '\\' then i := !i + 2 else (if c = !q then q := '\000'; incr i))
    else
      match c with
      | '{' -> incr d; incr i
      | '}' -> decr d; incr i
      | '"' | '\'' -> q := c; incr i
      | '/' when !i + 1 < hi && line.[!i + 1] = '*' ->
        let j = ref (!i + 2) in
        while !j + 2 <= hi && not (line.[!j] = '*' && line.[!j + 1] = '/') do incr j done;
        i := if !j + 2 > hi then hi else !j + 2
      | '/' when !i + 1 < hi && line.[!i + 1] = '/' -> i := hi
      | _ -> incr i
  done;
  !d

let brace_delta line = brace_delta_in line 0 (String.length line)

(* The module a C function was written in, from its name (Lower.c_name):
   `wmN_M_...` and `wsN_M_...` are module M's, `wpK_N_P_M_...` package P's
   module M's, `wf_...` the main module's; a closure or a lifted function
   (`wcK_F`, `wlK_F`) is the module's of the function F it was written in.
   The rest (a type's functions) are "~". *)
let module_of name =
  let n = String.length name in
  let digits i = let rec go j = if j < n && name.[j] >= '0' && name.[j] <= '9' then go (j + 1) else j in go i in
  let number i j = int_of_string (String.sub name i (j - i)) in
  let rec go i =
    if i + 2 < n && name.[i] = 'w' && (name.[i + 1] = 'c' || name.[i + 1] = 'l') && name.[i + 2] >= '0' && name.[i + 2] <= '9' then
      let j = digits (i + 2) in
      if j < n && name.[j] = '_' then go (j + 1) else "~"
    else if i + 2 < n && name.[i] = 'w' && name.[i + 1] = 'f' && name.[i + 2] = '_' then ""
    else if i + 2 < n && name.[i] = 'w' && (name.[i + 1] = 'm' || name.[i + 1] = 's') && name.[i + 2] >= '0' && name.[i + 2] <= '9' then
      let j = digits (i + 2) in
      let m = number (i + 2) j in
      if j + 1 + m <= n then String.sub name i (j + 1 + m - i) else "~"
    else if i + 2 < n && name.[i] = 'w' && name.[i + 1] = 'p' && name.[i + 2] >= '0' && name.[i + 2] <= '9' then
      let j = digits (i + 2) in
      let k = digits (j + 1) in
      if j < n && k > j + 1 then
        let e = k + 1 + number (i + 2) j + 1 + number (j + 1) k in
        if e <= n then String.sub name i (e - i) else "~"
      else "~"
    else "~"
  in
  go 0

(* A number from a function's name, the same in both compilers. *)
let name_hash name = int_of_string ("0x" ^ String.sub (Digest.to_hex (Digest.string name)) 0 6)

(* How a program's functions are cut into pieces. A piece holds functions
   of the modules in name order, each module's in the order the C has
   them, and ends after a function whose name's hash is a multiple of
   [cut_every] once it has [min_lines] lines, or at [3 * min_lines]. So
   where a piece ends depends on the names around it, not on where the
   program starts: a change to one function changes its piece, and the
   pieces around it stay the same text, whose objects the build cache
   keeps. [min_lines] grows with the program in powers of two, from
   [piece_lines] to [piece_lines_max], so a program has about 16 pieces up
   to the largest (the compiler itself: about 60). *)
let piece_lines_max = 8192

(* A development build's pieces stay smaller: each has only the header it
   uses, so an edit recompiles a piece of half the size in about a third of
   the time (gen200: 0.45 s -> 0.17 s), for a clean build that compiles
   more headers (7.1 s -> 8.2 s on 4 cores). A release build keeps larger
   pieces, whose functions the C compiler can inline into each other. *)
let dev_piece_lines = 4096

let chunking ?(most = piece_lines_max) total =
  let rec pow2 p = if p * 2 <= total / 16 then pow2 (p * 2) else p in
  let m = max 2048 (min most (pow2 1)) in
  (m, max 1 (m / 128))

(* ---------- each piece's own header ----------
   A piece gets only the items of the program's header that it names,
   and those they name, in the header's order: a new type or function
   elsewhere in the program then leaves its text, its object in the build
   cache, as they were, and the C compiler reads far less for each piece.
   An item says what it defines by its shape (a typedef, a struct, a
   #define, a LIMEN_ macro's first argument, a function or prototype, a
   variable); one whose shape says nothing goes to every piece. A name
   with a definition's name and `_` in front (`T1_dup`, which LIMEN_LIST_FUNCS
   pastes from `T1`) counts as naming that definition too, and the other
   way round. *)
let ident_char c = match c with 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' | '_' -> true | _ -> false [@@inline]

(* Identifiers as numbers: each spelling once, found without copying it
   out of the text it is in. *)
module Words = struct
  type t = {
    mutable names : string array;
    mutable hashes : int array;
    mutable marks : int array;
    mutable count : int;
    mutable slots : int array;
    mutable now : int;
  }

  let create () =
    { names = Array.make 4096 ""; hashes = Array.make 4096 0; marks = Array.make 4096 0; count = 0; slots = Array.make 8192 (-1); now = 0 }

  let hash s i j =
    let h = ref 0x2bf29ce484222325 in
    for k = i to j - 1 do h := (!h lxor Char.code (String.unsafe_get s k)) * 0x100000001b3 done;
    !h land max_int

  let same name s i len =
    String.length name = len
    && (let rec go k = k = len || (String.unsafe_get name k = String.unsafe_get s (i + k) && go (k + 1)) in go 0)

  let rec slot w h s i len k =
    let id = w.slots.(k) in
    if id < 0 || (w.hashes.(id) = h && same w.names.(id) s i len) then k
    else slot w h s i len ((k + 1) land (Array.length w.slots - 1))

  let grow w =
    let cap = 2 * Array.length w.names in
    let ext a d = let b = Array.make cap d in Array.blit a 0 b 0 w.count; b in
    w.names <- ext w.names "";
    w.hashes <- ext w.hashes 0;
    w.marks <- ext w.marks 0;
    let mask = (2 * cap) - 1 in
    let slots = Array.make (2 * cap) (-1) in
    for id = 0 to w.count - 1 do
      let rec put k = if slots.(k) < 0 then slots.(k) <- id else put ((k + 1) land mask) in
      put (w.hashes.(id) land mask)
    done;
    w.slots <- slots

  (* The number of [s]'s [len] characters from [i]; a new one unless
     [add] is false, which gives -1 for a word not seen yet. *)
  let find ?(add = true) w s i len =
    let h = hash s i (i + len) in
    let id = w.slots.(slot w h s i len (h land (Array.length w.slots - 1))) in
    if id >= 0 || not add then id
    else begin
      if w.count = Array.length w.names then grow w;
      let k = slot w h s i len (h land (Array.length w.slots - 1)) in
      let id = w.count in
      w.names.(id) <- String.sub s i len;
      w.hashes.(id) <- h;
      w.slots.(k) <- id;
      w.count <- id + 1;
      id
    end

  let name w id = w.names.(id)

  (* The identifiers of [t], once each, outside numbers. *)
  let of_text w t =
    w.now <- w.now + 1;
    let m = String.length t in
    let out = ref [] in
    let j = ref 0 in
    while !j < m do
      if ident_char (String.unsafe_get t !j) then begin
        let st = !j in
        while !j < m && ident_char (String.unsafe_get t !j) do incr j done;
        match t.[st] with
        | '0' .. '9' -> ()
        | _ ->
          let id = find w t st (!j - st) in
          if w.marks.(id) <> w.now then (w.marks.(id) <- w.now; out := id :: !out)
      end
      else incr j
    done;
    Array.of_list !out
end

(* The identifier ending just before [i] in [s] (spaces before it skipped). *)
let ident_before s i =
  let rec skip k = if k > 0 && (s.[k - 1] = ' ' || s.[k - 1] = '*') then skip (k - 1) else k in
  let e = skip i in
  let rec back k = if k > 0 && ident_char s.[k - 1] then back (k - 1) else k in
  let b = back e in
  if b < e && not (match s.[b] with '0' .. '9' -> true | _ -> false) then Some (String.sub s b (e - b)) else None

(* What a header item defines: None when its shape doesn't say. *)
let item_defines t =
  let first = match String.index_opt t '\n' with Some k -> String.sub t 0 k | None -> t in
  let starts p = String.starts_with ~prefix:p first in
  let after p = String.sub first (String.length p) (String.length first - String.length p) in
  let upto_stop s = let n = String.length s in let rec go k = if k < n && ident_char s.[k] then go (k + 1) else k in String.sub s 0 (go 0) in
  let named n = if n = "" then None else Some n in
  if starts "#define " then named (upto_stop (after "#define "))
  else if starts "LIMEN_" then (match String.index_opt first '(' with Some k -> named (upto_stop (String.trim (String.sub first (k + 1) (String.length first - k - 1)))) | None -> None)
  else if starts "typedef " then
    if String.contains first '(' then None
    else (match String.rindex_opt first ';' with Some k -> ident_before first k | None -> None)
  else if (starts "struct " || starts "union " || starts "enum ") && String.contains first '{' then
    named (upto_stop (String.trim (String.sub first (String.index first ' ') (String.length first - String.index first ' '))))
  else if starts "extern " || starts "static const " || starts "const " then
    (* a variable or a constant table: its name comes before `[`, ` =` or
       `;`, after the body of a struct its type spells out (a dyn vtable's) *)
    let from =
      let eq = Option.value (String.index_opt first '=') ~default:(String.length first) in
      match String.rindex_from_opt first (eq - 1) '}' with Some k when eq > 0 -> k + 1 | _ -> 0
    in
    let stop = List.fold_left (fun m c -> match String.index_from_opt first from c with Some k -> min m k | None -> m) (String.length first) [ '['; '='; ';'; '(' ] in
    if stop < String.length first && first.[stop] = '(' then
      (* an extern function's prototype *)
      ident_before first stop
    else ident_before first stop
  else if String.starts_with ~prefix:"/*" first || starts "#" then None
  else
    match String.index_opt first '(' with
    | Some k when (match String.index_opt first '=' with Some e -> e > k | None -> true) -> ident_before first k
    | _ -> None

(* Each piece's header, from the identifiers of its parts. *)
let piece_headers w (items : string array) (pieces : int array list array) =
  let n = Array.length items in
  let words = Array.map (Words.of_text w) items in
  (* a name and the items that define it; a prefix (up to a `_`) of a
     defined name, and the items that define such names *)
  let defs = Hashtbl.create (2 * n) and under = Hashtbl.create (4 * n) in
  let always = ref [] in
  Array.iteri
    (fun i t ->
      match item_defines t with
      | Some d ->
        Hashtbl.add defs (Words.find w d 0 (String.length d)) i;
        String.iteri (fun k c -> if c = '_' && k > 0 then Hashtbl.add under (Words.find w d 0 k) i) d
      | None -> always := i :: !always)
    items;
  (* the items a word names: those defining it, a name it is a prefix of,
     or a prefix of it *)
  let named = Array.make (max 1 w.count) None in
  let names id =
    match named.(id) with
    | Some l -> l
    | None ->
      let nm = Words.name w id in
      let l = ref (Hashtbl.find_all defs id @ Hashtbl.find_all under id) in
      String.iteri
        (fun k c -> if c = '_' && k > 0 then (let p = Words.find ~add:false w nm 0 k in if p >= 0 then l := Hashtbl.find_all defs p @ !l))
        nm;
      named.(id) <- Some !l;
      !l
  in
  (* blank items are left out: how many there are changes with the program *)
  let blank = Array.map (fun t -> String.trim t = "") items in
  let seen = Array.make (max 1 w.count) (-1) in
  Array.mapi
    (fun p parts ->
      let keep = Array.make n false in
      let todo = ref [] in
      let take i = if not keep.(i) then (keep.(i) <- true; todo := i :: !todo) in
      List.iter take !always;
      let name id = if seen.(id) <> p then (seen.(id) <- p; List.iter take (names id)) in
      List.iter (Array.iter name) parts;
      while !todo <> [] do
        let i = List.hd !todo in
        todo := List.tl !todo;
        Array.iter name words.(i)
      done;
      let b = Buffer.create 65536 in
      Array.iteri (fun i t -> if keep.(i) && not blank.(i) then (Buffer.add_string b t; Buffer.add_char b '\n')) items;
      Buffer.contents b)
    pieces

(* The program's C (what follows the runtime) as the header its pieces
   share, and the pieces. Everything at the top level of generated C starts
   in the first column, and a function's signature is on its first line.
   A definition moves to one piece and leaves its prototype in the header,
   no longer `static`; so does a variable, as an `extern` declaration. A
   function no other piece names, and the header and the variables don't
   either, stays `static` and takes its prototypes to its own piece. A
   string literal goes, `static`, to each piece that names it, and to the
   header only when the header names it. Types, `static inline` functions
   and constant tables stay in the header, so each piece has its own copy.
   None when the C has a shape this does not expect: then the program
   compiles as one file. *)
let split_program ?most ?(keep = []) text =
  let exception Odd in
  (* where each line starts; one past the end, as if a line followed *)
  let starts_at =
    let l = ref [ 0 ] and k = ref 0 in
    (try
       while true do
         k := String.index_from text !k '\n' + 1;
         l := !k :: !l
       done
     with Not_found | Invalid_argument _ -> ());
    Array.of_list (List.rev ((String.length text + 1) :: !l))
  in
  let n = Array.length starts_at - 1 in
  let line_end k = starts_at.(k + 1) - 1 in
  let line k = String.sub text starts_at.(k) (line_end k - starts_at.(k)) in
  (* the header, newest first; a prototype waits to learn whether its
     function moves to a piece (a function a macro defines stays static),
     and a definition's prototype whether its function stays static *)
  let shared = ref [] and vars = Buffer.create 4096 in
  (* a moved function's name, and who names it: nobody (-1), only piece
     p (p), or more than one piece or the header (-2) *)
  let defs = ref [] and moved = Hashtbl.create 1024 in
  (* each string literal: its definition, and the pieces that name it,
     the newest first (-1: the header does) *)
  let lits = Hashtbl.create 1024 in
  let add b s = Buffer.add_string b s; Buffer.add_char b '\n' in
  let unstatic s = String.sub s 7 (String.length s - 7) in
  let word c = match c with 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' | '_' -> true | _ -> false in
  let name_of s =
    let p = String.index s '(' in
    let rec back i = if i > 0 && word s.[i - 1] then back (i - 1) else i in
    let b = back p in
    String.sub s b (p - b)
  in
  try
    let i = ref 0 in
    while !i < n do
      let start = !i in
      let first = line start in
      let d = ref (brace_delta first) in
      while !d > 0 do
        incr i;
        if !i >= n then raise Odd;
        d := !d + brace_delta_in text starts_at.(!i) (line_end !i)
      done;
      if !d < 0 then raise Odd;
      let last = !i in
      incr i;
      let item () = String.sub text starts_at.(start) (line_end last - starts_at.(start)) in
      let starts p = String.starts_with ~prefix:p first in
      if starts "static inline " || starts "static const " then shared := `Text (item ()) :: !shared
      else if starts "int main(" then defs := (last - start + 1, None, item ()) :: !defs
      else if starts "static WStr lit_" && last = start && find_sub first " = " 0 <> None then begin
        (* a string literal *)
        let k = Option.get (find_sub first " = " 0) in
        let name = String.sub first 16 (k - 16) in
        Hashtbl.replace lits ("lit_" ^ name) (first, ref []);
        shared := `Lit ("lit_" ^ name, "extern " ^ unstatic (String.sub first 0 k) ^ ";") :: !shared
      end
      else if starts "static " then begin
        let signature = match find_sub first ") {" 0 with Some k when not (mentions (String.sub first 0 k) " = ") -> Some k | _ -> None in
        let assigns = find_sub first " = " 0 in
        match signature with
        | Some k ->
          (* a definition *)
          let name = name_of first in
          Hashtbl.replace moved name (ref (-1));
          shared := `Sig (name, String.sub first 0 (k + 1) ^ ";") :: !shared;
          defs := (last - start + 1, Some name, item ()) :: !defs
        | None when assigns = None && last = start && String.contains first '(' && String.ends_with ~suffix:");" first ->
          (* a prototype *)
          shared := `Proto first :: !shared
        | None when last >= start && line_end last > starts_at.(last) && text.[line_end last - 1] = ';' && (assigns <> None || last = start) ->
          (* a variable *)
          let decl = match assigns with Some k -> String.sub first 0 k | None -> String.sub first 0 (String.length first - 1) in
          shared := `Text ("extern " ^ unstatic decl ^ ";") :: !shared;
          add vars (unstatic (item ()))
        | None -> raise Odd
      end
      else shared := `Text (item ()) :: !shared
    done;
    let shared = List.rev !shared and defs = List.rev !defs in
    let total = List.fold_left (fun a (k, _, _) -> a + k) 0 defs in
    (* one piece: the program as it was generated, everything still static,
       so the C compiler may change how its functions are called (nbody
       runs twice as fast as with them external) *)
    if total <= piece_lines && keep = [] then Some ("", [ text ]) else
    (* [keep]: functions other objects call, never static *)
    let () = List.iter (fun f -> match Hashtbl.find_opt moved f with Some r -> r := -2 | None -> ()) keep in
    (* each definition's piece: by module, then as the C has them *)
    let min_lines, cut_every = chunking ?most total in
    let by_module =
      List.stable_sort (fun (a, _) (b, _) -> String.compare a b)
        (List.map (fun ((_, name, _) as d) -> ((match name with Some f -> module_of f | None -> ""), d)) defs)
    in
    let count, defs =
      let p, size, acc =
        List.fold_left
          (fun (p, size, acc) (_, (k, name, t)) ->
            let size = size + k in
            let acc = (p, name, t) :: acc in
            let ends = size >= 3 * min_lines || (size >= min_lines && match name with Some f -> name_hash f mod cut_every = 0 | None -> false) in
            if ends then (p + 1, 0, acc) else (p, size, acc))
          (0, 0, []) by_module
      in
      ((if size = 0 then p else p + 1), List.rev acc)
    in
    let count = max 1 count in
    (* who names each moved function and literal, a C identifier at a
       time: piece [p], or the header and the variables ([outside]) *)
    let outside = -1 in
    (* The runtime's list and map macros, which the header invokes, paste
       names together: LIMEN_LIST_FUNCS(T3, T1*, T1) calls T1_dup. So in
       the header a word [x] names every moved function [x_...] as well. *)
    let w = Words.create () in
    let id_of t = Words.find w t 0 (String.length t) in
    let pasted = Hashtbl.create 1024 in
    Hashtbl.iter (fun f _ -> String.iteri (fun k c -> if c = '_' && k > 0 then Hashtbl.add pasted (Words.find w f 0 k) f) f) moved;
    (* a word's moved function, or its literal's pieces *)
    let moved_of = Hashtbl.create 1024 and lit_of = Hashtbl.create 1024 in
    Hashtbl.iter (fun f r -> Hashtbl.replace moved_of (id_of f) r) moved;
    Hashtbl.iter (fun l (_, users) -> Hashtbl.replace lit_of (id_of l) users) lits;
    let is_lit id = let t = Words.name w id in String.length t > 4 && String.starts_with ~prefix:"lit_" t in
    let mark r p = if !r = -1 then r := p else if !r <> p then r := -2 in
    let scan p ids =
      Array.iter
        (fun id ->
          if is_lit id then (
            match Hashtbl.find_opt lit_of id with
            | Some users -> (match !users with q :: _ when q = p -> () | _ -> users := p :: !users)
            | None -> ())
          else begin
            (match Hashtbl.find_opt moved_of id with Some r -> mark r (if p = outside then -2 else p) | None -> ());
            if p = outside && Hashtbl.mem pasted id then begin
              List.iter (fun f -> Hashtbl.find moved f := -2) (Hashtbl.find_all pasted id);
              (* once is enough *)
              while Hashtbl.mem pasted id do Hashtbl.remove pasted id done
            end
          end)
        ids
    in
    let defs = List.map (fun (p, name, t) -> (p, name, t, Words.of_text w t)) defs in
    List.iter (fun (p, _, _, ids) -> scan p ids) defs;
    (* a moved function's own prototypes don't count *)
    List.iter (function `Text t -> scan outside (Words.of_text w t) | `Proto p when not (Hashtbl.mem moved (name_of p)) -> scan outside (Words.of_text w p) | _ -> ()) shared;
    scan outside (Words.of_text w (Buffer.contents vars));
    let home = Hashtbl.create 1024 in
    List.iter (fun (p, name, _, _) -> Option.iter (fun f -> Hashtbl.replace home f p) name) defs;
    (* the piece a function stays static in *)
    let local f = match Hashtbl.find_opt home f with Some p when (let r = !(Hashtbl.find moved f) in r = -1 || r = p) -> Some p | _ -> None in
    (* the header's items, newest first *)
    let hents = ref [] in
    let hadd t = hents := t :: !hents in
    let pieces = Array.init count (fun _ -> Buffer.create (total * 40 / count)) in
    (* the identifiers of each piece's parts *)
    let parts = Array.make count [] in
    let put p s = add pieces.(p) s; parts.(p) <- Words.of_text w s :: parts.(p) in
    let declare f s = match local f with Some p -> put p s | None -> hadd (unstatic s) in
    let in_header l = match Hashtbl.find_opt lits l with Some (_, users) -> List.mem outside !users | None -> false in
    List.iter
      (function
        | `Text t -> hadd t
        | `Lit (l, ext) -> if in_header l then hadd ext
        | `Sig (f, s) -> declare f s
        | `Proto p -> let f = name_of p in if Hashtbl.mem moved f then declare f p else hadd p)
      shared;
    Buffer.add_buffer pieces.(0) vars;
    parts.(0) <- Words.of_text w (Buffer.contents vars) :: parts.(0);
    (* each literal: once, in piece 0, when the header names it; else
       static in each piece that does *)
    List.iter
      (function
        | `Lit (l, _) ->
          let def, users = Hashtbl.find lits l in
          if in_header l then put 0 (unstatic def) else List.iter (fun p -> put p def) (List.rev !users)
        | _ -> ())
      shared;
    List.iter
      (fun (p, name, t, ids) ->
        add pieces.(p) (match name with Some f when local f = None -> unstatic t | _ -> t);
        parts.(p) <- ids :: parts.(p))
      defs;
    let pieces = Array.map Buffer.contents pieces in
    let heads = piece_headers w (Array.of_list (List.rev !hents)) parts in
    Some ("", Array.to_list (Array.mapi (fun i p -> heads.(i) ^ p) pieces))
  with Odd -> None

(* Start [argv] with its output going to [log]; the pid. *)
let spawn argv log =
  let fd = Unix.openfile log [ Unix.O_WRONLY; Unix.O_CREAT; Unix.O_TRUNC ] 0o644 in
  let pid = Unix.create_process (List.hd argv) (Array.of_list argv) Unix.stdin fd fd in
  Unix.close fd;
  pid

let rec wait_pid pid = try snd (Unix.waitpid [] pid) with Unix.Unix_error (Unix.EINTR, _, _) -> wait_pid pid

(* How many compiles run at once: LIMEN_JOBS, or one for each core. *)
let jobs () =
  match Option.bind (Sys.getenv_opt "LIMEN_JOBS") int_of_string_opt with
  | Some n when n > 0 -> n
  | _ -> max 1 (Domain.recommended_domain_count ())

(* Run the commands, [jobs ()] at a time, each logging to its own file:
   Ok, or the output of the first that failed. *)
let run_all cmds =
  let width = jobs () in
  let running = Hashtbl.create width in
  let first = ref (Ok ()) in
  (* wait for one of ours to end (Unix.wait would take other builds'
     children too, when builds run on other threads) *)
  let reap () =
    let finish pid st log =
      Hashtbl.remove running pid;
      match (st, !first) with
      | Unix.WEXITED 0, _ | _, Error _ -> ()
      | _, Ok () -> first := Error (try In_channel.with_open_bin log In_channel.input_all with Sys_error _ -> "")
    in
    let rec poll () =
      let ended =
        Hashtbl.fold
          (fun pid log found ->
            if found then found
            else
              match Unix.waitpid [ Unix.WNOHANG ] pid with
              | 0, _ -> false
              | _, st -> finish pid st log; true
              | exception Unix.Unix_error (Unix.EINTR, _, _) -> false)
          (Hashtbl.copy running) false
      in
      if not ended then (Unix.sleepf 0.005; poll ())
    in
    poll ()
  in
  List.iter
    (fun (argv, log) ->
      while Hashtbl.length running >= width do reap () done;
      if !first = Ok () then Hashtbl.replace running (spawn argv log) log)
    cmds;
  while Hashtbl.length running > 0 do reap () done;
  !first

(* The objects and headers a build keeps, by digest; the newest [object_keep]
   are kept. *)
let object_keep = 1000

(* Precompiled headers, and the headers they were made from: one for the
   runtime's declarations, and one for each version of a program's own
   header that was built. *)
let pch_keep = 40

(* [name] in the cache, made by [make] (given a path to write) unless it is
   there already: the path, or None when it could not be made. Writes go to
   a temporary name first, so a build never sees half a file. *)
let cached_file dir name make =
  let path = Filename.concat dir name in
  if Sys.file_exists path then begin
    (try let now = Unix.gettimeofday () in Unix.utimes path now now with Unix.Unix_error _ -> ());
    Some path
  end
  else begin
    let tmp = Printf.sprintf "%s.tmp%d" path (Unix.getpid ()) in
    if make tmp then (
      try Unix.rename tmp path; Some path with Unix.Unix_error _ -> None)
    else (
      (try Sys.remove tmp with Sys_error _ -> ());
      None)
  end

let write_file path text = Out_channel.with_open_bin path (fun oc -> output_string oc text)

(* The header [k].h in the cache [d], written with [text]. A .pch of the same
   key is removed first: it recorded the old file's time, and clang refuses
   it once the header is written again. *)
let header d k text =
  (try Sys.remove (Filename.concat d (k ^ ".pch")) with Sys_error _ -> ());
  cached_file d (k ^ ".h") (fun out -> write_file out text; true) <> None

(* Build [exe] from the program's [shared] header and [pieces], with the
   runtime as an object. [prefix] is what goes ahead of the runtime (the TLS
   defines and core, or nothing); [defines] what goes ahead of the
   declarations in each piece. Objects and the precompiled header live in
   the cache when there is one, and in [tmp] otherwise. *)
(* On macOS a linked program's debug information stays in the object
   files, which a build deletes, so a development build (`-g`) collects it
   next to the program with dsymutil, as clang does itself when it
   compiles and links in one step. Linux keeps it in the program. *)
let macos = lazy (Sys.file_exists "/System/Library/CoreServices/SystemVersion.plist")

let needs_dsym flags = match flags with Some fs -> List.mem "-g" fs && Lazy.force macos && Sys.file_exists "/usr/bin/dsymutil" | None -> false

let keep_debug_info flags exe =
  if needs_dsym flags then ignore (Sys.command (Printf.sprintf "/usr/bin/dsymutil %s 2>/dev/null" (Filename.quote exe)))

(* The runtime's declarations (after [defines]) precompiled in the cache
   [dir], where the compiler can (clang): the .pch, or None. *)
let decls_pch ?flags ~cflags ~defines ~tmp dir =
  let key = cache_key in
  let decls = object_mode ^ defines ^ Runtime_text.header in
  let pch_argv h o = (cc () :: Option.value flags ~default:[ "-O3" ]) @ cflags @ c_flags @ [ "-x"; "c-header"; "-o"; o; h ] in
  match dir with
  | None -> None
  | Some d ->
    let k = key decls (pch_argv "decls.h" "decls.pch" @ [ pch_version ]) in
    if Sys.file_exists (Filename.concat d (k ^ ".nopch")) then None
    else begin
      (* the header stays next to its precompiled form, which records it *)
      let h = Filename.concat d (k ^ ".h") in
      let made =
        try mkdir_p d; if not (Sys.file_exists h) then ignore (header d k decls); Sys.file_exists h
        with Sys_error _ | Unix.Unix_error _ -> false
      in
      let works out =
        (* gcc writes a header file it can't load through -include-pch *)
        let probe = Filename.concat tmp "probe.c" in
        write_file probe "int limen_probe;\n";
        run_all
          [ (pch_argv h out, Filename.concat tmp "pch.log");
          ] = Ok ()
        && run_all [ ((cc () :: Option.value flags ~default:[ "-O3" ]) @ [ "-include-pch"; out ] @ cflags @ c_flags @ [ "-fsyntax-only"; probe ], Filename.concat tmp "probe.log") ] = Ok ()
      in
      match if made then cached_file d (k ^ ".pch") works else None with
      | Some p -> Some p
      | None ->
        (try write_file (Filename.concat d (k ^ ".nopch")) "" with Sys_error _ -> ());
        None
    end

let build_split ?flags ~cflags ~libs ~prefix ~defines ~tmp (shared, pieces) exe =
  let dir = cache_dir () in
  let key text argv = cache_key text argv in
  let obj_argv c o = object_command ?flags ~cflags c o in
  (* the runtime, compiled once *)
  let rt_text = object_mode ^ prefix ^ Runtime_text.text in
  let rt_key = key rt_text (obj_argv "prog.c" "prog.o") ^ ".o" in
  let rt_cached = Option.bind dir (fun d -> let p = Filename.concat d rt_key in if Sys.file_exists p then Some p else None) in
  (* the declarations, precompiled where the compiler can (clang) *)
  let decls = object_mode ^ defines ^ Runtime_text.header in
  let pch_argv h o = (cc () :: Option.value flags ~default:[ "-O3" ]) @ cflags @ c_flags @ [ "-x"; "c-header"; "-o"; o; h ] in
  let pch = decls_pch ?flags ~cflags ~defines ~tmp dir in
  (* With more than one piece, the program's own header too: each piece
     would parse it again (about 23,000 lines for the compiler itself), so
     it is precompiled once with the declarations, and kept by its text, so
     that an edit that leaves the header as it was finds it again. Only
     where the declarations precompiled, so the compiler is known to load
     what it writes. *)
  let program_pch =
    match (pch, dir, pieces) with
    | Some _, Some d, _ :: _ :: _ ->
      let text = decls ^ "\n" ^ shared ^ "\n" in
      let k = key text (pch_argv "program.h" "program.pch" @ [ pch_version ]) in
      let h = Filename.concat d (k ^ ".h") in
      if Sys.file_exists h || header d k text then (
        cached_file d (k ^ ".pch") (fun out -> run_all [ (pch_argv h out, Filename.concat tmp "program-pch.log") ] = Ok ()))
      else None
    | _ -> None
  in
  let use_pch = match (program_pch, pch) with Some p, _ | None, Some p -> [ "-include-pch"; p ] | None, None -> [] in
  let source text =
    match (program_pch, pch) with
    | Some _, _ -> text
    | None, Some _ -> shared ^ "\n" ^ text
    | None, None -> decls ^ "\n" ^ shared ^ "\n" ^ text
  in
  (* what a piece's source starts with, by its digest: a piece's key is
     made from digests, without putting its source together *)
  let before =
    match (program_pch, pch) with
    | Some _, _ -> "pch"
    | None, Some _ -> "pch-decls\000" ^ Digest.string shared
    | None, None -> "plain\000" ^ Digest.string decls ^ Digest.string shared
  in
  (* a piece's file is written when it is compiled *)
  let piece_files = List.mapi (fun i _ -> Filename.concat tmp (Printf.sprintf "piece%d.c" i)) pieces in
  match (rt_cached, piece_files) with
  | Some rt, [ only ] ->
    (* one piece, the runtime ready: compile and link in one step *)
    write_file only (source (List.hd pieces));
    run_cc ((cc () :: Option.value flags ~default:[ "-O3" ]) @ use_pch @ cflags @ c_flags @ [ "-o"; exe; only; rt ] @ libs @ [ "-lm" ])
  | _ ->
    let rt_job, rt_obj =
      match rt_cached with
      | Some p -> ([], p)
      | None ->
        let c = Filename.concat tmp "runtime.c" and o = Filename.concat tmp "runtime.o" in
        write_file c rt_text;
        ([ (obj_argv c o, Filename.concat tmp "runtime.log") ], o)
    in
    (* each piece's object, kept in the cache by its text, the header's
       and the command that compiles it: a change to one function
       compiles its piece again, and the others come from the cache *)
    let piece_argv c o = (cc () :: Option.value flags ~default:[ "-O3" ]) @ use_pch @ cflags @ c_flags @ [ "-c"; "-o"; o; c ] in
    let pieces =
      List.mapi
        (fun i (f, text) ->
          let o = Filename.chop_suffix f ".c" ^ ".o" in
          let key = key ("limen piece 1\000" ^ before ^ Digest.string text) (piece_argv "piece.c" "piece.o") ^ ".o" in
          match Option.bind dir (fun d -> let p = Filename.concat d key in if Sys.file_exists p then Some p else None) with
          | Some p ->
            (try let now = Unix.gettimeofday () in Unix.utimes p now now with Unix.Unix_error _ -> ());
            (p, None)
          | None ->
            write_file f (source text);
            (o, Some (key, (piece_argv f o, Printf.sprintf "%s.log" f), i)))
        (List.combine piece_files pieces)
    in
    let piece_jobs = List.filter_map (fun (_, j) -> Option.map (fun (_, cmd, _) -> cmd) j) pieces in
    match run_all (rt_job @ piece_jobs) with
    | Error _ as e -> e
    | Ok () ->
      (match dir with
       | Some d ->
         (try
            mkdir_p d;
            if rt_cached = None then copy_file rt_obj (Filename.concat d rt_key);
            List.iter (function (o, Some (key, _, _)) -> copy_file o (Filename.concat d key) | _ -> ()) pieces
          with Sys_error _ | Unix.Unix_error _ -> ())
       | None -> ());
      Option.iter (fun d -> prune ~ext:"" d cache_keep; prune ~ext:".o" d object_keep; prune_headers d pch_keep) dir;
      Result.map (fun () -> keep_debug_info flags exe)
        (run_cc (link_command ?flags ~libs (rt_obj :: List.map fst pieces) exe))

let compile_c ?flags ?(libs = []) ?(kept = fun (_ : string) -> ()) c_text exe : (unit, string) result =
  let full, tls_cflags, tls_libs = prepare c_text in
  let libs = tls_libs @ link_flags libs in
  let hint = function
    | Error out when tls_cflags <> [] && mentions out "openssl/" -> Error (out ^ "\n" ^ tls_missing ^ "\n")
    | r -> r
  in
  let tls = uses_tls c_text in
  let dev = List.mem "-O0" (Option.value flags ~default:[]) in
  (* the program: what follows the runtime *)
  let program =
    let t = if String.starts_with ~prefix:Cgen.tls_marker c_text then String.sub c_text (String.length Cgen.tls_marker) (String.length c_text - String.length Cgen.tls_marker) else c_text in
    let r = String.length Runtime_text.text in
    if String.starts_with ~prefix:Runtime_text.text t then Some (String.sub t r (String.length t - r)) else None
  in
  let whole () =
    let c_file = exe ^ ".c" in
    write_file c_file full;
    run_cc (command ?flags ~cflags:tls_cflags ~libs c_file exe)
  in
  let compile () =
    hint
      (match Option.bind program ((fun p -> split_program ~most:(if dev then dev_piece_lines else piece_lines_max) p)) with
       | Some (_, [ _ ]) when cache_dir () = None ->
         (* nowhere to keep the runtime: one file, which leaves out the
            parts of it this program doesn't use *)
         whole ()
       | Some parts ->
         let tmp = Filename.temp_dir "limen-build" "" in
         Fun.protect
           ~finally:(fun () -> Caps.remove_tree tmp)
           (fun () ->
             build_split ?flags ~cflags:tls_cflags ~libs
               ~prefix:(if tls then tls_defines ^ Tls_text.text else "")
               ~defines:(if tls then tls_defines else "")
               ~tmp parts exe)
       | None -> whole ())
  in
  match cache_dir () with
  | None -> compile ()
  (* a cached program's debug map names object files that are gone, so a
     development build on macOS links afresh and keeps its debug information *)
  | Some _ when needs_dsym flags -> compile ()
  | Some dir -> (
    (* the key leaves out where this build's files go *)
    let shape = command ?flags ~cflags:tls_cflags ~libs "prog.c" "prog" in
    let name = cache_key full shape in
    let cached = Filename.concat dir name in
    let hit = try Sys.file_exists cached && (copy_file cached exe; true) with Sys_error _ | Unix.Unix_error _ -> false in
    if hit then begin
      (try let now = Unix.gettimeofday () in Unix.utimes cached now now with Unix.Unix_error _ -> ());
      kept name;
      Ok ()
    end
    else
      match compile () with
      | Error _ as e -> e
      | Ok () ->
        (try
           mkdir_p dir;
           copy_file exe cached;
           prune dir cache_keep;
           kept name
         with Sys_error _ | Unix.Unix_error _ -> ());
        Ok ())

(* ---------- a build found before its C is made ----------
   Generating the C of a large program takes seconds (the compiler itself:
   760,000 lines), so a build first looks for its binary by what the C is
   made from: the sources the loader read and what each embedded file held
   (the standard library is built in, so the compiler stands for it), which
   compiler this is, and everything else the binary's key holds but the C
   (the C compiler, its flags, the libraries, the variables that change
   what it finds). An entry of the cache's `programs` directory names the
   binary that build made; when the binary is still there the build copies
   it, without lowering the program or generating its C. *)

let programs_keep = 400

(* Which build of this compiler is running: its file, size and time. *)
let self_id =
  lazy
    (let p = try Unix.realpath Sys.executable_name with Unix.Unix_error _ -> Sys.executable_name in
     try let st = Unix.stat p in Printf.sprintf "%s:%d:%d" p st.st_size (Caps.mtime_ms p) with Unix.Unix_error _ -> p ^ ":?")

(* A digest of the files the front end read, but the standard library's. *)
let inputs_digest () =
  let files = Hashtbl.fold (fun f text acc -> if String.starts_with ~prefix:"<std>" f then acc else (f, text) :: acc) Source.table [] in
  let files = List.sort (fun (a, _) (b, _) -> compare a b) files in
  Digest.to_hex
    (Digest.string
       (String.concat "\000" (List.map (fun (f, t) -> f ^ "\000" ^ Digest.to_hex (Digest.string t)) files @ ("" :: List.sort compare !Modules.embed_digests))))

(* Where the program's entry is for a build like this one; None without a
   cache. *)
let program_entry ~what ?(tests = false) flags libs =
  match cache_dir () with
  | None -> None
  | Some dir ->
    let env = List.map (fun v -> v ^ "=" ^ Option.value ~default:"" (Sys.getenv_opt v))
        [ "LIBRARY_PATH"; "CPATH"; "C_INCLUDE_PATH"; "SDKROOT"; "MACOSX_DEPLOYMENT_TARGET"; "DEVELOPER_DIR" ] in
    let parts =
      [ "limen program 1"; what; Lazy.force self_id; inputs_digest (); string_of_bool tests; string_of_bool !Lower.lines; compiler_id () ]
      @ env @ flags @ ("--" :: libs) @ ("--" :: Openssl_config.cflags) @ ("--" :: Openssl_config.libs)
    in
    Some (dir, Filename.concat (Filename.concat dir "programs") (Digest.to_hex (Digest.string (String.concat "\000" parts))))

(* The cache entry an entry names, when it is still there. *)
let entry_target (dir, entry) =
  match In_channel.with_open_bin entry In_channel.input_all with
  | exception Sys_error _ -> None
  | name when name = "" || String.contains name '/' || String.contains name '\n' -> None
  | name ->
    let p = Filename.concat dir name in
    if Sys.file_exists p then begin
      (try let now = Unix.gettimeofday () in Unix.utimes entry now now; Unix.utimes p now now with Unix.Unix_error _ -> ());
      Some p
    end
    else None

let write_entry (dir, entry) name =
  try
    let d = Filename.concat dir "programs" in
    mkdir_p d;
    let tmp = Printf.sprintf "%s.tmp%d" entry (Unix.getpid ()) in
    Out_channel.with_open_bin tmp (fun oc -> output_string oc name);
    Unix.rename tmp entry;
    prune d programs_keep
  with Sys_error _ | Unix.Unix_error _ -> ()

(* ---------- a development build made of units ----------
   Each module is a unit: its functions with no type parameters, lowered,
   checked for ownership and written as C on their own, compiled to one
   object that the build cache keeps. A unit calls another's functions by
   their C names, declared from their signatures (Lower.unit_of), and
   makes for itself, `static`, the instances of generic functions it uses.
   A unit's object is found again by what it is made from: its module's
   source, the program's interface (every file with the bodies of its
   functions without type parameters left out), the compiler and the
   flags. So an edit inside a function's body compiles one unit again,
   and the rest of the build is the front end and the link. Ownership
   across units is the plain convention (Own.borrows is left out: every
   parameter owned), and purity stops at a unit's edge (Pure). *)

let unit_name n = match String.index_opt n '.' with Some k -> String.sub n 0 k | None -> ""

(* Every file the program was loaded from, with the bodies of its functions
   without type parameters left out, by its digest. *)
let interface_digest (items : Ast.item list) =
  let bodies = Hashtbl.create 64 in
  List.iter
    (function
      | Ast.IFn d when d.fn_gen = [] -> let sp = d.fn_body.bspan in Hashtbl.add bodies sp.file (sp.lo, sp.hi)
      | _ -> ())
    (Prelude.items () @ items);
  let files = List.sort compare (Hashtbl.fold (fun f _ acc -> f :: acc) Source.table []) in
  let b = Buffer.create 65536 in
  List.iter
    (fun f ->
      let text = Option.value (Source.text f) ~default:"" in
      let n = String.length text in
      let spans = List.sort compare (List.filter (fun (lo, hi) -> 0 <= lo && lo < hi && hi <= n) (Hashtbl.find_all bodies f)) in
      Buffer.add_string b f;
      Buffer.add_char b '\000';
      let at =
        List.fold_left
          (fun at (lo, hi) -> if lo < at then at else (Buffer.add_substring b text at (lo - at); Buffer.add_string b "{}"; hi))
          0 spans
      in
      Buffer.add_substring b text at (n - at);
      Buffer.add_char b '\000')
    files;
  Digest.string (Buffer.contents b)

(* A unit's C: the program's C as Cgen writes it, but of the unit alone;
   with the functions of other units it calls, and the instances it
   requests of the shared part. With [part], the shared part's C instead:
   those instances (each a function's key, name and type arguments) and
   what they reach, every other function another unit's. *)
let unit_c ?(tests = false) ?roots ?part (items : Ast.item list) u =
  let prelude = Hashtbl.create 64 in
  List.iter (function Ast.IFn d -> Hashtbl.replace prelude d.fn_name () | _ -> ()) (Prelude.items ());
  let root =
    match roots with
    | Some rs -> let t = Hashtbl.create 64 in List.iter (fun n -> Hashtbl.replace t n ()) rs; fun n -> Hashtbl.mem t n
    | None -> fun n -> (not (Hashtbl.mem prelude n)) && unit_name n = u
  in
  (match part with
   | Some rs ->
     Lower.unit_of := Some (fun n -> Hashtbl.mem prelude n);
     Lower.shared_part := true;
     Lower.part_roots := List.map (fun (_, n, t) -> (n, t)) rs
   | None ->
     Lower.unit_of := Some (fun n -> Hashtbl.mem prelude n || unit_name n = u);
     Lower.roots_of := Some root);
  Cgen.unit_mode := true;
  Fun.protect
    ~finally:(fun () ->
      Lower.unit_of := None; Lower.roots_of := None; Lower.shared_part := false; Lower.part_roots := [];
      Lower.externs := []; Lower.extern_names := []; Lower.requests := []; Cgen.unit_mode := false; Hashtbl.reset Cgen.exported)
    (fun () ->
      let prog, g = Lower.lower_program ~tests items in
      Hashtbl.reset Cgen.exported;
      List.iter (fun (f : Ir.fn) -> Hashtbl.replace Cgen.exported f.fname ()) !Lower.externs;
      if part = None then
        List.iter
          (function
            | Ast.IFn d when d.fn_gen = [] && unit_name d.fn_name = u && (roots = None || root d.fn_name) ->
              Hashtbl.replace Cgen.exported (Lower.c_name d.fn_name) ()
            | _ -> ())
          items;
      let prog = Pure.cse prog in
      let prog = { prog with Ir.fns = List.map Own.fn prog.Ir.fns } in
      let requests = List.sort_uniq (fun (a, _, _) (b, _, _) -> compare a b) !Lower.requests in
      (Cgen.program g prog, List.sort_uniq compare !Lower.extern_names, requests))

(* A shared-part instance's C name. *)
let part_c_name (key, name, targs) = if targs = [] then Lower.c_name name else Lower.unit_instance_name (Lower.c_name name) key

let hex s = String.concat "" (List.map (fun c -> Printf.sprintf "%02x" (Char.code c)) (List.of_seq (String.to_seq s)))
let unhex h = String.init (String.length h / 2) (fun i -> Char.chr (int_of_string ("0x" ^ String.sub h (2 * i) 2)))

(* Whether a build is made of units: a development build (-O0), unless
   LIMEN_UNITS=0, profiling or coverage asks for the one program. *)
let units_wanted flags =
  match flags with
  | Some fs -> List.mem "-O0" fs && Sys.getenv_opt "LIMEN_UNITS" <> Some "0" && not (!Cgen.profile || !Cgen.coverage)
  | None -> false

(* The objects of a build made of units, the runtime's first, each from the
   cache or compiled now, and the libraries TLS needs (OpenSSL's when a unit
   may use it). None when the program can't be built this way (a C compiler
   that fails, nowhere to keep units): then it builds as one program.

   A module of the standard library is much larger than what a program
   uses of it, so its unit has only the functions the other units call
   (its roots) and what those reach: each unit's cache entry lists the
   functions of other units it calls, and the standard library's units are
   lowered until no unit calls a function its unit leaves out. The roots
   are in the key, so a program that starts calling another function of a
   module compiles that module's unit again. *)
let unit_objects ~flags ?(tests = false) (items : Ast.item list) : (string list * string list) option =
  match cache_dir () with
  | None -> None
  | Some dir ->
    let udir = Filename.concat dir "units" in
    (try mkdir_p udir with Sys_error _ | Unix.Unix_error _ -> ());
    let files = Hashtbl.create 64 in
    List.iter (function Ast.IFn d -> Hashtbl.replace files (unit_name d.fn_name, d.fn_span.file) () | _ -> ()) (Prelude.items () @ items);
    let own u = List.sort compare (Hashtbl.fold (fun (v, f) () acc -> if v = u then f :: acc else acc) files []) in
    (* a library's unit: the standard library's, or a dependency's *)
    let std u = List.mem_assoc u !Modules.module_pkg || List.exists (fun f -> String.starts_with ~prefix:"<std>" f) (own u) in
    let units =
      List.sort_uniq compare
        ((if tests then [ "" ] else [])
         @ List.filter_map (function Ast.IFn d when d.fn_gen = [] && d.fn_test = None -> Some (unit_name d.fn_name) | _ -> None) items)
    in
    let iface = interface_digest items in
    let tmp = Filename.temp_dir "limen-units" "" in
    Fun.protect ~finally:(fun () -> Caps.remove_tree tmp) (fun () ->
    let pch = decls_pch ~flags ~cflags:[] ~defines:"" ~tmp (Some dir) in
    let use_pch = match pch with Some p -> [ "-include-pch"; p ] | None -> [] in
    let obj_argv c o = object_command ~flags ~cflags:use_pch c o in
    let context =
      String.concat "\000"
        (("limen unit 4" :: Lazy.force self_id :: iface :: string_of_bool !Lower.lines :: string_of_bool tests :: List.sort compare !Modules.embed_digests) @ flags)
    in
    Phase.mark "units: interface";
    (* with the declarations precompiled, a unit is its own part alone *)
    let decls = if pch = None then object_mode ^ Runtime_text.header ^ "\n" else object_mode in
    let exception Fallback in
    (* a unit's or the part's C, ready to compile: [t], whether it may use TLS *)
    let ready c =
      (* a unit's C is the same with TLS or without: the runtime has it,
         and the program links OpenSSL (Native.prepare) *)
      let t = String.starts_with ~prefix:Cgen.tls_marker c in
      let c = if t then String.sub c (String.length Cgen.tls_marker) (String.length c - String.length Cgen.tls_marker) else c in
      let r = String.length Runtime_text.text in
      if not (String.starts_with ~prefix:Runtime_text.text c) then raise Fallback;
      (String.sub c r (String.length c - r), t && Openssl_config.found)
    in
    (* an object of the cache, used now: the newest, so pruning by age keeps it *)
    let have k = let o = Filename.concat dir k in if Sys.file_exists o then ((try let now = Unix.gettimeofday () in Unix.utimes o now now with Unix.Unix_error _ -> ()); true) else false in
    let read entry = try Some (String.split_on_char '\n' (In_channel.with_open_bin entry In_channel.input_all)) with Sys_error _ -> None in
    try
      (* a unit: from its entry (`Have`: its objects and whether it may use
         TLS), or lowered now (`Text`: its objects' C and names, and its
         entry); with the functions of other units it calls and the
         instances it requests *)
      let lowered = ref 0 in
      let parse lines =
        List.fold_right
          (fun l (calls, reqs) ->
            if String.starts_with ~prefix:"c " l then (String.sub l 2 (String.length l - 2) :: calls, reqs)
            else if String.starts_with ~prefix:"i " l then (calls, (Marshal.from_string (unhex (String.sub l 2 (String.length l - 2))) 0 : string * string * (string * Types.ty) list) :: reqs)
            else (calls, reqs))
          lines ([], [])
      in
      let entry_line t objs calls reqs =
        String.concat "\n"
          (((if t then "tls " else "- ") ^ String.concat " " objs)
           :: List.map (fun c -> "c " ^ c) calls
           @ List.map (fun r -> "i " ^ hex (Marshal.to_string (r : string * string * (string * Types.ty) list) [])) reqs)
      in
      let from_entry entry =
        match read entry with
        | Some (first :: rest) -> (
          match String.split_on_char ' ' first with
          | t :: objs when objs <> [] && List.for_all have objs ->
            let calls, reqs = parse rest in
            Some (`Have (List.map (Filename.concat dir) objs, t = "tls"), calls, reqs)
          | _ -> None)
        | _ -> None
      in
      let unit_of u roots =
        let srcs = List.map (fun f -> f ^ "\000" ^ Option.value (Source.text f) ~default:"") (own u) in
        let k1 = cache_key (String.concat "\000" ((u :: context :: srcs) @ ("roots" :: Option.value roots ~default:[]))) [ "unit" ] in
        let entry = Filename.concat udir k1 in
        match from_entry entry with
        | Some r -> r
        | None ->
          incr lowered;
          let c, calls, reqs = unit_c ~tests:(tests && u = "") ?roots items u in
          let c, t = ready c in
          let text = decls ^ c in
          let k2 = cache_key text (obj_argv "unit.c" "unit.o") ^ ".o" in
          (`Text ([ (text, k2) ], t, entry, entry_line t [ k2 ] calls reqs), calls, reqs)
      in
      (* the shared part: every instance the units request, and what those
         reach, split into pieces (a program's json codecs can be most of
         its C) *)
      let part_of reqs =
        let keys = List.map (fun (k, _, _) -> k) reqs in
        let k1 = cache_key (String.concat "\000" ("part" :: context :: keys)) [ "part" ] in
        let entry = Filename.concat udir ("part-" ^ k1) in
        match from_entry entry with
        | Some (r, calls, _) -> (r, calls)
        | None ->
          incr lowered;
          let c, calls, _ = unit_c ~part:reqs items "" in
          let c, t = ready c in
          let keep = List.map part_c_name reqs in
          let pieces = match split_program ~most:dev_piece_lines ~keep c with Some (_, ps) -> ps | None -> raise Fallback in
          let pieces = List.map (fun p -> let text = decls ^ p in (text, cache_key text (obj_argv "unit.c" "unit.o") ^ ".o")) pieces in
          (`Text (pieces, t, entry, entry_line t (List.map snd pieces) calls []), calls)
      in
      (* the program's units, then the standard library's, by their roots *)
      let done_ = Hashtbl.create 64 in
      let wanted : (string, (string, unit) Hashtbl.t) Hashtbl.t = Hashtbl.create 16 in
      let want calls =
        List.iter
          (fun n ->
            let v = unit_name n in
            if std v then begin
              let t = match Hashtbl.find_opt wanted v with Some t -> t | None -> let t = Hashtbl.create 16 in Hashtbl.replace wanted v t; t in
              Hashtbl.replace t n ()
            end)
          calls
      in
      List.iter
        (fun u -> if not (std u) then begin let r, calls, reqs = unit_of u None in Hashtbl.replace done_ u (r, [], reqs); want calls end)
        units;
      let part = ref None in
      let rec settle () =
        let next =
          Hashtbl.fold
            (fun v t acc ->
              let roots = List.sort compare (Hashtbl.fold (fun n () acc -> n :: acc) t []) in
              match Hashtbl.find_opt done_ v with Some (_, rs, _) when rs = roots -> acc | _ -> (v, roots) :: acc)
            wanted []
        in
        if next <> [] then begin
          List.iter (fun (v, roots) -> let r, calls, reqs = unit_of v (Some roots) in Hashtbl.replace done_ v (r, roots, reqs); want calls) (List.sort compare next);
          settle ()
        end
        else begin
          (* the part, by every request; its calls may want more of a library *)
          let reqs = Hashtbl.create 256 in
          Hashtbl.iter (fun _ (_, _, rs) -> List.iter (fun ((k, _, _) as r) -> Hashtbl.replace reqs k r) rs) done_;
          let reqs = List.sort compare (Hashtbl.fold (fun _ r acc -> r :: acc) reqs []) in
          let keys = List.map (fun (k, _, _) -> k) reqs in
          match !part with
          | Some (ks, _) when ks = keys -> ()
          | _ when reqs = [] -> part := None
          | _ ->
            let r, calls = part_of reqs in
            part := Some (keys, r);
            want calls;
            settle ()
        end
      in
      settle ();
      let plan = List.sort compare (Hashtbl.fold (fun u (r, _, _) acc -> (u, r) :: acc) done_ []) in
      let plan = plan @ (match !part with Some (_, r) -> [ ("part", r) ] | None -> []) in
      Phase.mark "units: keys and lowering" ~note:(Printf.sprintf "%d units, %d lowered" (List.length plan) !lowered);
      let made = ref [] and jobs = ref [] and tls = ref false and n = ref 0 in
      let objs =
        List.concat_map
          (fun (_, r) ->
            match r with
            | `Have (os, t) -> if t then tls := true; os
            | `Text (texts, t, entry, line) ->
              if t then tls := true;
              let os =
                List.map
                  (fun (text, k2) ->
                    let cached = Filename.concat dir k2 in
                    if Sys.file_exists cached then (cached, (k2, None))
                    else begin
                      incr n;
                      let f = Filename.concat tmp (Printf.sprintf "unit%d.c" !n) and o = Filename.concat tmp (Printf.sprintf "unit%d.o" !n) in
                      write_file f text;
                      jobs := (obj_argv f o, f ^ ".log") :: !jobs;
                      (cached, (k2, Some o))
                    end)
                  texts
              in
              made := (entry, line, List.map snd os) :: !made;
              List.map fst os)
          plan
      in
      let tls = !tls in
      (* the runtime, compiled once *)
      let rt_text = object_mode ^ (if tls then tls_defines ^ Tls_text.text else "") ^ Runtime_text.text in
      let rt_argv c o = object_command ~flags ~cflags:(if tls then Openssl_config.cflags else []) c o in
      let rt_key = cache_key rt_text (rt_argv "prog.c" "prog.o") ^ ".o" in
      let rt = Filename.concat dir rt_key in
      let rt_job = if Sys.file_exists rt then [] else [ (rt_argv (let c = Filename.concat tmp "runtime.c" in write_file c rt_text; c) (Filename.concat tmp "runtime.o"), Filename.concat tmp "runtime.log") ] in
      match run_all (rt_job @ List.rev !jobs) with
      | Error _ -> raise Fallback
      | Ok () ->
        Phase.mark "units: cc" ~note:(Printf.sprintf "%d compiled" (List.length !jobs));
        (* into the cache by a rename, so that a build running beside this one never links half an object *)
        let place o name =
          let at = Filename.concat dir name in
          let t = Filename.temp_file ~temp_dir:dir "unit-" ".part" in
          copy_file o t;
          Unix.rename t at
        in
        if rt_job <> [] then place (Filename.concat tmp "runtime.o") rt_key;
        List.iter
          (fun (entry, line, os) ->
            List.iter (fun (k2, o) -> Option.iter (fun o -> place o k2) o) os;
            write_file entry line)
          !made;
        prune ~ext:".o" dir (max object_keep (2 * List.length objs));
        prune udir (max 4000 (4 * List.length plan));
        Some (rt :: objs, if tls then Openssl_config.libs else [])
    with Fallback | Sys_error _ | Unix.Unix_error _ -> None)

(* A development build made of units. The objects stay in the cache, so on
   macOS the debug information is read from them where they are, and
   dsymutil runs only when [dsym]. *)
let build_units ~flags ?tests ?(dsym = true) (items : Ast.item list) exe : (unit, string) result option =
  match unit_objects ~flags ?tests items with
  | None -> None
  | Some (objs, tls_libs) ->
    let r = run_cc (link_command ~flags ~libs:(tls_libs @ link_flags (Ffi.libs items)) objs exe) in
    Phase.mark "units: link";
    Some (Result.map (fun () -> if dsym then keep_debug_info (Some flags) exe) r)

let build ?flags ?tests items exe =
  let entry = program_entry ~what:"build" ?tests (Option.value flags ~default:[ "-O3" ]) (link_flags (Ffi.libs items)) in
  let early =
    (* a development build links afresh, as compile_c says *)
    if needs_dsym flags then false
    else
      match Option.bind entry entry_target with
      | Some bin -> ( try copy_file bin exe; true with Sys_error _ | Unix.Unix_error _ -> false)
      | None -> false
  in
  if early then Ok () else
  let kept name = Option.iter (fun e -> write_entry e name) entry in
  let units =
    match flags with
    | Some fs when units_wanted flags -> build_units ~flags:fs ?tests items exe
    | _ -> None
  in
  match units with
  | Some r -> r
  | None ->
  match (compile_c ?flags ~libs:(Ffi.libs items) ~kept (c_source ?tests items) exe, Ffi.libs items) with
  | Ok (), _ -> Ok ()
  | Error m, [] -> Error m
  | Error m, libs ->
    (* most likely a missing library: say which ones the program links *)
    Error
      (m ^ Printf.sprintf "limen: the program links foreign libraries (%s); check that they are installed where the C compiler finds them\n"
             (String.concat ", " libs))

(* A development build for `limen run`, kept to be run where it is.
   Each is a directory in the cache, named by the same digest as a cached
   binary (the C, the flags, the compiler, the environment) plus the
   libraries, holding `program` and, on macOS, the program.dSYM that keeps
   its debug information. Running it in place matters as much as not
   compiling: macOS checks a newly written executable the first time it
   starts, which costs a new copy ~0.1 s at every run. A miss builds in a
   directory of its own and renames it into place, so a run never sees half
   a build; the newest [run_keep] are kept. With no cache, it builds in a
   temporary directory removed at exit, as before. *)
let run_keep = 50

let run_build items : (string, string) result =
  let fresh () =
    let d = Filename.temp_dir "limen-native-" "" in
    at_exit (fun () -> try Caps.remove_tree d with Sys_error _ | Unix.Unix_error _ -> ());
    let exe = Filename.concat d "program" in
    Result.map (fun () -> exe) (build ~flags:dev_flags items exe)
  in
  match cache_dir () with
  | None -> fresh ()
  | Some dir -> (
    let entry = program_entry ~what:"run" dev_flags (Ffi.libs items) in
    match Option.bind entry entry_target with
    | Some d when Sys.file_exists (Filename.concat d "program") -> Ok (Filename.concat d "program")
    | _ ->
    let libs = Ffi.libs items in
    (* made of units, a run is kept by its objects, and linking them is all
       a miss costs; the debug information stays in the cached objects *)
    let key, make =
      match if units_wanted (Some dev_flags) then unit_objects ~flags:dev_flags items else None with
      | Some (objs, tls_libs) ->
        ( cache_key (String.concat "\000" ("limen units run 1" :: objs)) (dev_flags @ ("--" :: libs)) ^ ".run",
          fun exe ->
            let r = run_cc (link_command ~flags:dev_flags ~libs:(tls_libs @ link_flags libs) objs exe) in
            Phase.mark "units: link";
            r )
      | None -> (cache_key (c_source items) (dev_flags @ ("--" :: libs)) ^ ".run", fun exe -> build ~flags:dev_flags items exe)
    in
    let remember () = Option.iter (fun e -> write_entry e key) entry in
    let d = Filename.concat dir key in
    let exe = Filename.concat d "program" in
    if Sys.file_exists exe then begin
      (try let now = Unix.gettimeofday () in Unix.utimes d now now with Unix.Unix_error _ -> ());
      remember ();
      Ok exe
    end
    else
      match (try mkdir_p dir; Some (Filename.temp_dir ~temp_dir:dir "run-" "") with Sys_error _ | Unix.Unix_error _ -> None) with
      | None -> fresh ()
      | Some tmp -> (
        match make (Filename.concat tmp "program") with
        | Error _ as e -> (try Caps.remove_tree tmp with Sys_error _ | Unix.Unix_error _ -> ()); e
        | Ok () ->
          (* another run may have put the same build in place first *)
          (try Unix.rename tmp d with Unix.Unix_error _ -> (try Caps.remove_tree tmp with Sys_error _ | Unix.Unix_error _ -> ()));
          (try
             let runs =
               Sys.readdir dir |> Array.to_list
               |> List.filter (fun f -> Filename.check_suffix f ".run")
               |> List.map (fun f -> let p = Filename.concat dir f in ((Unix.stat p).Unix.st_mtime, p))
               |> List.sort (fun (a, _) (b, _) -> compare b a)
             in
             List.iteri (fun i (_, p) -> if i >= run_keep then Caps.remove_tree p) runs
           with Sys_error _ | Unix.Unix_error _ -> ());
          if Sys.file_exists exe then (remember (); Ok exe) else fresh ()))

(* The message for a failed C compile: the compiler's output, then either
   the TLS hint (already in it) or the note that this is limen's fault. *)
let cc_failed m =
  if mentions m tls_missing then m
  else m ^ "limen: the C compiler failed (this is a bug in limen)\n"

