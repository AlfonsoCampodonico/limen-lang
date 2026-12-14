(* The versions git tags name, and which repository a URL is: what choosing
   packages (package.ml) and the index (registry.ml) compare.

   A version is `v1.2.3`: the `v` is optional, and so are the last two
   numbers (0), with an optional pre-release after a `-`, which comes before
   the version without it. Anything after a `+` is not compared. A tag that
   is none of that is not a version, and fits only itself. *)

type t = { nums : int * int * int; pre : string list }

let digits s = s <> "" && String.length s <= 9 && String.for_all (function '0' .. '9' -> true | _ -> false) s

let parse tag : t option =
  let t = if tag <> "" && (tag.[0] = 'v' || tag.[0] = 'V') then String.sub tag 1 (String.length tag - 1) else tag in
  let cut c s = match String.index_opt s c with Some i -> (String.sub s 0 i, Some (String.sub s (i + 1) (String.length s - i - 1))) | None -> (s, None) in
  let t, _ = cut '+' t in
  let core, pre = cut '-' t in
  let pre = match pre with Some p -> String.split_on_char '.' p | None -> [] in
  if List.mem "" pre then None
  else
    match String.split_on_char '.' core with
    | nums when not (List.for_all digits nums) -> None
    | [ a ] -> Some { nums = (int_of_string a, 0, 0); pre }
    | [ a; b ] -> Some { nums = (int_of_string a, int_of_string b, 0); pre }
    | [ a; b; c ] -> Some { nums = (int_of_string a, int_of_string b, int_of_string c); pre }
    | _ -> None

let rec compare_pre a b =
  match (a, b) with
  | [], [] -> 0
  | [], _ -> -1
  | _, [] -> 1
  | x :: xs, y :: ys ->
    let c =
      match (digits x, digits y) with
      | true, true -> compare (int_of_string x) (int_of_string y)
      | true, false -> -1
      | false, true -> 1
      | false, false -> compare x y
    in
    if c <> 0 then c else compare_pre xs ys

(* Two tags, oldest first; one that is not a version is older than any that
   is. *)
let compare_tags a b =
  match (parse a, parse b) with
  | None, None -> compare a b
  | None, Some _ -> -1
  | Some _, None -> 1
  | Some x, Some y ->
    let c = compare x.nums y.nums in
    if c <> 0 then c
    else
      (match (x.pre, y.pre) with
       | [], [] -> 0
       | [], _ -> 1
       | _, [] -> -1
       | p, q -> compare_pre p q)

(* Whether tag [got] does for someone who asks for [asked]: the same version
   or a later one with the same first number, or, while that is 0, the same
   second. *)
let compatible asked got =
  match (parse asked, parse got) with
  | Some { nums = a1, a2, _; _ }, Some { nums = g1, g2, _; _ } -> compare_tags asked got <= 0 && a1 = g1 && (a1 > 0 || a2 = g2)
  | _ -> asked = got

let prerelease tag = match parse tag with Some v -> v.pre <> [] | None -> false

(* The repository a git URL names, however it is spelled: its host in lower
   case and its path, without the scheme, the user, a final `.git` or `/`. *)
let repository url =
  let after i s = String.sub s i (String.length s - i) in
  let rest =
    match Interp_util.find_sub url "://" 0 with
    | Some i -> after (i + 3) url
    | None -> ( (* user@host:path *)
      match String.index_opt url ':' with Some i -> String.sub url 0 i ^ "/" ^ after (i + 1) url | None -> url)
  in
  let host, path = match String.index_opt rest '/' with Some i -> (String.sub rest 0 i, after i rest) | None -> (rest, "") in
  let host = match String.rindex_opt host '@' with Some i -> after (i + 1) host | None -> host in
  let rec trim p = if String.ends_with ~suffix:"/" p then trim (String.sub p 0 (String.length p - 1)) else p in
  let path = trim path in
  let path = if String.ends_with ~suffix:".git" path then trim (String.sub path 0 (String.length path - 4)) else path in
  String.lowercase_ascii host ^ path
