(* Registry of loaded source texts, used to turn offsets into line/column. *)
let table : (string, string) Hashtbl.t = Hashtbl.create 8

(* Where each line of a file starts, made when an offset in it is first
   asked for: code generation asks for one at every operation that can
   panic, so counting from the start of the file each time was most of its
   time on a large program. *)
let starts : (string, int array) Hashtbl.t = Hashtbl.create 8

let add file text = Hashtbl.replace table file text; Hashtbl.remove starts file
let text file = Hashtbl.find_opt table file

let line_starts file s =
  match Hashtbl.find_opt starts file with
  | Some a -> a
  | None ->
    let acc = ref [ 0 ] in
    String.iteri (fun i c -> if c = '\n' then acc := (i + 1) :: !acc) s;
    let a = Array.of_list (List.rev !acc) in
    Hashtbl.replace starts file a;
    a

let line_col file off =
  match text file with
  | None -> (1, off + 1)
  | Some s ->
    let o = max 0 (min off (String.length s)) in
    let st = line_starts file s in
    (* the last line starting at or before o *)
    let lo = ref 0 and hi = ref (Array.length st - 1) in
    while !lo < !hi do
      let mid = (!lo + !hi + 1) / 2 in
      if st.(mid) <= o then lo := mid else hi := mid - 1
    done;
    (!lo + 1, o - st.(!lo) + 1)

let line_text file ln =
  match text file with
  | None -> ""
  | Some s ->
    (match List.nth_opt (String.split_on_char '\n' s) (ln - 1) with
     | Some l -> l
     | None -> "")

(* The text of [sp] on one line: runs of spaces and newlines become one space. *)
let one_line (sp : Span.t) =
  match text sp.file with
  | Some src when sp.lo >= 0 && sp.hi <= String.length src && sp.lo < sp.hi ->
    let b = Buffer.create (sp.hi - sp.lo) in
    let space = ref false in
    String.iter
      (fun ch ->
        match ch with
        | ' ' | '\n' | '\t' | '\r' -> space := true
        | _ ->
          if !space && Buffer.length b > 0 then Buffer.add_char b ' ';
          space := false;
          Buffer.add_char b ch)
      (String.sub src sp.lo (sp.hi - sp.lo));
    Buffer.contents b
  | _ -> "?"
