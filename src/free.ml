(* Free variables of an expression, and whether a closure body can return
   early (`return` or `?`) from itself. Used to decide inlining and fusion. *)
open Ast

let rec pat_binds p acc =
  match p.pdesc with
  | PBind n -> n :: acc
  | PRest (Some n) -> n :: acc
  | PVariant (_, _, args) | PTuple args | PList args | POr args -> List.fold_left (fun acc a -> pat_binds a acc) acc args
  | PStruct (_, _, fs, _) -> List.fold_left (fun acc (_, _, a) -> pat_binds a acc) acc fs
  | PAs (q, n, _) -> pat_binds q (n :: acc)
  | _ -> acc

let rec fv bound acc e =
  let go = fv bound in
  match e.edesc with
  | EIfLet _ -> failwith "conditions with a `let` are expanded when modules load"
  | EVar n -> if List.mem n bound || List.mem n acc then acc else n :: acc
  | EInt _ | EFloat _ | EBool _ | EUnit -> acc
  | EGroup (n, _, until, b) ->
    let acc = List.fold_left go acc (until_exprs until) in
    fv_block (n :: bound) acc b
  | EStr ps -> List.fold_left (fun acc -> function SPExpr x -> go acc x | SPLit _ -> acc) acc ps
  | EList es -> List.fold_left go acc es
  | EBin (_, a, b) | EIndex (a, b) | EPipe (a, b) -> go (go acc a) b
  | EUn (_, a) | ETry (a, None) | EField (a, _, _) -> go acc a
  | ETry (a, Some c) -> go (go acc a) c
  | ECall (c, args) -> List.fold_left go (go acc c) args
  | ENamed (_, _, a) | EMut a -> go acc a
  | EMethod (r, _, _, args) -> List.fold_left go (go acc r) args
  | EIf (c, b, eo) ->
    let acc = fv_block bound (go acc c) b in
    (match eo with Some x -> go acc x | None -> acc)
  | EMatch (s, arms) ->
    List.fold_left
      (fun acc a ->
        let bound = pat_binds a.apat bound in
        fv bound (match a.aguard with Some g -> fv bound acc g | None -> acc) a.abody)
      (go acc s) arms
  | EBlock b -> fv_block bound acc b
  | EClosure (ps, body) -> fv (List.map (fun (n, _, _) -> n) ps @ bound) acc body
  | EStruct (_, _, fs) -> List.fold_left (fun acc (_, _, x) -> go acc x) acc fs
  | EWith (b, fs) -> List.fold_left (fun acc (_, _, x) -> go acc x) (go acc b) fs
  | ESafe (b, x, rest, _) -> fv (x :: bound) (go acc b) rest
  | EDyn (x, _) -> go acc x
  | ESelect arms ->
    List.fold_left
      (fun acc a ->
        let acc = match a.sguard with Some g -> go acc g | None -> acc in
        match a.sop with
        | SelRecv (b, c) -> fv (match b with Some (n, _) -> n :: bound | None -> bound) (go acc c) a.sbody
        | SelSend (c, v) | SelAfter (c, v) -> go (go (go acc c) v) a.sbody
        | SelDefault -> go acc a.sbody)
      acc arms

and fv_block bound acc b =
  let bound, acc =
    List.fold_left
      (fun (bound, acc) s ->
        match s.sdesc with
        | SLet (_, n, _, _, e) -> (n :: bound, fv bound acc e)
        | SAssign (l, r) -> (bound, fv bound (fv bound acc l) r)
        | SExpr e | SYield e -> (bound, fv bound acc e)
        | SReturn (Some e) -> (bound, fv bound acc e)
        | SReturn None | SBreak | SContinue -> (bound, acc)
        | SWhile (c, body) -> (bound, fv_block bound (fv bound acc c) body)
        | SFor (n, _, e, body) -> (bound, fv_block (n :: bound) (fv bound acc e) body)
        | SDefer body -> (bound, fv_block bound acc body)
        | SLetPat _ | SForPat _ | SLetElse _ | SWhileLet _ -> failwith "destructuring is expanded when modules load"
        | SLabelled _ | SBreakTo _ | SContinueTo _ -> failwith "labels are expanded when modules load")
      (bound, acc) b.stmts
  in
  match b.tail with Some e -> fv bound acc e | None -> acc

let expr bound e = fv bound [] e

(* `return` or `?` at this closure's own level (not inside a nested closure). *)
let rec has_escape e =
  match e.edesc with
  | EIfLet _ -> failwith "conditions with a `let` are expanded when modules load"
  | ETry _ -> true
  | EClosure _ -> false
  | EVar _ | EInt _ | EFloat _ | EBool _ | EUnit -> false
  | EGroup (_, _, until, b) -> List.exists has_escape (until_exprs until) || block_escape b
  | EStr ps -> List.exists (function SPExpr x -> has_escape x | SPLit _ -> false) ps
  | EList es -> List.exists has_escape es
  | EBin (_, a, b) | EIndex (a, b) | EPipe (a, b) -> has_escape a || has_escape b
  | EUn (_, a) | EField (a, _, _) -> has_escape a
  | ECall (c, args) -> has_escape c || List.exists has_escape args
  | ENamed (_, _, a) | EMut a -> has_escape a
  | EMethod (r, _, _, args) -> has_escape r || List.exists has_escape args
  | EIf (c, b, eo) -> has_escape c || block_escape b || (match eo with Some x -> has_escape x | None -> false)
  | EMatch (s, arms) ->
    has_escape s || List.exists (fun a -> has_escape a.abody || match a.aguard with Some g -> has_escape g | None -> false) arms
  | EBlock b -> block_escape b
  | EStruct (_, _, fs) -> List.exists (fun (_, _, x) -> has_escape x) fs
  | EWith (b, fs) -> has_escape b || List.exists (fun (_, _, x) -> has_escape x) fs
  | ESafe (b, _, rest, _) -> has_escape b || has_escape rest
  | EDyn (x, _) -> has_escape x
  | ESelect arms ->
    List.exists
      (fun a ->
        has_escape a.sbody
        || (match a.sguard with Some g -> has_escape g | None -> false)
        || match a.sop with SelRecv (_, c) -> has_escape c | SelSend (c, v) | SelAfter (c, v) -> has_escape c || has_escape v | SelDefault -> false)
      arms

and block_escape b =
  List.exists
    (fun s ->
      match s.sdesc with
      | SReturn _ -> true
      | SLet (_, _, _, _, e) | SExpr e | SYield e -> has_escape e
      | SAssign (l, r) -> has_escape l || has_escape r
      | SWhile (c, body) -> has_escape c || block_escape body
      | SFor (_, _, e, body) -> has_escape e || block_escape body
      | SLetPat _ | SForPat _ | SLetElse _ | SWhileLet _ -> failwith "destructuring is expanded when modules load"
      | SLabelled _ | SBreakTo _ | SContinueTo _ -> failwith "labels are expanded when modules load"
      | SBreak | SContinue -> false
      | SDefer _ -> false (* a deferred body cannot leave (E0115) *))
    b.stmts
  || match b.tail with Some e -> has_escape e | None -> false
