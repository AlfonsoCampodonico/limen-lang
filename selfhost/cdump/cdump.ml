(* Write to OUT.c the C of FILE's test binary, as `limen test --bench`
   compiles it (Native.c_source ~tests:true), after the same checks; with
   --dev after OUT as `limen test` does, with the Limen lines marked; with
   `--coverage`, as `limen test --coverage` does. When
   the program does not load or check, print the problems as `limen
   build` does and exit 1. *)
open Limen

let () =
  let file = Sys.argv.(1) and out = Sys.argv.(2) in
  (match if Array.length Sys.argv > 3 then Sys.argv.(3) else "" with
   | "--dev" -> Lower.lines := true
   | "--coverage" ->
     Lower.lines := true;
     Cgen.coverage := true
   | _ -> ());
  let src = In_channel.with_open_bin file In_channel.input_all in
  let items, ds, _ = Modules.load_and_check file src in
  List.iter (fun d -> prerr_string (Diag.render d); prerr_newline ()) (Diag.warnings ds);
  let count n what = Printf.sprintf "%d %s%s" n what (if n = 1 then "" else "s") in
  let w = List.length (Diag.warnings ds) in
  match Diag.errors ds with
  | [] ->
    (* the count of warnings, as `limen build` ends with *)
    if w > 0 then prerr_endline (count w "warning");
    if List.exists (function Ast.IFn { fn_test = Some _; _ } -> true | _ -> false) items then
      Out_channel.with_open_bin (out ^ ".c") (fun oc -> output_string oc (Native.c_source ~tests:true items))
    else print_endline "no tests"
  | errors ->
    List.iter (fun d -> prerr_string (Diag.render d); prerr_newline ()) errors;
    prerr_endline (count (List.length errors) "error" ^ if w > 0 then ", " ^ count w "warning" else "");
    exit 1
