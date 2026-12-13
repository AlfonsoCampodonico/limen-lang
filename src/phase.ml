(* Where a command's time goes. With LIMEN_PHASES set (to anything but the
   empty string or 0), each phase of the front end and of C generation
   writes one line to stderr when it ends:

     limen: phase parse 12.3 ms (41 files)

   A phase runs from the mark before it to its own, so the lines of a
   command add up to the time between its first mark and its last. Unset,
   nothing is measured and nothing is written. selfhost/phases.lmn does the
   same for the compiler written in Limen, with the same names. *)

let on = lazy (match Sys.getenv_opt "LIMEN_PHASES" with None | Some ("" | "0") -> false | Some _ -> true)

let last = ref 0.0

(* What a second check of the program is called: "recheck". *)
let check_name = ref "check"

(* The mark a command's first phase runs from. *)
let start () = if Lazy.force on then last := Unix.gettimeofday ()

(* The phase [name] ends here; [note] says how much it did. *)
let mark ?note name =
  if Lazy.force on then begin
    let now = Unix.gettimeofday () in
    Printf.eprintf "limen: phase %s %.1f ms%s\n%!" name ((now -. !last) *. 1000.0)
      (match note with Some n -> " (" ^ n ^ ")" | None -> "");
    last := Unix.gettimeofday ()
  end
