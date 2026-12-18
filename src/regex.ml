(* The standard library's regular expressions (src/std/regex.lmn), for the
   checker: a refined type `Str where matches "..."` has its pattern read
   here (E0141 with regex.lmn's own message when it is not one) and each
   string literal given where it is expected matched against it (E0140).
   The compiler written in Limen calls regex.lmn itself, so this is a port
   of it that must agree with it: the same syntax, the same messages, the
   same program and so the same answers. selfhost/check.sh compares the two
   on fuzz/regexes.lmn's patterns.

   Only what the checker needs is here: reading a pattern and whether a
   whole string matches. A match is decided without captures, which only
   choose between matches. *)

type node =
  | NBytes of int list
  | NSet of bool array
  | NRange of int * int
  | NCat of node list
  | NAlt of node list
  | NRep of node * int * int * bool (* min, max (-1: no limit), greedy *)
  | NGroup of node * int
  | NAssert of int (* 0 text start, 1 text end, 2 line start, 3 line end, 4 word edge, 5 not a word edge *)
  | NEmpty

type tok = TAtom of node | TOpen of int | TClose | TBar | TRep of int * int * bool

type op =
  | OpByte of int
  | OpRange of int * int
  | OpSet of bool array
  | OpSplit of int * int
  | OpJump of int
  | OpSave of int
  | OpAssert of int
  | OpDone

type t = op array

exception Bad of string

let fail msg at = raise (Bad (Printf.sprintf "regex: %s at byte %d" msg at))
let blank () = Array.make 256 false
let is_digit b = b >= 48 && b <= 57
let is_word b = is_digit b || (b >= 65 && b <= 90) || (b >= 97 && b <= 122) || b = 95

let add_class t kind neg =
  let out = Array.copy t in
  for b = 0 to 127 do
    let inside = if kind = 100 then is_digit b else if kind = 119 then is_word b else b = 32 || (b >= 9 && b <= 13) in
    if inside <> neg then out.(b) <- true
  done;
  out

let any_wide () =
  let c = NRange (128, 191) in
  NAlt [ NCat [ NRange (192, 223); c ]; NCat [ NRange (224, 239); c; c ]; NCat [ NRange (240, 247); c; c; c ] ]

let fold_case t =
  let out = Array.copy t in
  for b = 65 to 90 do
    if t.(b) || t.(b + 32) then (
      out.(b) <- true;
      out.(b + 32) <- true)
  done;
  out

let literal b fold =
  if fold && ((b >= 65 && b <= 90) || (b >= 97 && b <= 122)) then (
    let t = blank () in
    t.(b) <- true;
    NSet (fold_case t))
  else NBytes [ b ]

(* the length of the character at [i]: its UTF-8 bytes if well formed, else 1 *)
let char_len bs i =
  let len = Array.length bs in
  let b = bs.(i) in
  let n, lo, hi =
    if b >= 0xc2 && b <= 0xdf then (2, 0x80, 0xbf)
    else if b >= 0xe0 && b <= 0xef then (3, (if b = 0xe0 then 0xa0 else 0x80), if b = 0xed then 0x9f else 0xbf)
    else if b >= 0xf0 && b <= 0xf4 then (4, (if b = 0xf0 then 0x90 else 0x80), if b = 0xf4 then 0x8f else 0xbf)
    else (1, 0, 0)
  in
  if n = 1 || i + n > len || bs.(i + 1) < lo || bs.(i + 1) > hi then 1
  else
    let ok = ref true in
    for k = 2 to n - 1 do
      if bs.(i + k) < 0x80 || bs.(i + k) > 0xbf then ok := false
    done;
    if !ok then n else 1

let hex_digit b = if is_digit b then b - 48 else if b >= 97 && b <= 102 then b - 87 else if b >= 65 && b <= 70 then b - 55 else -1

let hex2 bs at =
  if at + 1 >= Array.length bs then -1
  else
    let a = hex_digit bs.(at) and b = hex_digit bs.(at + 1) in
    if a < 0 || b < 0 then -1 else (a * 16) + b

let escaped_byte b =
  match b with
  | 110 -> 10
  | 116 -> 9
  | 114 -> 13
  | 102 -> 12
  | 118 -> 11
  | 48 -> 0
  | _ -> if is_word b || b >= 128 then -1 else b

let class_byte bs i =
  let b = bs.(i) in
  if b <> 92 then (
    if b >= 128 then fail "ranges of non-ASCII characters are not supported" i;
    (b, i + 1))
  else begin
    if i + 1 >= Array.length bs then fail "trailing `\\`" i;
    let e = bs.(i + 1) in
    if e = 120 then (
      let v = hex2 bs (i + 2) in
      if v < 0 then fail "expected two hex digits after `\\x`" i;
      (v, i + 4))
    else
      let v = escaped_byte e in
      if v < 0 then fail "unknown escape in a class" i;
      (v, i + 2)
  end

let sub bs i n = List.init n (fun k -> bs.(i + k))

let lex_class bs start fold =
  let len = Array.length bs in
  let i = ref (start + 1) in
  let neg = !i < len && bs.(!i) = 94 in
  if neg then incr i;
  let t = ref (blank ()) and wide = ref [] and wide_all = ref false and first = ref true and stop = ref false in
  while not !stop do
    if !i >= len then fail "missing `]`" start;
    let b = bs.(!i) in
    if b = 93 && not !first then (
      incr i;
      stop := true)
    else begin
      first := false;
      let e = if b = 92 && !i + 1 < len then bs.(!i + 1) else -1 in
      if e = 100 || e = 119 || e = 115 then (
        t := add_class !t e false;
        i := !i + 2)
      else if e = 68 || e = 87 || e = 83 then (
        t := add_class !t (e + 32) true;
        wide_all := true;
        i := !i + 2)
      else if b >= 128 then (
        let n = char_len bs !i in
        wide := NBytes (sub bs !i n) :: !wide;
        i := !i + n;
        if !i + 1 < len && bs.(!i) = 45 && bs.(!i + 1) <> 93 then fail "ranges of non-ASCII characters are not supported" !i)
      else begin
        let lo, after = class_byte bs !i in
        i := after;
        let hi = ref lo in
        if !i + 1 < len && bs.(!i) = 45 && bs.(!i + 1) <> 93 then (
          let h, after2 = class_byte bs (!i + 1) in
          if h < lo then fail "range out of order" !i;
          hi := h;
          i := after2);
        for k = lo to !hi do
          !t.(k) <- true
        done
      end
    end
  done;
  if fold then t := fold_case !t;
  let wide = List.rev !wide in
  if neg then begin
    if wide <> [] then fail "a negated class cannot list non-ASCII characters" start;
    let c = blank () in
    for k = 0 to 127 do
      c.(k) <- not !t.(k)
    done;
    if !wide_all then (NSet c, !i) else (NAlt [ NSet c; any_wide () ], !i)
  end
  else
    let alts = (NSet !t :: wide) @ if !wide_all then [ any_wide () ] else [] in
    ((match alts with [ a ] -> a | _ -> NAlt alts), !i)

(* `{n}`, `{n,}` or `{n,m}` at [i]: (min, max, index after `}`) *)
let counted bs i =
  let len = Array.length bs in
  let j = ref (i + 1) and lo = ref 0 in
  let from = !j in
  while !j < len && is_digit bs.(!j) && !j - from < 6 do
    lo := (!lo * 10) + bs.(!j) - 48;
    incr j
  done;
  if !j = from || !j >= len then None
  else if bs.(!j) = 125 then Some (!lo, !lo, !j + 1)
  else if bs.(!j) <> 44 then None
  else begin
    incr j;
    let from2 = !j and hi = ref 0 in
    while !j < len && is_digit bs.(!j) && !j - from2 < 6 do
      hi := (!hi * 10) + bs.(!j) - 48;
      incr j
    done;
    if !j >= len || bs.(!j) <> 125 then None else Some (!lo, (if !j = from2 then -1 else !hi), !j + 1)
  end

let lex (p : string) =
  let bs = Array.init (String.length p) (fun k -> Char.code p.[k]) in
  let len = Array.length bs in
  let get k = if k >= 0 && k < len then Some bs.(k) else None in
  let toks = ref [] and names = ref [ "" ] in
  let push t = toks := t :: !toks in
  let fold = ref false and multi = ref false and dotall = ref false in
  let depth = ref 0 and open_at = ref 0 and i = ref 0 in
  let nnames () = List.length !names in
  while !i < len do
    if !depth > 250 then fail "groups nested deeper than 250" !open_at;
    let b = bs.(!i) in
    if b = 92 then begin
      if !i + 1 >= len then fail "trailing `\\`" !i;
      let e = bs.(!i + 1) in
      if e = 100 || e = 119 || e = 115 then push (TAtom (NSet (add_class (blank ()) e false)))
      else if e = 68 || e = 87 || e = 83 then push (TAtom (NAlt [ NSet (add_class (blank ()) (e + 32) true); any_wide () ]))
      else if e = 98 then push (TAtom (NAssert 4))
      else if e = 66 then push (TAtom (NAssert 5))
      else if e = 65 then push (TAtom (NAssert 0))
      else if e = 122 then push (TAtom (NAssert 1))
      else if e = 120 then (
        let v = hex2 bs (!i + 2) in
        if v < 0 then fail "expected two hex digits after `\\x`" !i;
        push (TAtom (literal v !fold));
        i := !i + 2)
      else begin
        let v = escaped_byte e in
        if v < 0 then fail (Printf.sprintf "unknown escape `\\%s`" (String.sub p (!i + 1) 1)) !i;
        push (TAtom (literal v !fold))
      end;
      i := !i + 2
    end
    else if b = 46 then (
      let t = blank () in
      for k = 0 to 127 do
        t.(k) <- k <> 10 || !dotall
      done;
      push (TAtom (NAlt [ NSet t; any_wide () ]));
      incr i)
    else if b = 91 then (
      let n, j = lex_class bs !i !fold in
      push (TAtom n);
      i := j)
    else if b = 40 then begin
      if get (!i + 1) <> Some 63 then (
        names := !names @ [ "" ];
        push (TOpen (nnames () - 1));
        incr depth;
        open_at := !i;
        incr i)
      else if get (!i + 2) = Some 58 then (
        push (TOpen 0);
        incr depth;
        open_at := !i;
        i := !i + 3)
      else if (get (!i + 2) = Some 80 && get (!i + 3) = Some 60) || (get (!i + 2) = Some 60 && get (!i + 3) <> Some 61 && get (!i + 3) <> Some 33) then begin
        let from = if bs.(!i + 2) = 80 then !i + 4 else !i + 3 in
        let close = match String.index_from_opt p from '>' with Some k -> k | None -> fail "missing `>` after a group name" !i in
        let name = String.sub p from (close - from) in
        if name = "" || String.exists (fun c -> not (is_word (Char.code c))) name || is_digit (Char.code name.[0]) then
          fail (Printf.sprintf "bad group name `%s`" name) !i;
        if List.mem name !names then fail (Printf.sprintf "duplicate group name `%s`" name) !i;
        names := !names @ [ name ];
        push (TOpen (nnames () - 1));
        incr depth;
        open_at := !i;
        i := close + 1
      end
      else begin
        let j = ref (!i + 2) in
        while !j < len && (bs.(!j) = 105 || bs.(!j) = 109 || bs.(!j) = 115) do
          if bs.(!j) = 105 then fold := true else if bs.(!j) = 109 then multi := true else dotall := true;
          incr j
        done;
        if !j = !i + 2 || get !j <> Some 41 then fail "unsupported group syntax (no lookaround or backreferences)" !i;
        i := !j + 1
      end
    end
    else if b = 41 then (
      push TClose;
      if !depth > 0 then decr depth;
      incr i)
    else if b = 124 then (
      push TBar;
      incr i)
    else if b = 42 || b = 43 || b = 63 || b = 123 then begin
      let lo = ref 0 and hi = ref (-1) and j = ref (!i + 1) and quant = ref true in
      if b = 43 then lo := 1
      else if b = 63 then hi := 1
      else if b = 123 then (
        match counted bs !i with
        | Some (a, z, after) ->
          lo := a;
          hi := z;
          j := after
        | None -> quant := false);
      if not !quant then (
        push (TAtom (NBytes [ 123 ]));
        incr i)
      else begin
        if !lo > 1000 || !hi > 1000 then fail "a repetition count above 1000" !i;
        if !hi >= 0 && !hi < !lo then fail "repetition range out of order" !i;
        let lazy_ = get !j = Some 63 in
        push (TRep (!lo, !hi, not lazy_));
        i := if lazy_ then !j + 1 else !j
      end
    end
    else if b = 94 then (
      push (TAtom (NAssert (if !multi then 2 else 0)));
      incr i)
    else if b = 36 then (
      push (TAtom (NAssert (if !multi then 3 else 1)));
      incr i)
    else if b >= 128 then (
      let n = char_len bs !i in
      push (TAtom (NBytes (sub bs !i n)));
      i := !i + n)
    else (
      push (TAtom (literal b !fold));
      incr i)
  done;
  Array.of_list (List.rev !toks)

let rec parse_alt ts i =
  let rec go j acc =
    let n, k = parse_cat ts j in
    let acc = n :: acc in
    if k < Array.length ts && ts.(k) = TBar then go (k + 1) acc else (List.rev acc, k)
  in
  let branches, j = go i [] in
  ((match branches with [ b ] -> b | bs -> NAlt bs), j)

and parse_cat ts i =
  let items = ref [] and j = ref i and stop = ref false in
  while (not !stop) && !j < Array.length ts do
    match ts.(!j) with
    | TBar | TClose -> stop := true
    | TAtom n ->
      items := n :: !items;
      incr j
    | TOpen k ->
      let inner, e = parse_alt ts (!j + 1) in
      if not (e < Array.length ts && ts.(e) = TClose) then raise (Bad "regex: missing `)`");
      items := (if k = 0 then inner else NGroup (inner, k)) :: !items;
      j := e + 1
    | TRep (lo, hi, greedy) -> (
      match !items with
      | [] -> raise (Bad "regex: a quantifier with nothing to repeat")
      | last :: rest ->
        items := NRep (last, lo, hi, greedy) :: rest;
        incr j)
  done;
  ((match List.rev !items with [] -> NEmpty | [ x ] -> x | xs -> NCat xs), !j)

let rec size n =
  let cap = 1000000 in
  let s =
    match n with
    | NBytes bs -> List.length bs
    | NCat xs -> List.fold_left (fun a x -> a + size x) 0 xs
    | NAlt xs -> List.fold_left (fun a x -> a + size x + 2) 0 xs
    | NRep (x, lo, hi, _) -> ((size x + 1) * if hi < 0 then lo + 1 else hi) + 1
    | NGroup (x, _) -> size x + 2
    | NSet _ | NRange _ | NAssert _ | NEmpty -> 1
  in
  min s cap

let emit n =
  let o = ref [||] and len = ref 0 in
  let push x =
    if !len = Array.length !o then o := Array.append !o (Array.make (max 16 !len) OpDone);
    !o.(!len) <- x;
    incr len
  in
  let set k x = !o.(k) <- x in
  let rec go n =
    match n with
    | NBytes bs -> List.iter (fun b -> push (OpByte b)) bs
    | NSet t -> push (OpSet t)
    | NRange (a, b) -> push (OpRange (a, b))
    | NAssert k -> push (OpAssert k)
    | NEmpty -> ()
    | NCat xs -> List.iter go xs
    | NAlt xs ->
      let jumps = ref [] in
      let count = List.length xs in
      List.iteri
        (fun k x ->
          if k + 1 < count then (
            let at = !len in
            push (OpSplit (at + 1, -1));
            go x;
            jumps := !len :: !jumps;
            push (OpJump (-1));
            set at (OpSplit (at + 1, !len)))
          else go x)
        xs;
      List.iter (fun j -> set j (OpJump !len)) !jumps
    | NGroup (x, g) ->
      push (OpSave (2 * g));
      go x;
      push (OpSave ((2 * g) + 1))
    | NRep (body, lo, hi, greedy) ->
      let need = if hi < 0 && lo > 0 then lo - 1 else lo in
      for _ = 1 to need do
        go body
      done;
      if hi < 0 && lo > 0 then (
        let top = !len in
        go body;
        push (if greedy then OpSplit (top, !len + 1) else OpSplit (!len + 1, top)))
      else if hi < 0 then (
        let top = !len in
        push (OpSplit (-1, -1));
        go body;
        push (OpJump top);
        set top (if greedy then OpSplit (top + 1, !len) else OpSplit (!len, top + 1)))
      else begin
        let holes = ref [] in
        for _ = lo + 1 to hi do
          holes := !len :: !holes;
          push (OpSplit (-1, -1));
          go body
        done;
        List.iter (fun h -> set h (if greedy then OpSplit (h + 1, !len) else OpSplit (!len, h + 1))) !holes
      end
  in
  push (OpSave 0);
  go n;
  push (OpSave 1);
  push OpDone;
  Array.sub !o 0 !len

(* A pattern read and compiled, or regex.lmn's message for what is wrong. *)
let compile (pattern : string) : (t, string) result =
  match
    let ts = lex pattern in
    let n, e = parse_alt ts 0 in
    if e < Array.length ts then raise (Bad "regex: unmatched `)`");
    if size n > 100000 then raise (Bad "regex: the pattern is too large");
    emit n
  with
  | ops -> Ok ops
  | exception Bad m -> Error m

(* Does the whole of [s] match? The threads at each byte are a set: which
   one is preferred matters only for captures. *)
let matches (ops : t) (s : string) =
  let n = Array.length ops and len = String.length s in
  let byte k = Char.code s.[k] in
  let word_at k = k >= 0 && k < len && is_word (byte k) in
  let assert_ok kind pos =
    match kind with
    | 0 -> pos = 0
    | 1 -> pos = len
    | 2 -> pos = 0 || byte (pos - 1) = 10
    | 3 -> pos = len || byte pos = 10
    | 4 -> word_at (pos - 1) <> word_at pos
    | _ -> word_at (pos - 1) = word_at pos
  in
  let seen = Array.make n (-1) in
  (* the instructions that read a byte (or finish) reached from [pc] at [pos] *)
  let add list gen pc pos =
    let rec go pc acc =
      if seen.(pc) = gen then acc
      else (
        seen.(pc) <- gen;
        match ops.(pc) with
        | OpJump t -> go t acc
        | OpSplit (a, b) -> go b (go a acc)
        | OpSave _ -> go (pc + 1) acc
        | OpAssert k -> if assert_ok k pos then go (pc + 1) acc else acc
        | OpByte _ | OpRange _ | OpSet _ | OpDone -> pc :: acc)
    in
    go pc list
  in
  let cur = ref (add [] 1 0 0) and found = ref false and pos = ref 0 and stop = ref false in
  while not !stop do
    let b = if !pos < len then byte !pos else -1 in
    let next =
      List.fold_left
        (fun acc pc ->
          match ops.(pc) with
          | OpByte x when b = x -> add acc (!pos + 2) (pc + 1) (!pos + 1)
          | OpRange (lo, hi) when b >= lo && b <= hi -> add acc (!pos + 2) (pc + 1) (!pos + 1)
          | OpSet t when b >= 0 && t.(b) -> add acc (!pos + 2) (pc + 1) (!pos + 1)
          | OpDone when !pos = len -> found := true; acc
          | _ -> acc)
        [] !cur
    in
    cur := next;
    if !found || !cur = [] || !pos >= len then stop := true else incr pos
  done;
  !found
