(* Format specs in interpolation: the `.2` of `"{total:.2}"`.

   spec  = [[fill] align] ["+"] ["0"] [width] ["," | "_"] ["." precision] [kind]
   align = "<" | ">" | "^"        kind = "x" | "X" | "o" | "b" | "%"

   The parser splits the spec off the code ([split]) and refuses one that
   does not parse ([parse], E0150); the checker checks it against the
   value's type ([refusal]) and writes calls of the built-in functions
   `$fmt_pad`, `$fmt_radix` and `$fmt_float` (src/std/methods.lmn). *)

type t = {
  fill : string; (* one code point; " " when the spec gives none *)
  align : string; (* "", "<", ">" or "^" *)
  plus : bool;
  zero : bool;
  width : int;
  sep : string; (* "", "," or "_" *)
  prec : int option;
  kind : string; (* "", "x", "X", "o", "b" or "%" *)
}

(* Where the spec starts in an interpolation's code: just after its first
   `:` outside brackets, strings and comments. *)
let split (code : string) : (string * (string * int)) option =
  let n = String.length code in
  let eof () = n in
  let rec go i depth =
    if i >= n then None
    else
      match code.[i] with
      | '(' | '[' | '{' -> go (i + 1) (depth + 1)
      | ')' | ']' | '}' -> go (i + 1) (depth - 1)
      | '"' -> go (Lexer.skip_string code i eof) depth
      | '`' -> go (Lexer.skip_raw code i eof) depth
      | '/' when i + 1 < n && code.[i + 1] = '/' -> (
        match String.index_from_opt code i '\n' with Some j -> go j depth | None -> None)
      | ':' when depth = 0 -> Some (String.sub code 0 i, (String.sub code (i + 1) (n - i - 1), i + 1))
      | _ -> go (i + 1) depth
  in
  go 0 0

let forms = "a spec is `[[fill]align][+][0][width][,|_][.precision][kind]`: align `<`, `>` or `^`, kind `x`, `X`, `o`, `b` or `%`, as in `{total:.2}`, `{n:>8}`, `{id:08x}`, `{n:,}`, `{ratio:.1%}`"

(* The length in bytes of the UTF-8 code point starting with byte [c]. *)
let cp_len c = if Char.code c < 0x80 then 1 else if Char.code c < 0xe0 then 2 else if Char.code c < 0xf0 then 3 else 4

let parse (s : string) : (t, string) result =
  let n = String.length s in
  let is_align c = c = '<' || c = '>' || c = '^' in
  let fill, align, i =
    if n = 0 then (" ", "", 0)
    else
      let k = min n (cp_len s.[0]) in
      if k < n && is_align s.[k] then (String.sub s 0 k, String.make 1 s.[k], k + 1)
      else if is_align s.[0] then (" ", String.make 1 s.[0], 1)
      else (" ", "", 0)
  in
  let i = ref i in
  let accept c = if !i < n && s.[!i] = c then (incr i; true) else false in
  let digits () =
    let lo = !i in
    while !i < n && Lexer.is_digit s.[!i] do incr i done;
    if !i = lo then None else Some (String.sub s lo (!i - lo))
  in
  let plus = accept '+' in
  let zero = accept '0' in
  let width = digits () in
  let sep = if accept ',' then "," else if accept '_' then "_" else "" in
  let prec = if accept '.' then Some (digits ()) else None in
  let kind = if !i < n && String.contains "xXob%" s.[!i] then (incr i; String.make 1 s.[!i - 1]) else "" in
  if n = 0 then Error "the format spec after `:` is empty"
  else if !i < n then Error (Printf.sprintf "`%s` is not a format spec" s)
  else if zero && align <> "" then Error (Printf.sprintf "`%s` both aligns and pads with zeros" s)
  else
    match (width, prec) with
    | Some w, _ when String.length w > 4 -> Error (Printf.sprintf "the width in `%s` is over 9999" s)
    | _, Some None -> Error (Printf.sprintf "`.` in `%s` is not followed by a precision" s)
    | _, Some (Some p) when String.length p > 2 || int_of_string p > 30 -> Error (Printf.sprintf "the precision in `%s` is over 30" s)
    | _ ->
      let prec = Option.map (fun p -> int_of_string (Option.get p)) prec in
      if prec <> None && kind <> "" && kind <> "%" then Error (Printf.sprintf "`%s` gives a precision to an integer kind" s)
      else if sep = "," && kind <> "" && kind <> "%" then Error (Printf.sprintf "`%s` groups digits of base %s with `,`; use `_`, which groups them by four" s (match kind with "b" -> "2" | "o" -> "8" | _ -> "16"))
      else Ok { fill; align; plus; zero; width = Option.fold ~none:0 ~some:int_of_string width; sep; prec; kind }

type number = Integer | Floating | Other

(* What the spec asks of a value of a type of class [c], if it cannot have
   it: the words for the error. *)
let refusal (sp : t) (c : number) : string option =
  let need what = Some what in
  match c with
  | Integer when sp.prec <> None || sp.kind = "%" -> need "a `Float` or a `Float32`"
  | Floating when sp.kind <> "" && sp.kind <> "%" -> need "an integer"
  | Other when sp.kind = "%" || sp.prec <> None -> need "a `Float` or a `Float32`"
  | Other when sp.kind <> "" -> need "an integer"
  | Other when sp.plus || sp.zero || sp.sep <> "" -> need "a number"
  | _ -> None

(* The text of the spec's form that needs [refusal]'s kind of value, for the
   message: `.2`, `x`, `+`. *)
let part (sp : t) (c : number) : string =
  match c with
  | Integer -> if sp.kind = "%" then "`%`" else "a precision"
  | Floating -> "`" ^ sp.kind ^ "`"
  | Other ->
    if sp.kind = "%" then "`%`"
    else if sp.prec <> None then "a precision"
    else if sp.kind <> "" then "`" ^ sp.kind ^ "`"
    else if sp.plus then "`+`"
    else if sp.zero then "`0`"
    else "`" ^ sp.sep ^ "`"
