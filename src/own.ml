(* Ownership: insert retains and releases (Perceus-style, without reuse).

   1. Backward liveness over the structured IR (loops iterate to a fixpoint).
   2. Forward pass tracking which variables currently own their value:
      - a consuming use of a variable that is dead afterwards is a move;
        otherwise it becomes VDup (retain);
      - an owned variable is released (Drop) right after its last use, at the
        start of a branch that does not use it, and before break/continue/return.
   Moving the last use is what keeps reference counts at 1, so `xs.push` and
   `xs[i] = v` mutate in place instead of copying. *)
open Ir
module S = Set.Make (Int)

type ann = { s : stmt; out : S.t; sub : sub }
and sub = NoSub | IfSub of ablock * ablock | LoopSub of ablock | GuardSub of ablock * ablock (* handler, body *) | ScopeSub of ablock
and ablock = { stmts : ann list; lin : S.t }

let ids atoms = List.fold_left (fun acc a -> match atom_var a with Some v -> S.add v.id acc | None -> acc) S.empty atoms

let rhs_uses r = ids (consumed r @ borrowed r)

(* [refs]: the function's `mut` parameters, owned all through it and
   never released, since the caller's place keeps the value; they are
   pinned everywhere, handlers included. *)

(* [pin]: variables a defer's handler reads; they stay live at every point
   of its guarded statements, since a panic can leave them anywhere. *)
let rec live_block ~refs ?(pin = S.empty) stmts out ~brk ~cont : ablock =
  let anns, lin =
    List.fold_right
      (fun s (acc, live) ->
        let a, l = live_stmt ~refs ~pin s live ~brk ~cont in
        (a :: acc, l))
      stmts ([], S.union out pin)
  in
  { stmts = anns; lin }

and live_stmt ~refs ?(pin = S.empty) s out ~brk ~cont : ann * S.t =
  let out = S.union out pin in
  let plain l = ({ s; out; sub = NoSub }, S.union l pin) in
  match s with
  | Let (v, r) | Init (v, r) | Set (v, r, _) -> plain (S.union (S.remove v.id out) (rhs_uses r))
  | Decl v -> plain (S.remove v.id out)
  | Mutate (v, steps, m) -> plain (S.add v.id (S.union out (ids (mut_atoms m @ step_atoms steps))))
  | If (c, a, b) ->
    let ba = live_block ~refs ~pin a out ~brk ~cont and bb = live_block ~refs ~pin b out ~brk ~cont in
    ({ s; out; sub = IfSub (ba, bb) }, S.union pin (S.union (ids [ c ]) (S.union ba.lin bb.lin)))
  | Loop body ->
    let rec fix l =
      let b = live_block ~refs ~pin body l ~brk:out ~cont:l in
      if S.equal b.lin l then b else fix (S.union l b.lin)
    in
    let b = fix S.empty in
    ({ s; out; sub = LoopSub b }, S.union pin b.lin)
  | Break -> plain brk
  | Continue -> plain cont
  | Return a -> plain (ids [ a ])
  | Drop _ | GuardEnd _ | Line _ -> plain out
  | Scope (g, body) ->
    (* the deadline can stop the body anywhere; the code after reads only
       what is live after it, which the body keeps (owned flags tell the
       frame's cleanups what a stopped body still owned) *)
    let bb = live_block ~refs ~pin body out ~brk ~cont in
    ({ s; out; sub = ScopeSub bb }, S.union pin (S.union (ids [ g ]) bb.lin))
  | Guard (_, h, b) ->
    (* A panic can leave the body anywhere, and the handler then reads what
       it uses: those variables stay live, so retained and never moved or
       dropped, all through the body. *)
    let hb = live_block ~refs ~pin:refs h S.empty ~brk:S.empty ~cont:S.empty in
    let pin = S.union pin hb.lin in
    let bb = live_block ~refs ~pin b out ~brk ~cont in
    ({ s; out; sub = GuardSub (hb, bb) }, S.union pin bb.lin)

(* ---------- forward pass ---------- *)

let fn_vars : (int, var) Hashtbl.t = Hashtbl.create 64

let drops set = List.map (fun id -> Drop (Hashtbl.find fn_vars id)) (S.elements set)

(* Rewrite the consumed atoms of a statement: move or retain. *)
let consume (atoms : atom list) ~live_after ~borrowed ~owned =
  let count = Hashtbl.create 8 in
  List.iter
    (fun a -> match atom_var a with Some v -> Hashtbl.replace count v.id (1 + Option.value ~default:0 (Hashtbl.find_opt count v.id)) | None -> ())
    atoms;
  let owned = ref owned in
  let atoms =
    List.map
      (fun a ->
        match a with
        | V v ->
          let left = Hashtbl.find count v.id in
          Hashtbl.replace count v.id (left - 1);
          if S.mem v.id live_after || left > 1 || S.mem v.id borrowed || not (S.mem v.id !owned) then VDup v
          else begin
            owned := S.remove v.id !owned;
            V v
          end
        | a -> a)
      atoms
  in
  (atoms, !owned)

(* [args] with their values replaced by [xs], in order *)
let with_values args xs =
  let rest = ref xs in
  List.map
    (function
      | ByValue _ -> ( match !rest with x :: tl -> rest := tl; ByValue x | [] -> failwith "call atoms")
      | ByPlace _ as p -> p)
    args

let rewrite_rhs r ~live_after ~owned =
  (* a variable the call also borrows (VB) is retained where it is consumed *)
  let lent = List.filter_map (function VB v -> Some v.id | _ -> None) (consumed r) in
  let borrowed = S.union (ids (borrowed r)) (S.of_list lent) in
  let c atoms = consume atoms ~live_after ~borrowed ~owned in
  match r with
  | Atom a ->
    let xs, o = c [ a ] in
    (Atom (List.hd xs), o)
  | Call (n, args) ->
    let xs, o = c args in
    (Call (n, xs), o)
  | CallMut (n, args) ->
    (* the values are consumed; each place's variable and step atoms are
       borrowed, so a value that names one is retained *)
    let xs, o = c (consumed r) in
    (CallMut (n, with_values args xs), o)
  | CallClo (f, args) ->
    let xs, o = c (consumed r) in
    (CallClo (f, with_values args xs), o)
  | MkStruct (t, args) ->
    let xs, o = c args in
    (MkStruct (t, xs), o)
  | MkEnum (t, k, args) ->
    let xs, o = c args in
    (MkEnum (t, k, xs), o)
  | MkList (t, args) ->
    let xs, o = c args in
    (MkList (t, xs), o)
  | MkClosure (n, t, args) ->
    let xs, o = c args in
    (MkClosure (n, t, xs), o)
  | Spawn (g, task, t, keep) ->
    let xs, o = c [ task ] in
    (Spawn (g, List.hd xs, t, keep), o)
  | ChanSend (ch, v, sp) ->
    let xs, o = c [ v ] in
    (ChanSend (ch, List.hd xs, sp), o)
  | Select (id, ops, d, sp) ->
    let sends = List.filter_map (function SSend (_, v, _, _) -> Some v | SRecv _ | SAfter _ -> None) ops in
    let xs, o = c sends in
    let rest = ref xs in
    let ops =
      List.map
        (function
          | SSend (ch, _, t, g) -> ( match !rest with x :: r -> rest := r; SSend (ch, x, t, g) | [] -> failwith "select atoms")
          | op -> op)
        ops
    in
    (Select (id, ops, d, sp), o)
  | MkDyn (t, i, v, ms) ->
    let xs, o = c [ v ] in
    (MkDyn (t, i, List.hd xs, ms), o)
  | CallDyn (k, ps, rt, recv, args) ->
    let xs, o = c (consumed r) in
    (CallDyn (k, ps, rt, recv, with_values args xs), o)
  | r -> (r, owned)

let rec fwd_block ~refs (b : ablock) owned ~brk ~cont : stmt list * S.t =
  let entry = S.diff owned b.lin in
  let acc = ref (List.rev (drops entry)) in
  let owned = ref (S.diff owned entry) in
  List.iter
    (fun a ->
      let ss, o = fwd_stmt ~refs a !owned ~brk ~cont in
      acc := List.rev_append ss !acc;
      owned := o)
    b.stmts;
  (List.rev !acc, !owned)

and fwd_stmt ~refs (a : ann) owned ~brk ~cont : stmt list * S.t =
  let after s owned =
    let d = S.diff owned a.out in
    (s :: drops d, S.diff owned d)
  in
  match (a.s, a.sub) with
  | Let (v, r), _ ->
    let r, o = rewrite_rhs r ~live_after:a.out ~owned in
    after (Let (v, r)) (S.add v.id o)
  | Init (v, r), _ ->
    let r, o = rewrite_rhs r ~live_after:a.out ~owned in
    after (Init (v, r)) (S.add v.id o)
  | Set (v, r, flag), _ ->
    let r, o = rewrite_rhs r ~live_after:(S.remove v.id a.out) ~owned in
    flag := S.mem v.id o;
    after (Set (v, r, flag)) (S.add v.id o)
  | Decl v, _ -> ([ Decl v ], owned)
  | Mutate (v, steps, m), _ ->
    let borrowed = S.add v.id (ids (step_atoms steps)) in
    let xs, o = consume (mut_atoms m) ~live_after:a.out ~borrowed ~owned in
    let m =
      match (m, xs) with
      | MSet _, [ x ] -> MSet x
      | MPush _, [ x ] -> MPush x
      | MRemove _, [ x ] -> MRemove x
      | MPut _, [ k; x ] -> MPut (k, x)
      | MBytes (n, _, sp), xs -> MBytes (n, xs, sp)
      | MTruncate (_, sp), [ x ] -> MTruncate (x, sp)
      | MSimd (_, _, sp), [ k; x ] -> MSimd (k, x, sp)
      | _ -> failwith "mutate atoms"
    in
    after (Mutate (v, steps, m)) o
  | If (c, _, _), IfSub (ba, bb) ->
    let sa, oa = fwd_block ~refs ba owned ~brk ~cont in
    let sb, ob = fwd_block ~refs bb owned ~brk ~cont in
    ([ If (c, sa, sb) ], S.inter a.out (S.union oa ob))
  | Loop _, LoopSub b ->
    let body, _ = fwd_block ~refs b owned ~brk:a.out ~cont:b.lin in
    ([ Loop body ], S.inter owned a.out)
  | Scope (g, _), ScopeSub bb ->
    let sb, ob = fwd_block ~refs bb owned ~brk ~cont in
    ([ Scope (g, sb) ], ob)
  | Guard (n, _, _), GuardSub (hb, bb) ->
    (* the handler owns nothing from outside but the `mut` parameters: its
       uses retain, and the frame's cleanups drop the variables as the
       panic goes on *)
    let sh, _ = fwd_block ~refs hb refs ~brk:S.empty ~cont:S.empty in
    let sb, ob = fwd_block ~refs bb owned ~brk ~cont in
    (* what the handler kept alive and nothing after needs *)
    let left = S.diff ob a.out in
    (Guard (n, sh, sb) :: drops left, S.inter a.out ob)
  | Break, _ -> (drops (S.diff owned brk) @ [ Break ], S.empty)
  | Continue, _ -> (drops (S.diff owned cont) @ [ Continue ], S.empty)
  | Return x, _ ->
    let xs, o = consume [ x ] ~live_after:S.empty ~borrowed:refs ~owned in
    (drops (S.diff o refs) @ [ Return (List.hd xs) ], S.empty)
  | s, _ -> ([ s ], owned)

let rec collect_vars stmts =
  List.iter
    (fun s ->
      let add (v : var) = Hashtbl.replace fn_vars v.id v in
      match s with
      | Let (v, _) | Decl v | Init (v, _) | Set (v, _, _) | Mutate (v, _, _) | Drop v -> add v
      | If (_, a, b) -> collect_vars a; collect_vars b
      | Loop b -> collect_vars b
      | Guard (_, h, b) -> collect_vars h; collect_vars b
      | Scope (_, b) -> collect_vars b
      | _ -> ())
    stmts

let fn (f : fn) : fn =
  Hashtbl.reset fn_vars;
  List.iter (fun (v : var) -> Hashtbl.replace fn_vars v.id v) (f.params @ f.captures);
  collect_vars f.body;
  let refs = List.fold_left (fun acc (v : var) -> if v.by_ref then S.add v.id acc else acc) S.empty f.params in
  let b = live_block ~refs ~pin:refs f.body S.empty ~brk:S.empty ~cont:S.empty in
  let owned = List.fold_left (fun acc (v : var) -> if List.mem v.id f.borrowed then acc else S.add v.id acc) S.empty (f.params @ f.captures) in
  let body, _ = fwd_block ~refs b owned ~brk:S.empty ~cont:S.empty in
  { f with body }

(* ---------- borrowed parameters ---------- *)

(* A parameter its function never consumes (never moves into a value it
   makes, returns, assigns, or passes on to a parameter that consumes) is
   borrowed: a call passes the value as it is and the caller keeps it, so
   the call neither retains nor releases it. Likewise a closure's capture,
   read from the closure, which outlives the call. Only a function called
   by name alone borrows: not a closure (its parameters), a `dyn` method,
   a C callback or an entry point, which are called with values to own.
   Found for all functions together, to a fixpoint: passing a parameter on
   to one that consumes consumes it.
   A struct, tuple or enum a closure captures stays borrowed too, and the
   closure retains its own: each call would otherwise retain every field,
   whether or not it gets to the closure (the type checker passes one
   struct of 28 fields to nearly every function). *)

let can_borrow (v : var) =
  (not v.by_ref) && match v.ty with TInt | TFloat | TFloat32 | TBool | TUnit | TFixed _ | TGroup _ -> false | _ -> true

(* the functions called with values to own, by C name *)
let called_owning (p : program) =
  let names = Hashtbl.create 64 in
  let add n = Hashtbl.replace names n () in
  add p.main;
  List.iter (fun (n, _, _) -> add n) p.tests;
  List.iter (fun (n, _) -> add n) p.benches;
  let rhs = function
    | MkClosure (n, _, _) -> add n
    | MkDyn (_, _, _, ms) -> List.iter (fun (n, _, _) -> add n) ms
    | CallC (_, _, cbs, _) -> List.iter (fun (n, _, _, _) -> add n) cbs
    | _ -> ()
  in
  let rec stmts ss =
    List.iter
      (function
        | Let (_, r) | Init (_, r) | Set (_, r, _) -> rhs r
        | If (_, a, b) | Guard (_, a, b) -> stmts a; stmts b
        | Loop b | Scope (_, b) -> stmts b
        | _ -> ())
      ss
  in
  List.iter (fun (f : fn) -> stmts f.body) p.fns;
  names

(* Which arguments of a call to [n] it borrows, given [pos] (each
   function's borrowed parameters, by position). *)
let borrowed_args pos n (args : arg list) =
  match Hashtbl.find_opt pos n with
  | Some bs -> List.map2 (fun b a -> b && match a with ByValue _ -> true | ByPlace _ -> false) bs args
  | None -> List.map (fun _ -> false) args

(* The variables a call changes through a `mut` argument: one of them
   passed by value as well cannot be borrowed, since the callee would see
   the value change under it. *)
let place_vars args = S.of_list (List.concat_map (function ByPlace (v, steps) -> v.id :: List.map (fun (v : var) -> v.id) (List.filter_map atom_var (step_atoms steps)) | ByValue _ -> []) args)

(* What a statement list consumes of the variables in [cand]. *)
let consumed_vars pos cand stmts =
  let out = ref S.empty in
  let use a = match a with V v when S.mem v.id cand -> out := S.add v.id !out | _ -> () in
  let target (v : var) = if S.mem v.id cand then out := S.add v.id !out in
  let call n args = List.iter2 (fun b a -> match a with ByValue x when not b -> use x | _ -> ()) (borrowed_args pos n args) args in
  let captured = function V { ty = TNamed _; _ } -> () | a -> use a in
  let rhs = function
    | Call (n, xs) -> call n (List.map (fun x -> ByValue x) xs)
    | CallMut (n, args) -> call n args
    | MkClosure (_, _, xs) -> List.iter captured xs
    | r -> List.iter use (consumed r)
  in
  let rec go ss =
    List.iter
      (function
        | Let (_, r) | Init (_, r) -> rhs r
        | Set (v, r, _) -> target v; rhs r
        | Decl v -> target v
        | Mutate (v, _, m) -> target v; List.iter use (mut_atoms m)
        | Return a -> use a
        | If (_, a, b) | Guard (_, a, b) -> go a; go b
        | Loop b | Scope (_, b) -> go b
        | _ -> ())
      ss
  in
  go stmts;
  !out

let borrows (p : program) : program =
  let owning = called_owning p in
  let cands (f : fn) = (if f.is_closure || Hashtbl.mem owning f.fname then [] else List.filter can_borrow f.params) @ List.filter can_borrow f.captures in
  (* each function's borrowed variables, shrinking to the fixpoint *)
  let bor = Hashtbl.create 64 in
  List.iter (fun (f : fn) -> Hashtbl.replace bor f.fname (S.of_list (List.map (fun (v : var) -> v.id) (cands f)))) p.fns;
  let params = Hashtbl.create 64 in
  List.iter (fun (f : fn) -> Hashtbl.replace params f.fname f.params) p.fns;
  let pos = Hashtbl.create 64 in
  let set_pos () =
    List.iter
      (fun (f : fn) ->
        if not (f.is_closure || Hashtbl.mem owning f.fname) then
          let b = Hashtbl.find bor f.fname in
          Hashtbl.replace pos f.fname (List.map (fun (v : var) -> S.mem v.id b) f.params))
      p.fns
  in
  let rec fix () =
    set_pos ();
    let changed = ref false in
    List.iter
      (fun (f : fn) ->
        let b = Hashtbl.find bor f.fname in
        let c = consumed_vars pos b f.body in
        if not (S.is_empty c) then begin
          changed := true;
          Hashtbl.replace bor f.fname (S.diff b c)
        end)
      p.fns;
    (* a value passed where the same call changes it is the callee's own *)
    let rec conflicts ss =
      List.iter
        (function
          | Let (_, CallMut (n, args)) | Init (_, CallMut (n, args)) | Set (_, CallMut (n, args), _) ->
            let places = place_vars args in
            List.iteri
              (fun j (b, a) ->
                match a with
                | ByValue (V v) when b && S.mem v.id places ->
                  let pv : var = List.nth (Hashtbl.find params n) j in
                  let cur = Hashtbl.find bor n in
                  if S.mem pv.id cur then begin
                    changed := true;
                    Hashtbl.replace bor n (S.remove pv.id cur)
                  end
                | _ -> ())
              (List.combine (borrowed_args pos n args) args)
          | If (_, a, b) | Guard (_, a, b) -> conflicts a; conflicts b
          | Loop b | Scope (_, b) -> conflicts b
          | _ -> ())
        ss
    in
    List.iter (fun (f : fn) -> conflicts f.body) p.fns;
    if !changed then fix ()
  in
  fix ();
  (* the calls pass what is borrowed as it is *)
  let mark n args = List.map2 (fun b a -> match a with ByValue (V v) when b -> ByValue (VB v) | a -> a) (borrowed_args pos n args) args in
  let rhs = function
    | Call (n, xs) -> Call (n, List.map (function ByValue a -> a | ByPlace _ -> failwith "call") (mark n (List.map (fun x -> ByValue x) xs)))
    | CallMut (n, args) -> CallMut (n, mark n args)
    | r -> r
  in
  let rec go ss =
    List.map
      (function
        | Let (v, r) -> Let (v, rhs r)
        | Init (v, r) -> Init (v, rhs r)
        | Set (v, r, fl) -> Set (v, rhs r, fl)
        | If (c, a, b) -> If (c, go a, go b)
        | Guard (n, a, b) -> Guard (n, go a, go b)
        | Loop b -> Loop (go b)
        | Scope (g, b) -> Scope (g, go b)
        | s -> s)
      ss
  in
  let fns = List.map (fun (f : fn) -> { f with body = go f.body; borrowed = S.elements (Hashtbl.find bor f.fname) }) p.fns in
  { p with fns }

let program (p : program) =
  let p = borrows p in
  { p with fns = List.map fn p.fns }
