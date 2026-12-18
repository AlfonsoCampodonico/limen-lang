(* Generators: a function with `yield` in its body becomes a state machine.

   Lowering writes each `yield e` as the statement
   `let _ = $yield(e)` (a [Prim "$yield"]), so that nothing after it needs to
   know about generators; this pass runs on the IR of such a function,
   before ownership, and turns it into two functions and a frame:

   - the frame, a struct `#gen_C[...]` (C the function's C name): field 0
     is the state, and each variable that is live across a resume point has
     a field of its own, an `Option` of its type, `None` while the variable
     is in use and between uses;
   - `C`, the function itself, which builds the frame with its parameters in
     state 0 and returns it boxed as `Iter[T]`;
   - `wn_C`, the frame's `next(mut self) -> Option[T]`, a loop around a
     test of the state. The code that runs from one state to the next is a
     piece of the body (a segment): it takes the variables it needs out of
     the frame, runs, and either hands out a value (`Some`, with the next
     state stored), jumps to another state, or ends (`None`, and state -1,
     so later calls end at once).

   A state starts at the beginning of the body, after each `yield`, at the
   head of a loop with a `yield` in it, and after an `if` or a loop with a
   `yield` in it. Code with no `yield` in it stays as it was, except that a
   `return` in it ends the generator and a `break` or `continue` that leaves
   it for a loop that was split into states jumps to that loop's state.
   The checker refuses a `yield` that a `defer` or a `group` waits around,
   so neither is ever split.

   Every choice here, from the order of states to the order of fields, is
   the self-hosted compiler's too (selfhost/gen.lmn): the two emit the same C. *)
open Types
module I = Ir

let is_yield = function I.Let (_, I.Prim ("$yield", _, _, _)) -> true | _ -> false

let rec has_yield (s : I.stmt) =
  match s with
  | I.Let (_, I.Prim ("$yield", _, _, _)) -> true
  | I.If (_, a, b) -> List.exists has_yield a || List.exists has_yield b
  | I.Loop b -> List.exists has_yield b
  | I.Guard (_, h, b) -> List.exists has_yield h || List.exists has_yield b
  | I.Scope (_, b) -> List.exists has_yield b
  | _ -> false

let is_generator (fn : I.fn) = List.exists has_yield fn.body

(* The translated body: plain statements, and the jumps between states. *)
type g =
  | P of I.stmt (* as it was: no jump inside *)
  | GIf of I.atom * g list * g list
  | GLoop of g list (* a loop with no `yield`: its break and continue are its own *)
  | GGuard of int * I.stmt list * g list
  | Goto of int (* store what state k needs, and run it *)
  | YieldTo of I.atom * int (* hand out the value, and resume at state k *)
  | Done (* end: state -1, None *)

(* where a list of statements goes when it ends *)
type cont = Next of int | Finish

(* the loop a break or continue leaves: kept as a loop, or split into
   states (where break goes, and the loop's head) *)
type lctx = Native | Split of int * int

module S = Set.Make (Int)

type st = {
  mutable states : (int * S.t * g list) list; (* reversed: number, initialized variables at entry, code *)
  mutable count : int;
  mutable finish : int option; (* the state that only ends, made when first needed *)
  vars : (int, I.var) Hashtbl.t;
}

let note st (v : I.var) = Hashtbl.replace st.vars v.id v

(* A new state, numbered now, its code made by [mk] once it has its number. *)
let new_state st entry mk =
  let k = st.count in
  st.count <- k + 1;
  st.states <- (k, entry, []) :: st.states;
  let code = mk k in
  st.states <- List.map (fun ((j, e, _) as x) -> if j = k then (j, e, code) else x) st.states;
  k

let finish_state st =
  match st.finish with
  | Some k -> k
  | None ->
    let k = new_state st S.empty (fun _ -> [ Done ]) in
    st.finish <- Some k;
    k

let target st = function Next k -> k | Finish -> finish_state st

(* Whether a list of statements cannot fall off its end. *)
let rec ends (ss : I.stmt list) =
  match List.rev ss with
  | (I.Break | I.Continue | I.Return _) :: _ -> true
  | I.If (_, a, b) :: _ -> ends a && ends b
  | _ -> false

(* The variables a list of statements surely initializes, seen from after it:
   its lets and inits, and those of both branches of an if inside it. *)
let rec defined (ss : I.stmt list) =
  List.fold_left
    (fun acc s ->
      match s with
      | I.Let (v, _) | I.Init (v, _) -> S.add v.id acc
      | I.If (_, a, b) -> S.union acc (both a b)
      | I.Guard (_, _, b) | I.Scope (_, b) -> S.union acc (defined b)
      | _ -> acc)
    S.empty ss

and both a b =
  match (ends a, ends b) with
  | true, true -> S.empty
  | true, false -> defined b
  | false, true -> defined a
  | false, false -> S.inter (defined a) (defined b)

let after init s =
  match s with
  | I.Let (v, _) | I.Init (v, _) -> S.add v.id init
  | I.If (_, a, b) -> S.union init (both a b)
  | I.Guard (_, _, b) | I.Scope (_, b) -> S.union init (defined b)
  | _ -> init

let rec record st (s : I.stmt) =
  match s with
  | I.Let (v, _) | I.Init (v, _) | I.Decl v | I.Set (v, _, _) | I.Mutate (v, _, _) -> note st v
  | I.If (_, a, b) -> List.iter (record st) a; List.iter (record st) b
  | I.Loop b | I.Scope (_, b) -> List.iter (record st) b
  | I.Guard (_, h, b) -> List.iter (record st) h; List.iter (record st) b
  | _ -> ()

(* A statement with no `yield` in it. *)
let rec plain st lctx (s : I.stmt) : g =
  record st s;
  match s with
  | I.If (a, x, y) ->
    let x' = List.map (plain st lctx) x in
    let y' = List.map (plain st lctx) y in
    GIf (a, x', y')
  | I.Loop b -> GLoop (List.map (plain st Native) b)
  | I.Break -> ( match lctx with Native -> P I.Break | Split (b, _) -> Goto b)
  | I.Continue -> ( match lctx with Native -> P I.Continue | Split (_, c) -> Goto c)
  | I.Return _ -> Done
  | I.Guard (n, h, b) -> GGuard (n, h, List.map (plain st lctx) b)
  | s -> P s

(* [ss], run with [init] initialized, then going on to [k]. *)
let rec split st init lctx (ss : I.stmt list) (k : cont) : g list =
  match ss with
  | [] -> ( match k with Next j -> [ Goto j ] | Finish -> [ Done ])
  | s :: rest when has_yield s ->
    let init' = after init s in
    let k' = if rest = [] then k else Next (new_state st init' (fun _ -> split st init' lctx rest k)) in
    split_one st init lctx s k'
  | s :: rest ->
    let first = plain st lctx s in
    first :: split st (after init s) lctx rest k

(* A statement with a `yield` in it, going on to [k] when it is done. *)
and split_one st init lctx (s : I.stmt) (k : cont) : g list =
  record st s;
  match s with
  | I.Let (_, I.Prim ("$yield", _, [ a ], _)) -> [ YieldTo (a, target st k) ]
  | I.If (a, x, y) ->
    (* the states of the `then` branch are numbered before the `else`'s *)
    let x' = split st init lctx x k in
    let y' = split st init lctx y k in
    [ GIf (a, x', y') ]
  | I.Loop b ->
    let brk = target st k in
    let h = new_state st init (fun h -> split st init (Split (brk, h)) b (Next h)) in
    [ Goto h ]
  | _ -> failwith "a yield the checker refuses"

(* ---------- what each state reads ---------- *)

let atom_ids atoms = List.fold_left (fun acc a -> match I.atom_var a with Some v -> S.add v.id acc | None -> acc) S.empty atoms

let rec stmt_reads (s : I.stmt) =
  match s with
  | I.Let (_, r) | I.Init (_, r) | I.Set (_, r, _) -> atom_ids (I.consumed r @ I.borrowed r)
  | I.Mutate (v, steps, m) -> S.add v.id (atom_ids (I.mut_atoms m @ I.step_atoms steps))
  | I.If (c, a, b) -> S.union (atom_ids [ c ]) (S.union (list_reads a) (list_reads b))
  | I.Loop b -> list_reads b
  | I.Return a -> atom_ids [ a ]
  | I.Scope (g, b) -> S.union (atom_ids [ g ]) (list_reads b)
  | I.Guard (_, h, b) -> S.union (list_reads h) (list_reads b)
  | I.Decl _ | I.Break | I.Continue | I.Drop _ | I.GuardEnd _ | I.Line _ -> S.empty

and list_reads ss = List.fold_left (fun acc s -> S.union acc (stmt_reads s)) S.empty ss

let rec g_reads (x : g) =
  match x with
  | P s -> stmt_reads s
  | GIf (c, a, b) -> S.union (atom_ids [ c ]) (S.union (gs_reads a) (gs_reads b))
  | GLoop b -> gs_reads b
  | GGuard (_, h, b) -> S.union (list_reads h) (gs_reads b)
  | YieldTo (a, _) -> atom_ids [ a ]
  | Goto _ | Done -> S.empty

and gs_reads xs = List.fold_left (fun acc x -> S.union acc (g_reads x)) S.empty xs

(* The variables a piece of code initializes, and those it declares: one
   declared in an earlier state is declared again where it is initialized. *)
let rec stmt_inits (s : I.stmt) =
  match s with
  | I.Init (v, _) -> ([ v ], [])
  | I.Decl v -> ([], [ v ])
  | I.If (_, a, b) -> pair_cat [ list_inits a; list_inits b ]
  | I.Loop b | I.Scope (_, b) | I.Guard (_, _, b) -> list_inits b
  | _ -> ([], [])

and list_inits ss = pair_cat (List.map stmt_inits ss)
and pair_cat ps = (List.concat_map fst ps, List.concat_map snd ps)

let rec g_inits (x : g) =
  match x with
  | P s -> stmt_inits s
  | GIf (_, a, b) -> pair_cat [ gs_inits a; gs_inits b ]
  | GLoop b | GGuard (_, _, b) -> gs_inits b
  | YieldTo _ | Goto _ | Done -> ([], [])

and gs_inits xs = pair_cat (List.map g_inits xs)

let undeclared code =
  let inits, decls = gs_inits code in
  let seen = Hashtbl.create 8 in
  List.filter
    (fun (v : I.var) ->
      if Hashtbl.mem seen v.id || List.exists (fun (d : I.var) -> d.id = v.id) decls then false
      else (Hashtbl.replace seen v.id (); true))
    inits

let rec g_succ (x : g) =
  match x with
  | GIf (_, a, b) -> gs_succ a @ gs_succ b
  | GLoop b | GGuard (_, _, b) -> gs_succ b
  | Goto k | YieldTo (_, k) -> [ k ]
  | P _ | Done -> []

and gs_succ xs = List.concat_map g_succ xs

(* ---------- the two functions ---------- *)

let option t = TNamed ("Option", [ t ])

(* [fn] made into a generator of [elt]; [fresh] makes a variable, and
   [frame_name] is the frame's struct. Returns the function, its `next`, and
   the frame's field types in order (the state's first). *)
let transform ~(fresh : string -> ty -> I.var) ~frame_name (fn : I.fn) (elt : ty) : I.fn * I.fn * ty list =
  let st = { states = []; count = 0; finish = None; vars = Hashtbl.create 16 } in
  List.iter (note st) fn.params;
  let init0 = List.fold_left (fun acc (v : I.var) -> S.add v.id acc) S.empty fn.params in
  ignore (new_state st init0 (fun _ -> split st init0 Native fn.body Finish));
  let states = List.sort (fun (a, _, _) (b, _, _) -> compare a b) st.states in
  let n = List.length states in
  let code = Array.make n [] and entry = Array.make n S.empty in
  List.iter (fun (k, e, c) -> code.(k) <- c; entry.(k) <- e) states;
  (* live at a state's entry: what it or a state after it reads *)
  let reads = Array.map gs_reads code and succ = Array.map gs_succ code in
  let live = Array.copy reads in
  let changed = ref true in
  while !changed do
    changed := false;
    for k = n - 1 downto 0 do
      let l = List.fold_left (fun acc j -> S.union acc live.(j)) live.(k) succ.(k) in
      if not (S.equal l live.(k)) then (live.(k) <- l; changed := true)
    done
  done;
  let needed = Array.init n (fun k -> S.inter entry.(k) live.(k)) in
  let held = Array.fold_left S.union S.empty needed in
  let fields = S.elements held in
  let field_of id =
    let rec go i = function [] -> failwith "frame field" | x :: r -> if x = id then i else go (i + 1) r in
    go 1 fields
  in
  let var id = Hashtbl.find st.vars id in
  let field_tys = TInt :: List.map (fun id -> option (var id).ty) fields in
  let frame = TNamed (frame_name, field_tys) in
  let self = fresh "self" frame in
  let self = { self with by_ref = true } in
  let sp = Span.dummy in
  let none t = let v = fresh "none" (option t) in (v, I.Let (v, I.MkEnum (option t, 1, []))) in
  let store id =
    let v = var id in
    let o = fresh "held" (option v.ty) in
    [ I.Let (o, I.MkEnum (option v.ty, 0, [ I.V v ])); I.Mutate (self, [ I.PField (field_of id) ], I.MSet (I.V o)) ]
  in
  let set_state k = I.Mutate (self, [ I.PField 0 ], I.MSet (I.AInt (Int64.of_int k))) in
  let load id =
    let v = var id in
    let o = fresh "held" (option v.ty) in
    let nv, mk = none v.ty in
    [ I.Let (o, I.Get (I.V self, frame, [ I.PField (field_of id) ])); mk;
      I.Mutate (self, [ I.PField (field_of id) ], I.MSet (I.V nv)); I.Let (v, I.Payload (I.V o, option v.ty, 0, 0)) ]
  in
  let rec emit (x : g) : I.stmt list =
    match x with
    | P s -> [ s ]
    | GIf (c, a, b) ->
      let a' = emits a in
      let b' = emits b in
      [ I.If (c, a', b') ]
    | GLoop b -> [ I.Loop (emits b) ]
    | GGuard (n, h, b) -> [ I.Guard (n, h, emits b) ]
    | Goto k -> List.concat_map store (S.elements needed.(k)) @ [ set_state k; I.Continue ]
    | YieldTo (a, k) ->
      let stores = List.concat_map store (S.elements needed.(k)) in
      let r = fresh "out" (option elt) in
      stores @ [ set_state k; I.Let (r, I.MkEnum (option elt, 0, [ a ])); I.Return (I.V r) ]
    | Done ->
      let nv, mk = none elt in
      [ set_state (-1); mk; I.Return (I.V nv) ]
  and emits xs = List.concat_map emit xs in
  (* the states, tested in order; past the last, the generator has ended *)
  let stv = fresh "state" TInt in
  let rec chain k =
    if k = n then (let nv, mk = none elt in [ mk; I.Return (I.V nv) ])
    else
      let c = fresh "at" TBool in
      let loads = List.concat_map load (S.elements needed.(k)) in
      let decls = List.map (fun v -> I.Decl v) (undeclared code.(k)) in
      let body = emits code.(k) in
      let rest = chain (k + 1) in
      [ I.Let (c, I.Bin (Ast.Eq, TInt, I.V stv, I.AInt (Int64.of_int k), sp)); I.If (I.V c, loads @ decls @ body, rest) ]
  in
  let next_body = [ I.Loop (I.Let (stv, I.Get (I.V self, frame, [ I.PField 0 ])) :: chain 0) ] in
  let next =
    { I.fname = "wn_" ^ fn.fname; params = [ self ]; captures = []; is_closure = false; borrowed = []; ret = option elt; body = next_body }
  in
  (* the function itself: the frame in state 0, its parameters in it *)
  let parts =
    List.map
      (fun id ->
        let v = var id in
        if S.mem id needed.(0) then
          let o = fresh "held" (option v.ty) in
          (o, I.Let (o, I.MkEnum (option v.ty, 0, [ I.V v ])))
        else none v.ty)
      fields
  in
  let fr = fresh "frame" frame in
  let it = fresh "iter" fn.ret in
  let key = show fn.ret in
  let body =
    List.map snd parts
    @ [ I.Let (fr, I.MkStruct (frame, I.AInt 0L :: List.map (fun (o, _) -> I.V o) parts));
        I.Let (it, I.MkDyn (frame, key, I.V fr, [ (next.fname, [], option elt) ]));
        I.Return (I.V it) ]
  in
  ({ fn with body }, next, field_tys)
