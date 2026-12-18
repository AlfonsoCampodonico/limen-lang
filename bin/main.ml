open Limen

let help_rows = String.split_on_char '\n' Help_text.commands |> List.filter ((<>) "")

let help_style color sgr text =
  if color then "\027[" ^ sgr ^ "m" ^ text ^ "\027[0m" else text

let help_color () =
  Unix.isatty Unix.stdout
  && (match Sys.getenv_opt "TERM" with None | Some "" | Some "dumb" -> false | _ -> true)
  && (match Sys.getenv_opt "NO_COLOR" with None | Some "" -> true | _ -> false)

let usage color =
  let style = help_style color in
  let row line =
    match String.split_on_char '\t' line with
    | [ name; description; _ ] ->
      "  " ^ style "36" name ^ String.make (13 - String.length name) ' ' ^ description ^ "\n"
    | _ -> "\n" ^ style "1;36" line ^ "\n"
  in
  style "1;36" "limen" ^ ": a small language where I/O needs a capability\n\n"
  ^ style "1" "usage:" ^ " limen COMMAND [OPTIONS]\n"
  ^ String.concat "" (List.map row help_rows)
  ^ "\nRun " ^ style "1" "limen COMMAND --help" ^ " for command options.\n"

let command_help color name =
  let style = help_style color in
  let command line =
    match String.split_on_char '\t' line with
    | [ command; description; args ] when command = name ->
      let args = String.map (function '\\' -> '\n' | c -> c) args in
      let syntax = "limen " ^ name ^ (if args = "-" then "" else " " ^ args) in
      let details = if name = "run" then "\n" ^ Help_text.run else "" in
      Some (style "1;36" ("limen " ^ name) ^ "\n" ^ description ^ "\n\n"
            ^ style "1" "usage:" ^ " " ^ syntax ^ "\n" ^ details)
    | _ -> None
  in
  if name = "" then None else List.find_map command help_rows

let die_usage msg =
  prerr_string (if msg = "" then usage false else "limen: " ^ msg ^ "\n\n" ^ usage false);
  exit 2

(* "1 error", "2 warnings" *)
let count n what = Printf.sprintf "%d %s%s" n what (if n = 1 then "" else "s")

(* The warnings [load] printed, which the closing count of [report] includes. *)
let warned = ref 0

(* Warnings go to stderr here, unless [keep_warnings]; the diagnostics
   returned are the errors, which stop the command. With warnings and no
   errors, their count closes them, as [report] closes errors. *)
let load ?(keep_warnings = false) file =
  let src =
    try In_channel.with_open_bin file In_channel.input_all
    with Sys_error m -> prerr_endline ("limen: " ^ m); exit 2
  in
  let items, ds, infos = Modules.load_and_check file src in
  if keep_warnings then (items, ds, infos)
  else begin
    let ws = Diag.warnings ds and errs = Diag.errors ds in
    List.iter (fun d -> prerr_string (Diag.render d); prerr_newline ()) ws;
    warned := List.length ws;
    if errs = [] && ws <> [] then prerr_endline (count !warned "warning");
    (items, errs, infos)
  end

(* The errors, then their count, with the warnings [load] printed: "2 errors,
   1 warning". *)
let report diags =
  List.iter (fun d -> prerr_string (Diag.render d); prerr_newline ()) diags;
  prerr_endline (count (List.length diags) "error" ^ if !warned > 0 then ", " ^ count !warned "warning" else "")

(* The grants a command line gives, checked here so a bad one fails before
   anything is built. The program gets them as flags; [foreign] is kept for
   the warning below. *)
type grants = {
  net : string list;
  fs : (string * bool) option; (* realpath, read-only *)
  listen : string list;
  env : string list; (* variable names, or "*" *)
  exec : string list; (* program names, or "*" *)
  foreign : string list; (* C libraries, or "*" *)
  seed : int option; (* makes Rand deterministic *)
}

let no_grants = { net = []; fs = None; listen = []; env = []; exec = []; foreign = []; seed = None }

let parse_grants args =
  List.fold_left
    (fun (g : grants) a ->
      match String.index_opt a '=' with
      | Some i when String.sub a 0 i = "net" ->
        let v = String.sub a (i + 1) (String.length a - i - 1) in
        Option.iter (fun m -> die_usage ("net grant " ^ m)) (Caps.entry_error v);
        { g with net = g.net @ [ v ] }
      | Some i when String.sub a 0 i = "fs" ->
        let v = String.sub a (i + 1) (String.length a - i - 1) in
        let dir, ro =
          if String.ends_with ~suffix:":ro" v then (String.sub v 0 (String.length v - 3), true) else (v, false)
        in
        let real = try Unix.realpath dir with Unix.Unix_error _ -> die_usage ("fs grant: no such directory " ^ dir) in
        if not (Sys.is_directory real) then die_usage ("fs grant: not a directory " ^ dir);
        { g with fs = Some (real, ro) }
      | Some i when String.sub a 0 i = "listen" ->
        let v = String.sub a (i + 1) (String.length a - i - 1) in
        Option.iter (fun m -> die_usage ("listen grant " ^ m)) (Caps.entry_error v);
        { g with listen = g.listen @ [ v ] }
      | Some i when String.sub a 0 i = "env" ->
        { g with env = g.env @ [ String.sub a (i + 1) (String.length a - i - 1) ] }
      | Some i when String.sub a 0 i = "exec" ->
        let v = String.sub a (i + 1) (String.length a - i - 1) in
        if Caps.exec_entry v = None then die_usage ("exec grant: " ^ Caps.exec_grant_help);
        { g with exec = g.exec @ [ v ] }
      | Some i when String.sub a 0 i = "foreign" ->
        (* one library, or several separated by commas: foreign=z,sqlite3 *)
        let libs = String.split_on_char ',' (String.sub a (i + 1) (String.length a - i - 1)) in
        if List.mem "" libs then die_usage "foreign grant: name C libraries, as in foreign=z or foreign=z,sqlite3";
        { g with foreign = g.foreign @ libs }
      | None when a = "no-sandbox" -> g
      | Some i when String.sub a 0 i = "seed" -> (
        match int_of_string_opt (String.sub a (i + 1) (String.length a - i - 1)) with
        | Some n -> { g with seed = Some n }
        | None -> die_usage "--seed needs an integer")
      | _ -> die_usage ("unknown grant `" ^ a ^ "`"))
    no_grants args

(* The foreign grant is full access; say so every time it is given. *)
let warn_foreign (g : grants) =
  if g.foreign <> [] then
    prerr_endline
      (Printf.sprintf "limen: warning: --grant foreign=%s is full access: C code can do anything this process can, past every other grant"
         (String.concat "," g.foreign))

(* The [grants] of the program's limen.toml, as `--grant` values. They come
   first, so flags add to them (and a --grant fs=... replaces the fs one). *)
let toml_grants file =
  match Package.load file with
  | Ok (Some p) -> List.map (fun (k, v) -> k ^ "=" ^ v) p.grants
  | Ok None -> []
  | Error d -> report [ d ]; exit 1

let rec split_grants = function
  | "--grant" :: g :: rest ->
    let gs, others = split_grants rest in
    (g :: gs, others)
  | "--seed" :: n :: rest ->
    let gs, others = split_grants rest in
    (("seed=" ^ n) :: gs, others)
  | "--no-sandbox" :: rest ->
    let gs, others = split_grants rest in
    ("no-sandbox" :: gs, others)
  | "--grant" :: [] -> die_usage "--grant needs a value"
  | x :: rest ->
    let gs, others = split_grants rest in
    (gs, x :: others)
  | [] -> ([], [])

(* Every command but `lsp` (`run`, `test`, `check`, `caps`, `build`, `fmt`,
   `lint`, `doc`, `new`, `spec`, `explain`, `mcp` and the package index commands)
   runs the compiler written in Limen
   (selfhost/limen.lmn) when there is one: `limen-compiler` next to this
   executable, links resolved, or where LIMEN_COMPILER names it.
   LIMEN_COMPILER=ocaml, or no limen-compiler, keeps them here. That is a
   development build's arrangement: a release installs the compiler
   written in Limen as `limen` and this one as `limen-lsp`, which it
   starts for `limen lsp`. selfhost/check.sh holds the two to the same output, exit
   status, --json, formatted text, MCP answers, and `run` and `test`
   results. *)
let is_program p = Sys.file_exists p && not (Sys.is_directory p)
let this_executable () = try Unix.realpath Sys.executable_name with Unix.Unix_error _ -> Sys.executable_name

(* Error: what LIMEN_COMPILER names when that is not a program. *)
let self_hosted_named () =
  match Sys.getenv_opt "LIMEN_COMPILER" with
  | Some "ocaml" -> Ok None
  | Some p when p <> "" -> if is_program p then Ok (Some p) else Error p
  | _ ->
    let p = Filename.concat (Filename.dirname (this_executable ())) "limen-compiler" in
    Ok (if Sys.file_exists p then Some p else None)

let self_hosted () =
  match self_hosted_named () with
  | Ok c -> c
  | Error p ->
    prerr_endline ("limen: LIMEN_COMPILER=" ^ p ^ " is not a program (set it to `ocaml` to use the compiler built into limen)");
    exit 2

(* Replace this process with [compiler] running [args]: its output, exit
   status and signals are the command's. It gets what this process would
   use: every file (fs=/), the environment (env=*, so git and the C compiler
   see what they would here), the C compiler, git for git dependencies, and
   readlink and pkg-config for the build cache and OpenSSL. The OS sandbox is
   off, as for this compiler, which ships with limen: on Linux a sandbox
   with a writable directory over /usr keeps the C compiler from starting.
   It finds the working directory through PWD, set here from getcwd, and git
   never stops to ask for a password. `mcp` also runs the programs an agent
   sends through this limen (`limen run`, `limen test`), which LIMEN_BIN
   names, under /bin/sh, which keeps their time limit. `run` and `test` also
   run what they build (any program): `run` becomes the program (Exec.replace),
   `test` runs the test binary once per test. [compiler_argv] is
   its command line. *)
let compiler_argv compiler args =
  let mcp = args = [ "mcp" ] in
  (* `run` becomes the program it built and `test` runs the test binary,
     wherever the build cache or the temporary directory holds them *)
  let runs = match args with ("run" | "test") :: _ -> true | _ -> false in
  let grants =
    List.concat_map (fun g -> [ "--grant"; g ])
      ([ "fs=/"; "env=*"; "exec=" ^ Native.cc (); "exec=git"; "exec=readlink"; "exec=pkg-config" ]
      @ (if mcp then [ "exec=/bin/sh" ] else [])
      @ if runs then [ "exec=*" ] else [])
  in
  (compiler :: "--no-sandbox" :: grants) @ ("--" :: args)

let hand_off compiler args =
  Unix.putenv "PWD" (Sys.getcwd ());
  (* how many C compiles a build runs at once: one for each core, which
     the compiler written in Limen cannot find out itself *)
  if Sys.getenv_opt "LIMEN_JOBS" = None then Unix.putenv "LIMEN_JOBS" (string_of_int (Native.jobs ()));
  Unix.putenv "GIT_TERMINAL_PROMPT" "0";
  if args = [ "mcp" ] then Unix.putenv "LIMEN_BIN" (try Unix.realpath Sys.executable_name with Unix.Unix_error _ -> Sys.executable_name);
  try Unix.execv compiler (Array.of_list (compiler_argv compiler args))
  with Unix.Unix_error (e, _, _) ->
    Printf.eprintf "limen: cannot run %s: %s\n" compiler (Unix.error_message e);
    exit 2

(* The command the language server lints the file at [path] with: `limen
   lint --json PATH` by the compiler written in Limen, the only one with
   `lint`. That is the `limen` that started this one as `limen-lsp` (it
   names itself in LIMEN_BIN), else the `limen` installed beside
   `limen-lsp`, else a development build's compiler (see self_hosted).
   None when there is none, and the server then reports no lints. *)
let lsp_linter path =
  let me = this_executable () in
  let lint = [ "lint"; "--json"; path ] in
  let beside = Filename.concat (Filename.dirname me) "limen" in
  match Sys.getenv_opt "LIMEN_BIN" with
  | Some p when is_program p && (try Unix.realpath p with Unix.Unix_error _ -> p) <> me -> Some (p :: lint)
  | _ ->
    if Filename.basename me = "limen-lsp" && is_program beside then Some (beside :: lint)
    else (match self_hosted_named () with Ok (Some c) -> Some (compiler_argv c lint) | _ -> None)

(* [args] to the compiler written in Limen if there is one, else [here ()]. *)
let routed args here = match self_hosted () with Some c -> hand_off c args | None -> here ()

(* `test --coverage`: where each statement that ran starts, as (file,
   offset), from the `limen-coverage: OFFSET FILE` lines a test binary built
   with Cgen.coverage writes to stderr at exit. *)
let coverage : (string * int, unit) Hashtbl.t option ref = ref None

(* [text] without its coverage lines, which go to [coverage]. *)
let take_coverage text =
  match !coverage with
  | None -> text
  | Some ran ->
    let p = "limen-coverage: " in
    String.split_on_char '\n' text
    |> List.filter (fun l ->
           if not (String.starts_with ~prefix:p l) then true
           else begin
             let rest = String.sub l (String.length p) (String.length l - String.length p) in
             (match String.index_opt rest ' ' with
              | Some k -> (
                match int_of_string_opt (String.sub rest 0 k) with
                | Some off -> Hashtbl.replace ran (String.sub rest (k + 1) (String.length rest - k - 1), off) ()
                | None -> ())
              | None -> ());
             false
           end)
    |> String.concat "\n"

(* Run the native test binary [exe] with [args] (plus an fs grant to a fresh
   directory when [takes_fs]). Returns the exit status, stderr and seconds. *)
(* What `--seed` gave `limen test`, passed to every test binary: a test's
   `rand: Rand`, and a property test's inputs, come from it, so a run
   repeats. *)
let test_seed = ref 0

let run_test_binary exe args takes_fs =
  let err = exe ^ ".err" in
  let fd = Unix.openfile err [ Unix.O_WRONLY; Unix.O_CREAT; Unix.O_TRUNC ] 0o600 in
  (* a test that takes Fs gets a fresh directory, removed afterwards *)
  let dir = if takes_fs then Some (Caps.test_dir ()) else None in
  let grant = Array.append [| "--seed"; string_of_int !test_seed |] (match dir with Some d -> [| "--grant"; "fs=" ^ d |] | None -> [||]) in
  let start = Unix.gettimeofday () in
  let pid = Unix.create_process exe (Array.concat [ [| exe |]; args; grant ]) Unix.stdin Unix.stdout fd in
  let _, status = Unix.waitpid [] pid in
  let secs = Unix.gettimeofday () -. start in
  Option.iter Caps.remove_tree dir;
  Unix.close fd;
  (status, take_coverage (In_channel.with_open_bin err In_channel.input_all), secs)

(* A failed run's message and location, from the panic it printed. *)
let failure text =
  let lines = String.split_on_char '\n' text in
  let msg =
    match lines with
    | l :: _ when String.starts_with ~prefix:"panic: " l -> String.sub l 7 (String.length l - 7)
    | l :: _ when l <> "" -> l
    | _ -> "crashed"
  in
  let where =
    match lines with
    | _ :: w :: _ when String.starts_with ~prefix:"-->" (String.trim w) ->
      let w = String.trim w in
      String.trim (String.sub w 3 (String.length w - 3))
    | _ -> ""
  in
  (msg, where)

type bench_result = { iters : int; ns : int; allocs : int }

(* Where to build a program to run once: in a new directory, so a file an
   earlier run left behind is never in the way. Removed at exit, with what is
   built next to the program. *)
let native_exe () =
  let dir = Filename.temp_dir "limen-native-" "" in
  at_exit (fun () -> try Caps.remove_tree dir with Sys_error _ | Unix.Unix_error _ -> ());
  Filename.concat dir "program"

(* The test binary, built here: a development build, but for benchmarks,
   which measure the optimised program. *)
let build_tests items bench =
  let exe = native_exe () in
  let flags = if bench = None then Some Native.dev_flags else None in
  Lower.lines := bench = None;
  (match Native.build ?flags ~tests:true items exe with
   | Ok () -> ()
   | Error m -> prerr_string (Native.cc_failed m); exit 1);
  exe

(* Run the selected tests of the test binary [exe] (and, with [bench], the
   selected benches) each in its own process. [tests] and [benches] are
   (index, name, takes_fs). *)
let run_native_tests exe tests benches bench =
  let test_results =
    List.map
      (fun (i, name, takes_fs) ->
        let status, text, secs = run_test_binary exe [| string_of_int i |] takes_fs in
        match status with
        | Unix.WEXITED 0 -> (name, Ok (), secs)
        | _ -> (name, Error (failure text), secs))
      tests
  in
  let bench_results =
    match bench with
    | None -> []
    | Some (budget_ns, fixed) ->
      List.map
        (fun (i, name, takes_fs) ->
          let args = [| "bench"; string_of_int i; string_of_int budget_ns; string_of_int fixed |] in
          let status, text, _ = run_test_binary exe args takes_fs in
          let report =
            List.find_map
              (fun l -> let p = "limen-bench: " in if String.starts_with ~prefix:p l then Some (String.sub l (String.length p) (String.length l - String.length p)) else None)
              (String.split_on_char '\n' text)
          in
          match (status, report) with
          | Unix.WEXITED 0, Some r -> (
            match List.map int_of_string_opt (String.split_on_char ' ' r) with
            | [ Some iters; Some ns; Some allocs ] -> (name, Ok { iters; ns; allocs })
            | _ -> (name, Error ("bad benchmark report: " ^ r, "")))
          | _ -> (name, Error (failure text)))
        benches
  in
  (test_results, bench_results)

(* `--bench-time`: `1s`, `500ms`, `2m`, or `100x` for an exact count.
   Returns (budget in nanoseconds, fixed count or 0). *)
let parse_bench_time s =
  let num k = match float_of_string_opt k with Some f when f > 0. -> f | _ -> die_usage ("bad --bench-time " ^ s) in
  let cut n = String.sub s 0 (String.length s - n) in
  if String.ends_with ~suffix:"x" s then
    match int_of_string_opt (cut 1) with Some n when n > 0 -> (0, n) | _ -> die_usage ("bad --bench-time " ^ s)
  else if String.ends_with ~suffix:"ms" s then (int_of_float (num (cut 2) *. 1e6), 0)
  else if String.ends_with ~suffix:"s" s then (int_of_float (num (cut 1) *. 1e9), 0)
  else if String.ends_with ~suffix:"m" s then (int_of_float (num (cut 1) *. 60e9), 0)
  else die_usage ("--bench-time takes a duration such as 1s or 200ms, or a count such as 100x, not " ^ s)

let fmt_secs s = if s < 1.0 then Printf.sprintf "%.0fms" (s *. 1000.) else Printf.sprintf "%.2fs" s

let ns_per_op b =
  let v = float_of_int b.ns /. float_of_int (max 1 b.iters) in
  if v < 10. then Printf.sprintf "%.2f" v else if v < 100. then Printf.sprintf "%.1f" v else Printf.sprintf "%.0f" v

(* Whether the C compiler a native build uses is there. *)
let has_cc () = match Native.which (Native.cc ()) with Some p -> Sys.file_exists p | None -> false

let need_cc what =
  if not (has_cc ()) then begin
    Printf.eprintf "limen: %s needs a C compiler, and `%s` is not on the PATH: install one or set CC\n" what (Native.cc ());
    exit 2
  end

(* `--interp` ran the OCaml interpreter, deprecated in 0.9 and gone since. *)
let interp_gone () =
  prerr_endline "limen: --interp is gone: run and test build native programs (with no C compiler, run interprets the program as `limen eval` does)";
  exit 2

type test_opts = { bench : (int * int) option; pattern : string option; json : bool; coverage : bool }

let cmd_test file (o : test_opts) =
  Package.write_lock := true;
  if o.coverage && o.bench <> None then die_usage "--coverage builds the tests to count lines: leave out --bench";
  let selected n = match o.pattern with None -> true | Some p -> Interp_util.find_sub n p 0 <> None in
  let items, diags, _ = load file in
  if diags <> [] then begin
    if o.json then print_endline (Diag.list_to_json diags) else report diags;
    exit 1
  end;
  (* tests and benches are numbered in order, as the test binary numbers them *)
  let numbered bench =
    List.mapi (fun i (n, d) -> (i, n, Caps.takes_fs d))
      (List.filter_map (function Ast.IFn ({ fn_test = Some n; fn_bench = b; _ } as d) when b = bench -> Some (n, d) | _ -> None) items)
    |> List.filter (fun (_, n, _) -> selected n)
  in
  let tests = numbered false and benches = if o.bench <> None then numbered true else [] in
  if tests = [] && benches = [] then begin
    if o.json then print_endline {|{"tests":[],"benches":[],"passed":0,"failed":0}|}
    else print_endline (if o.pattern = None then "no tests" else "no tests match");
    exit 0
  end;
  let start = Unix.gettimeofday () in
  need_cc "test";
  if o.coverage then begin
    coverage := Some (Hashtbl.create 1024);
    Cgen.coverage := true
  end;
  let test_results, bench_results =
    run_native_tests (build_tests items o.bench) tests benches o.bench
  in
  let total = Unix.gettimeofday () -. start in
  let failed = List.length (List.filter (fun (_, r, _) -> Result.is_error r) test_results)
               + List.length (List.filter (fun (_, r) -> Result.is_error r) bench_results) in
  let passed = List.length test_results + List.length bench_results - failed in
  if o.json then begin
    let open Json in
    let micro t = Float.round (t *. 1e6) /. 1e6 in
    let fail_fields (m, w) = [ ("ok", Bool false); ("message", String m) ] @ if w = "" then [] else [ ("where", String w) ] in
    let tests =
      List.map
        (fun (n, r, t) ->
          Obj ([ ("name", String n) ] @ (match r with Ok () -> [ ("ok", Bool true) ] | Error e -> fail_fields e) @ [ ("seconds", Float (micro t)) ]))
        test_results
    in
    let benches =
      List.map
        (fun (n, r) ->
          Obj
            (( "name", String n )
            :: (match r with
               | Ok b ->
                 [ ("ok", Bool true); ("iterations", Int b.iters); ("ns_per_op", Float (float_of_int b.ns /. float_of_int (max 1 b.iters)));
                   ("allocs_per_op", Int (b.allocs / max 1 b.iters)) ]
               | Error e -> fail_fields e)))
        bench_results
    in
    print_endline
      (to_string
         (Obj
            ([ ("tests", List tests); ("benches", List benches); ("passed", Int passed); ("failed", Int failed); ("seconds", Float (micro total)) ]
            @
            match !coverage with
            | None -> []
            | Some ran ->
              [ ( "coverage",
                  List
                    (List.map
                       (fun (f : Coverage.file) ->
                         Obj [ ("file", String f.path); ("lines", Int f.lines); ("ran", Int f.run); ("missed", List (List.map (fun l -> Int l) f.missed)) ])
                       (Coverage.report items ran)) ) ])))
  end
  else begin
    let fail name (m, w) =
      Printf.printf "FAIL  %s\n      %s\n" name m;
      if w <> "" then Printf.printf "      --> %s\n" w
    in
    List.iter
      (fun (name, r, t) -> match r with Ok () -> Printf.printf "ok    %s (%s)\n" name (fmt_secs t) | Error e -> fail name e)
      test_results;
    let width = List.fold_left (fun w (n, _) -> max w (String.length n)) 0 bench_results in
    List.iter
      (fun (name, r) ->
        match r with
        | Ok b ->
          Printf.printf "bench %-*s %12d %12s ns/op %8d allocs/op\n" width name b.iters (ns_per_op b) (b.allocs / max 1 b.iters)
        | Error e -> fail name e)
      bench_results;
    let count n what = Printf.sprintf "%d %s%s" n what (if n = 1 then "" else if what = "bench" then "es" else "s") in
    Printf.printf "%s%s, %d failed (%s)\n"
      (count (List.length test_results) "test")
      (if bench_results = [] then "" else ", " ^ count (List.length bench_results) "bench")
      failed (fmt_secs total);
    match !coverage with Some ran -> print_string (Coverage.to_text (Coverage.report items ran)) | None -> ()
  end;
  exit (if failed = 0 then 0 else 1)

let cmd_fmt files mode =
  let changed = ref [] in
  List.iter
    (fun file ->
      let src = try In_channel.with_open_bin file In_channel.input_all with Sys_error m -> prerr_endline ("limen: " ^ m); exit 2 in
      match Fmt.format ~file src with
      | exception Diag.Fatal d -> prerr_string (Diag.render d); exit 1
      | out -> (
        match mode with
        | `Print -> print_string out
        | `Write -> if out <> src then Out_channel.with_open_bin file (fun oc -> output_string oc out)
        | `Check -> if out <> src then changed := file :: !changed))
    files;
  if mode = `Check && !changed <> [] then begin
    List.iter (fun f -> prerr_endline ("not formatted: " ^ f)) (List.rev !changed);
    exit 1
  end

(* limen new: a project to start from; --web, a small website. *)
let cmd_new args =
  let web = List.mem "--web" args in
  match List.filter (fun a -> a <> "--web") args with
  | [ dir ] when dir = "" || dir.[0] <> '-' -> (
    match Scaffold.create ~web dir with
    | Ok _ ->
      let main = Filename.concat dir "main.lmn" in
      print_string
        (Printf.sprintf "created %s%s

  limen run %s
  limen test %s
" dir (if web then ", a website" else "") main main)
    | Error m -> prerr_endline ("limen: " ^ m); exit 1)
  | _ -> die_usage "new takes a DIR, and optionally --web"

(* limen doc: Markdown (or with --html, one static page) from doc comments.
   Once the arguments are known to be good, [route] may hand the command to
   the compiler written in Limen (see [routed]). *)
let cmd_doc ~route args =
  let rec go srcs std all html out = function
    | "--std" :: r -> go srcs true all html out r
    | "--all" :: r -> go srcs std true html out r
    | "--html" :: r -> go srcs std all true out r
    | "-o" :: o :: r -> go srcs std all html (Some o) r
    | "-o" :: [] -> die_usage "-o needs a file"
    | a :: _ when String.length a > 1 && a.[0] = '-' -> die_usage ("unknown doc option " ^ a)
    | a :: r -> go (srcs @ [ a ]) std all html out r
    | [] -> (srcs, std, all, html, out)
  in
  let srcs, std, all, html, out = go [] false false false None args in
  let srcs = srcs @ if std then Doc.std_names () else [] in
  if srcs = [] then die_usage "doc needs a FILE, a standard library module name, or --std";
  route ("doc" :: args) @@ fun () ->
  let mods =
    List.map
      (fun a ->
        try Doc.load ~all a with
        | Sys_error m -> prerr_endline ("limen: " ^ m); exit 2
        | Diag.Fatal d -> prerr_string (Diag.render d); exit 1)
      srcs
  in
  let text = if html then Doc.html mods else Doc.markdown mods in
  match out with
  | Some o -> Out_channel.with_open_bin o (fun oc -> output_string oc text)
  | None -> print_string text

(* Every part of the program that calls C, so it can be reviewed: C code is
   outside every capability check. One line each. *)
let c_callers (items : Ast.item list) =
  let groups =
    List.fold_left
      (fun acc it ->
        match it with
        | Ast.IFn { fn_name; fn_foreign = Some fo; _ } ->
          let m = match String.index_opt fn_name '.' with Some k -> String.sub fn_name 0 k | None -> "" in
          let libs, trusted = Option.value ~default:([], fo.ftrusted) (List.assoc_opt m acc) in
          (m, ((if List.mem fo.flib libs || fo.flib = "limen" then libs else libs @ [ fo.flib ]), trusted)) :: List.remove_assoc m acc
        | _ -> acc)
      [] items
  in
  List.map
    (fun (m, (libs, trusted)) ->
      let who =
        if m = "" then "the program itself (needs --grant foreign)"
        else if trusted then Printf.sprintf "module `%s` (standard library, trusted by src/std/limen.toml)" m
        else
          match List.assoc_opt m !Modules.module_pkg with
          | Some dep -> Printf.sprintf "module `%s` (dependency `%s`, trusted in limen.toml [trust])" m dep
          | None -> Printf.sprintf "module `%s` (the program's own, needs --grant foreign)" m
      in
      Printf.sprintf "calls C: %s: %s" who (String.concat ", " libs))
    (List.sort compare groups)

(* `limen derive FILE`: what the `@derive`s of the file's types wrote
   (Deriving), once the program checks. *)
let cmd_derive file =
  let items, diags, _ = load file in
  if Diag.errors diags <> [] then (report diags; exit 1);
  print_string (Deriving.shown file items)

let cmd_check file json =
  let items, diags, _ = load ~keep_warnings:json file in
  if json then print_endline (Diag.list_to_json diags)
  else if diags = [] then (print_endline "ok"; List.iter print_endline (c_callers items))
  else report diags;
  exit (if Diag.errors diags = [] then 0 else 1)

(* ---------- the whole project: `check` and `test` with no FILE ---------- *)

(* The .lmn files of the project around the working directory: under the
   directory of the nearest limen.toml at or above it, in every directory
   but those whose names start with `.` and those holding a limen.toml of
   their own (another package), links not followed. Paths are relative to
   the working directory (`util/strings.lmn`, `../main.lmn`), in sorted
   order, a directory's files before the files that sort after it. None
   when there is no limen.toml. *)
let project_files () =
  let rec find prefix d =
    if Sys.file_exists (Filename.concat d "limen.toml") then Some (d, prefix)
    else
      let parent = Filename.dirname d in
      if parent = d then None else find (prefix ^ "../") parent
  in
  match find "" (Sys.getcwd ()) with
  | None -> None
  | Some (dir, prefix) ->
    let rec walk rel acc =
      let full = if rel = "" then dir else Filename.concat dir rel in
      let names = try List.sort compare (Array.to_list (Sys.readdir full)) with Sys_error _ -> [] in
      List.fold_left
        (fun acc n ->
          if n = "" || n.[0] = '.' then acc
          else
            let r = if rel = "" then n else rel ^ "/" ^ n in
            let p = Filename.concat dir r in
            match (Unix.lstat p).st_kind with
            | Unix.S_DIR -> if Sys.file_exists (Filename.concat p "limen.toml") then acc else walk r acc
            | Unix.S_REG when Filename.check_suffix n ".lmn" -> (prefix ^ r) :: acc
            | _ -> acc
            | exception Unix.Unix_error _ -> acc)
        acc names
    in
    Some (List.rev (walk "" []))

(* What says whether two files' diagnostics are one: a module reached as
   `./util/more.lmn` from one file and `util/more.lmn` from another is one
   file. *)
let same_key text =
  let b = Buffer.create (String.length text) in
  let n = String.length text in
  let rec go i =
    if i < n then
      if i + 6 <= n && String.sub text i 6 = "--> ./" then (Buffer.add_string b "--> "; go (i + 6))
      else if i + 10 <= n && String.sub text i 10 = "\"file\":\"./" then (Buffer.add_string b "\"file\":\""; go (i + 10))
      else (Buffer.add_char b text.[i]; go (i + 1))
  in
  go 0;
  Buffer.contents b

let no_project what = die_usage (what ^ " needs a FILE, or a limen.toml in this directory or above it")

(* Load and check one file of the project, as `check FILE` does. *)
let load_project_file file =
  let src =
    try In_channel.with_open_bin file In_channel.input_all
    with Sys_error m -> prerr_endline ("limen: " ^ m); exit 2
  in
  (* the program's own files only: a build finds its binary by the files
     the loader read (Native.inputs_digest), and the last file's must not
     be taken for this one's *)
  let read = Hashtbl.fold (fun f _ acc -> if String.starts_with ~prefix:"<" f then acc else f :: acc) Source.table [] in
  List.iter (Hashtbl.remove Source.table) read;
  Modules.load_and_check file src

(* `check` with no FILE: every file of the project checked as `check FILE`
   checks it, as its own program, so a module's tests are checked too. A
   diagnostic two files share (in a module both use) is said once. *)
let check_project json =
  let files = match project_files () with Some fs -> fs | None -> no_project "check" in
  let seen = Hashtbl.create 64 in
  let fresh text = let key = same_key text in if Hashtbl.mem seen key then false else (Hashtbl.add seen key (); true) in
  let errors = ref 0 and warnings = ref 0 and bad = ref 0 in
  let said = ref [] and callers = ref [] in
  List.iter
    (fun file ->
      let items, ds, _ = load_project_file file in
      let errs = Diag.errors ds in
      if errs <> [] then incr bad;
      if json then List.iter (fun d -> let j = Diag.to_json d in if fresh j then said := j :: !said) ds
      else
        List.iter
          (fun (d : Diag.t) ->
            let r = Diag.render d in
            if fresh r then begin
              prerr_string r;
              prerr_newline ();
              if d.severity = Diag.Error then incr errors else incr warnings
            end)
          (Diag.warnings ds @ errs);
      if errs = [] then List.iter (fun l -> if not (List.mem l !callers) then callers := l :: !callers) (c_callers items))
    files;
  if json then print_endline ("{\"diagnostics\":[" ^ String.concat "," (List.rev !said) ^ "]}")
  else if !bad = 0 then begin
    if !warnings > 0 then prerr_endline (count !warnings "warning");
    print_endline (Printf.sprintf "ok (%s)" (count (List.length files) "file"));
    List.iter print_endline (List.rev !callers)
  end
  else
    prerr_endline
      (Printf.sprintf "%s%s in %d of %s" (count !errors "error")
         (if !warnings > 0 then ", " ^ count !warnings "warning" else "")
         !bad (count (List.length files) "file"));
  exit (if !bad = 0 then 0 else 1)

(* `test` with no FILE: every file of the project, each built and tested
   as `test FILE` does, as its own program, with one report and one exit
   status. A test is named by its file and its name (`util/more.lmn:
   bang`); a file that does not check counts as one failure, its
   diagnostics on stderr. *)
let test_project (o : test_opts) =
  Package.write_lock := true;
  if o.coverage then die_usage "--coverage takes a FILE";
  let files = match project_files () with Some fs -> fs | None -> no_project "test" in
  let selected n = match o.pattern with None -> true | Some p -> Interp_util.find_sub n p 0 <> None in
  let start = Unix.gettimeofday () in
  let seen = Hashtbl.create 64 in
  let fresh text = let key = same_key text in if Hashtbl.mem seen key then false else (Hashtbl.add seen key (); true) in
  (* in file order: Error (file, diagnostics) for a file that does not
     check, Ok (file, tests, benches) for one with something selected *)
  let runs =
    List.filter_map
      (fun file ->
        let items, ds, _ = load_project_file file in
        List.iter (fun d -> let r = Diag.render d in if fresh r then (prerr_string r; prerr_newline ())) (Diag.warnings ds);
        let errs = Diag.errors ds in
        if errs <> [] then begin
          if not o.json then List.iter (fun d -> let r = Diag.render d in if fresh r then (prerr_string r; prerr_newline ())) errs;
          (* the JSON now, while the file's text is at hand for the lines *)
          Some (Error (file, errs, Diag.list_to_json errs))
        end
        else
          let numbered bench =
            List.mapi (fun i (n, d) -> (i, n, Caps.takes_fs d))
              (List.filter_map (function Ast.IFn ({ fn_test = Some n; fn_bench = b; _ } as d) when b = bench -> Some (n, d) | _ -> None) items)
            |> List.filter (fun (_, n, _) -> selected n)
          in
          let tests = numbered false and benches = if o.bench <> None then numbered true else [] in
          if tests = [] && benches = [] then None
          else begin
            need_cc "test";
            let t, b = run_native_tests (build_tests items o.bench) tests benches o.bench in
            Some (Ok (file, t, b))
          end)
      files
  in
  let total = Unix.gettimeofday () -. start in
  let tests = List.concat_map (function Ok (f, t, _) -> List.map (fun x -> (f, x)) t | Error _ -> []) runs in
  let benches = List.concat_map (function Ok (f, _, b) -> List.map (fun x -> (f, x)) b | Error _ -> []) runs in
  let broken = List.filter_map (function Error (f, ds, j) -> Some (f, ds, j) | Ok _ -> None) runs in
  let failed =
    List.length (List.filter (fun (_, (_, r, _)) -> Result.is_error r) tests)
    + List.length (List.filter (fun (_, (_, r)) -> Result.is_error r) benches)
    + List.length broken
  in
  let passed = List.length tests + List.length benches + List.length broken - failed in
  if o.json then begin
    let open Json in
    let micro t = Float.round (t *. 1e6) /. 1e6 in
    let fail_fields (m, w) = [ ("ok", Bool false); ("message", String m) ] @ if w = "" then [] else [ ("where", String w) ] in
    let tests =
      List.map
        (fun (f, (n, r, t)) ->
          Obj ([ ("file", String f); ("name", String n) ] @ (match r with Ok () -> [ ("ok", Bool true) ] | Error e -> fail_fields e) @ [ ("seconds", Float (micro t)) ]))
        tests
    in
    let benches =
      List.map
        (fun (f, (n, r)) ->
          Obj
            (("file", String f) :: ( "name", String n )
            :: (match r with
               | Ok b ->
                 [ ("ok", Bool true); ("iterations", Int b.iters); ("ns_per_op", Float (float_of_int b.ns /. float_of_int (max 1 b.iters)));
                   ("allocs_per_op", Int (b.allocs / max 1 b.iters)) ]
               | Error e -> fail_fields e)))
        benches
    in
    (* a file that does not check, with its diagnostics as `check --json` gives them *)
    let errors = List.map (fun (f, _, j) -> "{\"file\":" ^ to_string (String f) ^ "," ^ String.sub j 1 (String.length j - 1)) broken in
    let body =
      to_string (Obj [ ("tests", List tests); ("benches", List benches); ("passed", Int passed); ("failed", Int failed); ("seconds", Float (micro total)) ])
    in
    print_endline ("{\"errors\":[" ^ String.concat "," errors ^ "]," ^ String.sub body 1 (String.length body - 1))
  end
  else begin
    let fail name (m, w) =
      Printf.printf "FAIL  %s\n      %s\n" name m;
      if w <> "" then Printf.printf "      --> %s\n" w
    in
    List.iter
      (function
        | Error (f, ds, _) -> Printf.printf "FAIL  %s\n      %s\n" f (count (List.length ds) "error")
        | Ok (f, t, _) ->
          List.iter
            (fun (name, r, secs) ->
              let name = f ^ ": " ^ name in
              match r with Ok () -> Printf.printf "ok    %s (%s)\n" name (fmt_secs secs) | Error e -> fail name e)
            t)
      runs;
    let width = List.fold_left (fun w (f, (n, _)) -> max w (String.length f + 2 + String.length n)) 0 benches in
    List.iter
      (fun (f, (name, r)) ->
        let name = f ^ ": " ^ name in
        match r with
        | Ok b -> Printf.printf "bench %-*s %12d %12s ns/op %8d allocs/op\n" width name b.iters (ns_per_op b) (b.allocs / max 1 b.iters)
        | Error e -> fail name e)
      benches;
    if runs = [] then print_endline (if o.pattern = None then "no tests" else "no tests match")
    else begin
      let count n what = Printf.sprintf "%d %s%s" n what (if n = 1 then "" else if what = "bench" then "es" else "s") in
      Printf.printf "%s%s in %s, %d failed (%s)\n"
        (count (List.length tests) "test")
        (if benches = [] then "" else ", " ^ count (List.length benches) "bench")
        (count (List.length runs) "file")
        failed (fmt_secs total)
    end
  end;
  exit (if failed = 0 then 0 else 1)

(* `limen caps` lists the program's own functions; with --all, those of the
   standard library and the dependencies too, and with --json all of them.
   Functions the compiler writes (`json.to$4`) are never listed. A function
   is the program's own when its module (the name before the first `.`) is
   neither a standard library module nor a dependency's. *)
let listed all (i : Check.fn_info) =
  (not (String.contains i.name '$'))
  && (all
     ||
     match String.index_opt i.name '.' with
     | None -> true
     | Some k ->
       let m = String.sub i.name 0 k in
       not (List.mem_assoc m !Modules.std_loaded || List.mem_assoc m !Modules.module_pkg))

let cmd_caps file all json =
  let items, diags, infos = load file in
  if diags <> [] then (report diags; exit 1);
  let packages = !Modules.packages in
  let users = Modules.c_users items in
  let libs (d : Package.dep) = Option.value ~default:[] (List.assoc_opt d.dname users) in
  let infos = List.filter (listed (all || json)) infos in
  let caps_str (i : Check.fn_info) = List.map Types.cap_name i.caps in
  (* a capability held through a struct or enum says where: `Net (via Client.net)` *)
  let caps_via (i : Check.fn_info) = List.map (Check.cap_text i) i.caps in
  if json then begin
    let one (i : Check.fn_info) =
      Printf.sprintf {|{"name":%s,"caps":[%s],"via":{%s},"callbacks":%b,%s"shares":%b,"pure":%b,"pure_if":[%s],"libs":[%s]}|} (Diag.jstr i.name)
        (String.concat "," (List.map Diag.jstr (caps_str i)))
        (String.concat "," (List.map (fun (c, p) -> Diag.jstr (Types.cap_name c) ^ ":" ^ Diag.jstr p) i.via))
        i.callbacks
        (match i.callbacks_via with Some p -> Printf.sprintf {|"callbacks_via":%s,|} (Diag.jstr p) | None -> "")
        i.shares
        (i.caps = [] && not i.callbacks && not i.shares)
        (String.concat "," (List.map Diag.jstr i.pure_if))
        (String.concat "," (List.map Diag.jstr (if List.mem Types.Foreign i.caps then i.libs else [])))
    in
    let strs l = String.concat "," (List.map Diag.jstr l) in
    let pkg (d : Package.dep) =
      Printf.sprintf {|{"name":%s,"version":%s,"listed":%b,"from":[%s],"caps":[%s],"libs":[%s]}|} (Diag.jstr d.dname) (Diag.jstr (Package.version_text d))
        d.listed (strs d.by) (strs d.caps) (strs (libs d))
    in
    let emb (m, path, size) = Printf.sprintf {|{"module":%s,"path":%s,"bytes":%d}|} (Diag.jstr m) (Diag.jstr path) size in
    print_endline
      ("{\"functions\":[" ^ String.concat "," (List.map one infos) ^ "],\"embed_roots\":["
      ^ String.concat "," (List.map (fun (r, _) -> Diag.jstr r) !Modules.embed_roots)
      ^ "],\"embeds\":["
      ^ String.concat "," (List.map emb (List.rev !Modules.embedded))
      ^ "],\"grants\":["
      ^ String.concat "," (List.map Diag.jstr (toml_grants file)) ^ "],\"packages\":["
      ^ String.concat "," (List.map pkg packages) ^ "]}")
  end
  else begin
    let width = List.fold_left (fun w (i : Check.fn_info) -> max w (String.length i.name)) 0 infos in
    List.iter
      (fun (i : Check.fn_info) ->
        let what =
          match (caps_via i, i.callbacks) with
          | [], _ -> Check.pure_text i
          | cs, cb -> String.concat ", " cs ^ if cb then " + callbacks" else ""
        in
        Printf.printf "%-*s  %s\n" width i.name what)
      infos;
    (* files read at compile time: changing one changes the program; the
       directories outside the package they may come from first *)
    List.iter (fun (r, _) -> Printf.printf "embed root %s\n" r) !Modules.embed_roots;
    List.iter
      (fun (m, path, size) -> Printf.printf "embeds %s (%d bytes)%s\n" path size (if m = "" then "" else " in module " ^ m))
      (List.rev !Modules.embedded);
    (* what limen.toml grants the program, narrowing included: `grant exec=git status|log` *)
    List.iter (fun g -> Printf.printf "grant %s\n" g) (toml_grants file);
    (* every package in the program, and what limen.toml lets it take *)
    List.iter
      (fun (d : Package.dep) ->
        Printf.printf "package %s%s%s: %s%s\n" d.dname
          (match Package.version_text d with "" -> "" | v -> " " ^ v)
          (if d.listed then "" else Printf.sprintf " (from %s)" (String.concat ", " d.by))
          (if d.caps = [] then "no capabilities" else String.concat ", " d.caps)
          (match libs d with [] -> "" | ls -> "; calls C: " ^ String.concat ", " ls))
      packages
  end

(* A development build ([dev]: `build --dev`, `run`) skips what only finds
   mistakes: the warnings are for `check`, `check --strict` and the editor. *)
let checked ?(dev = false) file =
  let items, diags, _ =
    if dev then (fun (items, ds, infos) -> (items, Diag.errors ds, infos)) (load ~keep_warnings:true file) else load file
  in
  if diags <> [] then (report diags; exit 1);
  if not (List.exists (function Ast.IFn d -> d.fn_name = "main" | _ -> false) items) then begin
    prerr_endline "error: no `main` function";
    exit 1
  end;
  items

let cmd_build file out dev emit_c =
  Package.write_lock := true;
  let items = checked ~dev file in
  let out = match out with Some o -> o | None -> Filename.remove_extension (Filename.basename file) in
  (* a development build marks Limen lines in its C *)
  Lower.lines := dev;
  if emit_c then Out_channel.with_open_bin (out ^ ".c") (fun oc -> output_string oc (Native.c_source items))
  else
    match Native.build ?flags:(if dev then Some Native.dev_flags else None) items out with
    | Ok () -> (try Sys.remove (out ^ ".c") with Sys_error _ -> ())
    | Error m ->
      prerr_string (Native.cc_failed m);
      exit 1

let cmd_run_native file grant_args prog_args =
  Package.write_lock := true;
  let grant_args = toml_grants file @ grant_args in
  warn_foreign (parse_grants grant_args);
  (* one fs grant: a --grant fs=... flag replaces limen.toml's *)
  let is_fs g = String.starts_with ~prefix:"fs=" g in
  let last_fs = List.fold_left (fun acc g -> if is_fs g then Some g else acc) None grant_args in
  let grant_args = List.filter (fun g -> not (is_fs g)) grant_args @ Option.to_list last_fs in
  let exe =
    let items = checked ~dev:true file in
    Lower.lines := true;
    match Native.run_build items with Ok exe -> exe | Error m -> prerr_string (Native.cc_failed m); exit 1
  in
  let args =
    List.concat_map
      (fun g ->
        if g = "no-sandbox" then [ "--no-sandbox" ]
        else if String.starts_with ~prefix:"seed=" g then [ "--seed"; String.sub g 5 (String.length g - 5) ]
        else [ "--grant"; g ])
      grant_args
    @ ("--" :: prog_args)
  in
  let pid = Unix.create_process exe (Array.of_list (exe :: args)) Unix.stdin Unix.stdout Unix.stderr in
  let _, status = Unix.waitpid [] pid in
  exit (match status with Unix.WEXITED n -> n | _ -> 1)

(* The package index commands fail with one plain sentence. *)
let registry f =
  try f () with Registry.Failed m -> prerr_endline ("limen: " ^ m); exit 1

(* The MCP server sets LIMEN_NEW_SESSION for the limen it runs an agent's
   program with (src/mcp.ml, selfhost/mcp.lmn): everything started from here
   is then one process group, which the server stops whole at its time limit.
   The `limen` a release ships does the same in src/runtime/limen_rt.c. *)
let new_session () =
  if Sys.getenv_opt "LIMEN_NEW_SESSION" = Some "1" then begin
    Unix.putenv "LIMEN_NEW_SESSION" "";
    try ignore (Unix.setsid ()) with Unix.Unix_error _ -> ()
  end

let () =
  (* A build's heap is mostly the program, which lives to the end: the
     major collector need not go round it as often (gen200's rebuild: 75 ms
     less, for a few percent more memory). OCAMLRUNPARAM still decides. *)
  if Sys.getenv_opt "OCAMLRUNPARAM" = None then Gc.set { (Gc.get ()) with space_overhead = 200 };
  new_session ();
  let args = List.tl (Array.to_list Sys.argv) in
  let name = match args with
    | [ "index"; "entry"; ("-h" | "--help") ] | [ "index"; ("-h" | "--help") ] -> "index entry"
    | [ name; ("-h" | "--help") ] -> name
    | _ -> ""
  in
  (match command_help (name <> "" && help_color ()) name with
   | Some help -> print_string help; exit 0
   | None -> ());
  match args with
  | "check" :: rest as args when List.mem "--strict" rest ->
    routed args (fun () -> die_usage "check --strict needs the compiler written in Limen (it runs limen lint's rules)")
  | [ "check" ] as args -> routed args (fun () -> check_project false)
  | [ "check"; "--json" ] as args -> routed args (fun () -> check_project true)
  | [ "check"; file ] as args -> routed args (fun () -> cmd_check file false)
  | ([ "check"; file; "--json" ] | [ "check"; "--json"; file ]) as args -> routed args (fun () -> cmd_check file true)
  | "caps" :: rest as args -> (
    let flags, files = List.partition (fun a -> a = "--all" || a = "--json") rest in
    match files with
    | [ file ] when List.length (List.sort_uniq compare flags) = List.length flags ->
      routed args (fun () -> cmd_caps file (List.mem "--all" flags) (List.mem "--json" flags))
    | _ -> die_usage "caps takes one FILE, and optionally --all and --json")
  | [ "derive"; file ] as args -> routed args (fun () -> cmd_derive file)
  | "derive" :: _ -> die_usage "derive takes one FILE"
  | [ "lsp" ] ->
    (* what the compiler written in Limen needs of the one that starts it (see hand_off) *)
    Unix.putenv "PWD" (Sys.getcwd ());
    Unix.putenv "GIT_TERMINAL_PROMPT" "0";
    Lsp.serve ~linter:lsp_linter ()
  | "eval" :: _ as args -> routed args (fun () -> die_usage "eval needs the compiler written in Limen")
  | "lint" :: _ as args -> routed args (fun () -> die_usage "lint needs the compiler written in Limen")
  | "gen" :: _ as args -> routed args (fun () -> die_usage "gen needs the compiler written in Limen")
  | ("update" | "remove" | "deps") :: _ as args ->
      routed args (fun () -> die_usage (List.hd args ^ " needs the compiler written in Limen"))
  | [ "mcp" ] as args -> routed args Mcp.serve
  | [ "spec" ] as args -> routed args (fun () -> print_string Spec_text.text)
  | "search" :: words as args -> routed args (fun () -> registry (fun () -> Registry.search words))
  | [ "add"; spec ] as args -> routed args (fun () -> registry (fun () -> Registry.add spec))
  | "add" :: _ -> die_usage "add takes one NAME or NAME@VERSION"
  | [ "index"; "entry" ] as args -> routed args (fun () -> registry (fun () -> Registry.entry (Sys.getcwd ())))
  | [ "index"; "entry"; dir ] as args -> routed args (fun () -> registry (fun () -> Registry.entry dir))
  | "index" :: _ -> die_usage "index takes `entry`, and optionally the package's directory"
  | "test" :: rest as args ->
    routed args @@ fun () ->
    let rec go file (o : test_opts) = function
      | "--native" :: r -> go file o r
      | "--interp" :: _ -> interp_gone ()
      | "--bench" :: r -> go file { o with bench = Some (Option.value o.bench ~default:(1_000_000_000, 0)) } r
      | "--bench-time" :: t :: r -> go file { o with bench = Some (parse_bench_time t) } r
      | "--run" :: p :: r -> go file { o with pattern = Some p } r
      | "--json" :: r -> go file { o with json = true } r
      | "--coverage" :: r -> go file { o with coverage = true } r
      | "--seed" :: n :: r -> (
        match int_of_string_opt n with Some n -> test_seed := n; go file o r | None -> die_usage "--seed needs an integer")
      | ("--bench-time" | "--run" | "--seed") :: [] -> die_usage "--bench-time, --run and --seed need a value"
      | a :: _ when String.length a > 1 && a.[0] = '-' -> die_usage ("unknown test option " ^ a)
      | f :: r when file = None -> go (Some f) o r
      | _ :: _ -> die_usage "test takes one FILE"
      | [] -> ( match file with Some f -> cmd_test f o | None -> test_project o)
    in
    go None { bench = None; pattern = None; json = false; coverage = false } rest
  | "doc" :: rest -> cmd_doc ~route:routed rest
  | "new" :: rest as args -> routed args (fun () -> cmd_new rest)
  | "fmt" :: rest -> (
    let mode = if List.mem "--write" rest then `Write else if List.mem "--check" rest then `Check else `Print in
    if List.mem "--pub-fields" rest then die_usage "--pub-fields is gone since Limen 1.0: limen check gives a fix that marks each field a use needs as pub";
    (match List.find_opt (fun a -> String.length a > 1 && a.[0] = '-' && a <> "--write" && a <> "--check") rest with
     | Some a -> die_usage ("unknown fmt option " ^ a)
     | None -> ());
    match List.filter (fun a -> a <> "--write" && a <> "--check") rest with
    | [] -> die_usage "fmt needs at least one FILE"
    | files -> routed ("fmt" :: rest) (fun () -> cmd_fmt files mode))
  | [ "explain"; code ] as args -> routed args @@ fun () -> (
    match Diag.explain (String.uppercase_ascii code) with
    | Some t -> print_endline (String.uppercase_ascii code ^ ": " ^ t)
    | None -> die_usage ("unknown error code " ^ code))
  | "run" :: rest as args -> routed args @@ fun () -> (
    (* arguments after `--` go to the program, as `root.args()` *)
    let rec cut acc = function "--" :: r -> (List.rev acc, r) | x :: r -> cut (x :: acc) r | [] -> (List.rev acc, []) in
    let rest, prog_args = cut [] rest in
    (* --native is the default now, and still accepted *)
    let gs, rest = split_grants rest in
    if List.mem "--interp" rest then interp_gone ();
    let profile = List.mem "--profile" rest in
    match List.filter (fun a -> a <> "--native" && a <> "--profile") rest with
    | [ file ] when file <> "" && file.[0] <> '-' ->
      if not (has_cc ()) then need_cc "run"
      else begin
        if profile then Cgen.profile := true;
        cmd_run_native file gs prog_args
      end
    | _ -> die_usage "run needs exactly one FILE")
  | "build" :: rest ->
    let rec go file out dev emit = function
      | "-o" :: o :: r -> go file (Some o) dev emit r
      | "--dev" :: r -> go file out true emit r
      | "--profile" :: r -> Cgen.profile := true; go file out dev emit r
      | "--emit-c" :: r -> go file out dev true r
      | f :: r when file = None -> go (Some f) out dev emit r
      | [] -> (
        match file with
        | Some f -> routed ("build" :: rest) (fun () -> cmd_build f out dev emit)
        | None -> die_usage "build needs a FILE")
      | _ -> die_usage "bad build arguments"
    in
    go None None false false rest
  | [] | [ ("-h" | "--help" | "help") ] -> print_string (usage (help_color ()))
  | _ -> die_usage ""
