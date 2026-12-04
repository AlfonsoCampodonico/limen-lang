(* Tree-walking interpreter. Runs only programs that passed the checker.
   Values have value semantics: lists and structs are never shared mutably. *)
open Ast

let sprintf = Printf.sprintf

type cap =
  | CRoot
  | CNet of net
  | CFs of Caps.fs
  | CStdout
  | CStderr
  | CClock
  | CListen of string list * string (* the allowlist, and the protocols `offering` gave it in ALPN's wire form *)
  | CListener of sock * int
  | CConn of sock
  | CRand
  | CStdin
  | CEnv of string list
  | CExec of string list
  | CForeign of string list (* libraries, or "*" *)
  | CRevocable of revoke * cap (* `x.revocable()`: x, withdrawn once the switch is off *)
  | CRevoker of revoke (* the switch *)

(* A revocation switch: off once revoked; `parent` is the switch of the
   capability it was made from, if any, so revoking that one withdraws it
   too. *)
and revoke = { mutable off : bool; parent : revoke option }

(* A Net: its allowlist, and the client context `trusting`, `presenting`
   or `offering` gave it (None: the default trust, no certificate, no
   protocols). `only` keeps the context; the others make a new one from
   it. *)
and net = { hosts : string list; client : Tls.trust option }

(* A socket that knows when it was closed, so a task waiting on it never
   touches a descriptor number that has been reused. *)
and sock = { fd : Unix.file_descr; mutable shut : bool; mutable reading : bool; mutable writing : bool; mutable tls : Tls.side; client : Tls.trust option }
(* reading / writing: a task is in a read (or accept) / a write that has had
   to wait; as natively, another that has to wait meanwhile fails. tls: a
   TLS connection's session, or a TLS listener's context. client: the
   context of the Net a connection was opened through, which start_tls
   uses. *)

(* Map keys: Int, Str, Bool, and tuples, structs and enums of them. *)
type mkey =
  | KInt of int64
  | KUInt of int * int64
  | KSInt of int * int64
  | KStr of string
  | KBytes of string
  | KBool of bool
  | KStruct of string * (string * mkey) list
  | KEnum of string * string * mkey list

(* Any total order will do (maps iterate in insertion order, kept apart),
   so keys are compared directly instead of through the generic compare. *)
let key_tag = function KInt _ -> 0 | KStr _ -> 1 | KBytes _ -> 2 | KBool _ -> 3 | KStruct _ -> 4 | KEnum _ -> 5 | KUInt _ -> 6 | KSInt _ -> 7

let rec compare_key a b =
  match (a, b) with
  | KInt x, KInt y -> Int64.compare x y
  | KUInt (_, x), KUInt (_, y) -> Int64.unsigned_compare x y
  | KSInt (_, x), KSInt (_, y) -> Int64.compare x y
  | KStr x, KStr y | KBytes x, KBytes y -> String.compare x y
  | KBool x, KBool y -> Bool.compare x y
  | KStruct (n, fs), KStruct (m, gs) ->
    let c = String.compare n m in
    if c <> 0 then c else compare_keys (List.map snd fs) (List.map snd gs)
  | KEnum (e, v, xs), KEnum (f, w, ys) ->
    let c = String.compare e f in
    if c <> 0 then c else
      let c = String.compare v w in
      if c <> 0 then c else compare_keys xs ys
  | _ -> Int.compare (key_tag a) (key_tag b)

and compare_keys xs ys =
  match (xs, ys) with
  | [], [] -> 0
  | [], _ -> -1
  | _, [] -> 1
  | x :: xs, y :: ys -> ( match compare_key x y with 0 -> compare_keys xs ys | c -> c)

module KM = Map.Make (struct
  type t = mkey
  let compare = compare_key
end)

type value =
  | VInt of int64 (* 64-bit and wrapping, as in native code *)
  | VUInt of int * int64 (* a UInt8 to UInt64: its bits, and its value, below 2^bits (all 64 bits used for UInt64) *)
  | VSInt of int * int64 (* an Int8, Int16 or Int32: its bits, and its value, sign-extended to 64 bits *)
  | VMap of vmap
  | VFloat of float
  | VBool of bool
  | VStr of string
  | VBytes of string
  | VUnit
  | VList of value array
  | VBuf of buf
      (* a list being built or updated in a variable: only ever in a
         variable's cell, never a value anywhere else (see settle) *)
  | VBBuf of bbuf (* the same for Bytes *)
  | VStruct of string * (string * value) list
  | VEnum of string * string * value list
  | VClosure of string list * expr * env
  | VFn of string
  | VCtor of string * string
  | VPanicFn
  | VCap of cap
  | VGroup of group
  | VChan of chan
  | VChanFn
  | VAtomic of int64 ref (* shared, not copied: tasks that capture one change the same Int *)
  | VShared of shared
  | VBuiltin of string (* assert, assert_eq *)

(* A channel as natively: a buffer of up to [cap] values (none when cap is
   0), and queues of tasks waiting to send and to receive. *)
and chan = { q : value Queue.t; cap : int; mutable closed : bool; rq : waiter Queue.t; sq : waiter Queue.t }

(* A Shared[T]: the value, and whether an update (or a get or set, while
   another task's update has stepped aside at a checkpoint) holds it. *)
and shared = { mutable sv : value; mutable busy : bool }

(* A waiting task. A `select` puts one on every channel it waits on, all
   sharing one claim; the first operation to happen sets [fired] to its
   index, and the other waiters are then stale. -1: still waiting; -2:
   given up (cancelled). [v] is the value to send, or the value received. *)
and claim = { mutable fired : int }
and waiter = { claim : claim; idx : int; mutable v : value; mutable ok : bool }

(* A task's cancel flag: set by its group's deadline, seen at its next wait. *)
and task = { mutable cancelled : bool; mutable scopes : group list; sink : sink option; mutable unwinding : bool; mutable updating : Span.t option }
(* scopes: the groups whose bodies it is running under their deadline,
   innermost first; a passed deadline stops the body at its next wait too.
   sink: where its output goes, None for stdout itself. unwinding: its
   cancellation is unwinding it, so checkpoints let the defers it runs
   finish (see checkpoint). updating: where the update it is running was
   called, while its function runs (which must not wait). *)

(* The output of a task of an ordered group, held until the tasks started
   before it have finished and the group's body has ended (section 10). *)
and sink = { sgroup : group; held : Buffer.t; mutable sdone : bool }

(* How a task ended: its value, the panic that ended it, or cancellation. *)
and outcome = Done of value | Failed of string * Span.t | Stopped

(* The tasks of a group, newest first, and whether its deadline has passed. *)
and group = {
  mutable tasks : (task * outcome option ref) list;
  mutable kept : bool list;
  mutable gcancelled : bool;
  gparent : sink option;
  mutable ordered : bool;
  mutable body_done : bool;
  waiting : sink Queue.t;
}
(* kept: per task, newest first like tasks, whether its result goes in the
   group's list (a task that returns () is not kept). gparent: where the
   body's output goes, and the tasks' once released. ordered: the tasks'
   output follows start order (not `interleaved`, and not given up for
   memory or stdin). waiting: the sinks not released yet, in start order;
   once the body has ended, the first of them writes through. *)

(* A persistent map, so updates are cheap and values stay values. Each entry
   remembers when its key was first inserted, for insertion-order iteration. *)
and vmap = { m : (int * value) KM.t; next : int }

(* The names in scope, innermost scope first. A scope is a short list,
   newest binding first, searched in order: a function's scopes hold a
   handful of names, and comparing a few short strings is much cheaper than
   hashing every lookup. *)
and env = scope list

and scope = { mutable vars : (string * value ref) list }

(* A list a variable owns, with room to grow: `push` and `xs[i] = v` change
   it in place instead of copying the list each time. Elements 0 to len - 1
   are the list. *)
and buf = { mutable items : value array; mutable len : int }

(* Bytes a variable owns, with room to grow: `push`, `b[i] = x` and the
   other changes write into it. Bytes 0 to bl - 1 are the value. *)
and bbuf = { mutable bb : Bytes.t; mutable bl : int }

exception Return of value
exception Break_
exception Continue_
exception Panic of string * Span.t

(* Ends the program, past every `catch` and task boundary: a panic in a
   callback from C, which cannot unwind through C's frames. *)
exception Fatal of string * Span.t

(* A cancelled task stopping at a wait. `catch` does not catch it. *)
exception Cancelled

type grants = {
  net : string list;
  fs : (string * bool) option; (* realpath, read-only *)
  listen : string list;
  env : string list; (* variable names, or "*" *)
  exec : string list; (* program names, or "*" *)
  foreign : string list; (* C libraries, or "*" *)
  seed : int option; (* makes Rand deterministic *)
  args : string list; (* command-line arguments after `--` *)
}

let no_grants = { net = []; fs = None; listen = []; env = []; exec = []; foreign = []; seed = None; args = [] }

(* Rand. Without --seed every number comes from the operating system's
   secure generator (arc4random_buf on macOS, getrandom on Linux,
   /dev/urandom where that is missing), drawn into a buffer so a number
   costs a copy, not a system call, as in the native runtime. With --seed
   they come from splitmix64, the native runtime's generator too, so a seed
   gives the same numbers in both backends. *)
let rand_state = ref 0L

let rand_next () =
  rand_state := Int64.add !rand_state Core.golden;
  Core.mix64 !rand_state

let rand_seeded = ref false

let seed_rand = function
  | Some s -> rand_state := Int64.of_int s; rand_seeded := true
  | None -> rand_seeded := false

external os_random : bytes -> bool = "limen_os_random"

let os_random_into b sp =
  if not (os_random b) then raise (Panic ("rand: cannot read the system's secure random generator", sp))

let rand_buf = Bytes.create 4096
let rand_left = ref 0

(* The next 64 random bits: the OS generator's, or splitmix64's with --seed. *)
let rand_u64 sp =
  if !rand_seeded then rand_next ()
  else begin
    if !rand_left < 8 then begin
      os_random_into rand_buf sp;
      rand_left := Bytes.length rand_buf
    end;
    let z = Bytes.get_int64_le rand_buf (Bytes.length rand_buf - !rand_left) in
    rand_left := !rand_left - 8;
    z
  end

(* Rand.int: with --seed the seeded number modulo the span, as always;
   otherwise the draws below 2^64 mod span are rejected, so every value is
   as likely as the others, as natively. *)
let rand_int lo hi sp =
  let span = Int64.sub hi lo in
  if !rand_seeded then Int64.add lo (Int64.unsigned_rem (rand_next ()) span)
  else begin
    let skip = Core.rand_skip span in
    let rec draw () =
      let z = rand_u64 sp in
      if Int64.unsigned_compare z skip < 0 then draw () else z
    in
    Int64.add lo (Int64.unsigned_rem (draw ()) span)
  end

(* Rand.bytes: the operating system's secure generator, or with --seed
   splitmix64's next outputs, eight bytes each, low byte first, as the
   native runtime gives them. *)
let rand_bytes n sp =
  if n < 0 then raise (Panic (sprintf "rand.bytes: negative length %d" n, sp));
  let b = Bytes.create n in
  if !rand_seeded then begin
    let i = ref 0 in
    while !i < n do
      Core.rand_le b !i (min 8 (n - !i)) (rand_next ());
      i := !i + 8
    done
  end
  else if n > 0 then os_random_into b sp;
  Bytes.to_string b

type rt = {
  fns : (string, fn_decl) Hashtbl.t;
  structs : (string, struct_decl) Hashtbl.t;
  enums : (string, enum_decl) Hashtbl.t;
  ctors : (string, string) Hashtbl.t; (* variant -> enum, when unambiguous *)
  out : string -> unit;
  err : string -> unit; (* Stderr: written at once, past the order groups keep for [out] *)
  grants : grants;
  pure : (string, bool) Hashtbl.t; (* functions known pure, or not (see keep_pure) *)
}

(* ---------- printing and comparison ---------- *)

(* The C definition native code uses. *)
let fmt_float = Core.fmt_float

let rec cap_name = function
  | CRoot -> "Root" | CNet _ -> "Net" | CFs _ -> "Fs" | CStdout -> "Stdout" | CStderr -> "Stderr" | CClock -> "Clock"
  | CListen _ -> "Listen" | CListener _ -> "Listener" | CConn _ -> "Conn"
  | CRand -> "Rand" | CStdin -> "Stdin" | CEnv _ -> "Env" | CExec _ -> "Exec" | CForeign _ -> "Foreign"
  | CRevocable (_, c) -> cap_name c
  | CRevoker _ -> "Revoker"

let rec revoked r = r.off || match r.parent with Some p -> revoked p | None -> false
let rec under r top = r == top || match r.parent with Some p -> under p top | None -> false

(* The Listeners and Conns obtained through a revocable capability, with its
   switch: revoking closes those under it. *)
let revocable_socks : (revoke * sock) list ref = ref []

let rec key_of = function
  | VInt n -> KInt n
  | VUInt (b, n) -> KUInt (b, n)
  | VSInt (b, n) -> KSInt (b, n)
  | VStr s -> KStr s
  | VBytes s -> KBytes s
  | VBool b -> KBool b
  | VStruct (n, fs) -> KStruct (n, List.map (fun (f, v) -> (f, key_of v)) fs)
  | VEnum (e, v, xs) -> KEnum (e, v, List.map key_of xs)
  | _ -> failwith "internal: map key"

let rec val_of_key = function
  | KInt n -> VInt n
  | KUInt (b, n) -> VUInt (b, n)
  | KSInt (b, n) -> VSInt (b, n)
  | KStr s -> VStr s
  | KBytes s -> VBytes s
  | KBool b -> VBool b
  | KStruct (n, fs) -> VStruct (n, List.map (fun (f, k) -> (f, val_of_key k)) fs)
  | KEnum (e, v, ks) -> VEnum (e, v, List.map val_of_key ks)
let empty_map = { m = KM.empty; next = 0 }

let map_entries mv =
  KM.bindings mv.m
  |> List.sort (fun (_, (a, _)) (_, (b, _)) -> compare a b)
  |> List.map (fun (k, (_, v)) -> (val_of_key k, v))

let map_put mv k v =
  let k = key_of k in
  match KM.find_opt k mv.m with
  | Some (o, _) -> { mv with m = KM.add k (o, v) mv.m }
  | None -> { m = KM.add k (mv.next, v) mv.m; next = mv.next + 1 }

(* Into one buffer: building each level's string and concatenating made
   printing a value as deep as it is long quadratic. *)
let show ?(top = true) v =
  let b = Buffer.create 64 in
  let s = Buffer.add_string b in
  let rec go top v =
    let each sep f xs = List.iteri (fun i x -> if i > 0 then s sep; f x) xs in
    match v with
    | VInt n -> s (Int64.to_string n)
    | VUInt (_, n) -> s (Printf.sprintf "%Lu" n)
    | VSInt (_, n) -> s (Int64.to_string n)
    | VFloat x -> s (fmt_float x)
    | VBool x -> s (string_of_bool x)
    | VStr x -> s (if top then x else Core.escaped x)
    | VBytes x ->
      s "bytes([";
      String.iteri (fun i c -> if i > 0 then s ", "; s (string_of_int (Char.code c))) x;
      s "])"
    | VUnit -> s "()"
    | VList a -> s "["; Array.iteri (fun i x -> if i > 0 then s ", "; go false x) a; s "]"
    | VMap mv -> s "{"; each ", " (fun (k, v) -> go false k; s ": "; go false v) (map_entries mv); s "}"
    | VStruct (n, fs) when Ast.is_tuple_name n -> s "("; each ", " (fun (_, x) -> go false x) fs; s ")"
    | VStruct (n, fs) -> s n; s " { "; each ", " (fun (k, x) -> s k; s ": "; go false x) fs; s " }"
    | VEnum (_, vn, []) -> s vn
    | VEnum (_, vn, args) -> s vn; s "("; each ", " (go false) args; s ")"
    | VClosure _ | VFn _ | VCtor _ | VPanicFn -> s "<fn>"
    | VCap c -> s "<"; s (cap_name c); s ">"
    | VGroup _ -> s "<group>"
    | VChan _ -> s "<chan>"
    | VAtomic _ -> s "<atomic>"
    | VShared _ -> s "<shared>"
    | VChanFn | VBuiltin _ -> s "<fn>"
  in
  go top v;
  Buffer.contents b

let rec equal a b =
  match (a, b) with
  | VInt x, VInt y -> x = y
  | VUInt (_, x), VUInt (_, y) | VSInt (_, x), VSInt (_, y) -> x = y
  | VFloat x, VFloat y -> x = y
  | VBool x, VBool y -> x = y
  | VStr x, VStr y -> x = y
  | VBytes x, VBytes y -> x = y
  | VUnit, VUnit -> true
  | VList x, VList y -> Array.length x = Array.length y && Array.for_all2 equal x y
  | VStruct (n, xs), VStruct (m, ys) -> n = m && List.for_all2 (fun (_, x) (_, y) -> equal x y) xs ys
  | VEnum (e, v, xs), VEnum (f, w, ys) ->
    e = f && v = w && List.length xs = List.length ys && List.for_all2 equal xs ys
  | VMap a, VMap b ->
    (* the same entries, in any order *)
    KM.cardinal a.m = KM.cardinal b.m
    && KM.for_all (fun k (_, v) -> match KM.find_opt k b.m with Some (_, w) -> equal v w | None -> false) a.m
  | VAtomic x, VAtomic y -> x == y
  | VShared x, VShared y -> x == y
  | _ -> false

(* (enum, variant) -> position in the declaration, for ordering enum values *)
let variant_pos : (string * string, int) Hashtbl.t = Hashtbl.create 32

(* The order of `<` and `sort()`: item by item, as the native `_cmp` functions.
   Floats use a total order (NaN first) inside containers and in sort. *)
let rec compare_v a b =
  let rec lex xs ys =
    match (xs, ys) with
    | [], [] -> 0
    | [], _ -> -1
    | _, [] -> 1
    | x :: xs, y :: ys -> ( match compare_v x y with 0 -> lex xs ys | c -> c)
  in
  match (a, b) with
  | VInt x, VInt y -> compare x y
  | VUInt (_, x), VUInt (_, y) -> Int64.unsigned_compare x y
  | VSInt (_, x), VSInt (_, y) -> compare x y
  | VFloat x, VFloat y -> Core.float_cmp x y
  | VStr x, VStr y | VBytes x, VBytes y -> Core.str_cmp x y
  | VBool x, VBool y -> compare x y
  | VList x, VList y -> lex (Array.to_list x) (Array.to_list y)
  | VStruct (_, xs), VStruct (_, ys) -> lex (List.map snd xs) (List.map snd ys)
  | VEnum (e, v, xs), VEnum (_, w, ys) ->
    let pos v = Option.value ~default:0 (Hashtbl.find_opt variant_pos (e, v)) in
    if v = w then lex xs ys else compare (pos v) (pos w)
  | _ -> 0

let as_bool = function VBool b -> b | _ -> failwith "internal: expected Bool"
let some x = VEnum ("Option", "Some", [ x ])
let none = VEnum ("Option", "None", [])
let ok x = VEnum ("Result", "Ok", [ x ])

let io_result f = function
  | Ok x -> ok (f x)
  | Error (Caps.Denied m) -> VEnum ("Result", "Err", [ VEnum ("IoError", "Denied", [ VStr m ]) ])
  | Error (Caps.Failed m) -> VEnum ("Result", "Err", [ VEnum ("IoError", "Failed", [ VStr m ]) ])

(* ---------- string helpers ---------- *)

let find_sub s sub from =
  let n = String.length s and m = String.length sub in
  let rec go i = if i + m > n then None else if String.sub s i m = sub then Some i else go (i + 1) in
  if m = 0 then Some from else go from

(* The last occurrence of [sub] in [s]; an empty [sub] is found at the end. *)
let find_last_sub s sub =
  let n = String.length s and m = String.length sub in
  let rec go i = if i < 0 then None else if String.sub s i m = sub then Some i else go (i - 1) in
  go (n - m)

let split_on s sep = Array.to_list (Core.split s sep)

let replace_all s a b = if a = "" then s else String.concat b (split_on s a)

(* A decimal float: digits with optional sign, point and exponent; no hex, nan or inf. *)
let parse_float = Core.parse_float

let vint n = VInt (Int64.of_int n)

(* An Int used as a count or position, clamped to 0..n. *)
let clamp (k : int64) n = if k < 0L then 0 else if k > Int64.of_int n then n else Int64.to_int k

(* Float to Int, the C definition native code uses. *)
let float_to_int = Core.f2i

(* ---------- evaluation ---------- *)

let scope () = { vars = [] }
let bind s n v = s.vars <- (n, ref v) :: s.vars
let scope_of n v = { vars = [ (n, ref v) ] }

(* names are interned by the lexer, so a match is usually the same string;
   the length check skips most mismatches without comparing text *)
let same_name k n = k == n || (String.length k = String.length n && String.equal k n)

let rec lookup n = function
  | [] -> None
  | (k, v) :: r -> if same_name k n then Some v else lookup n r

let rec field_of name = function
  | [] -> raise Not_found
  | (k, v) :: r -> if same_name k name then v else field_of name r

let rec find_var env n =
  match env with
  | [] -> None
  | s :: r -> ( match lookup n s.vars with Some v -> Some v | None -> find_var r n)

(* A variable's value, ready to be used anywhere: a list it was building
   becomes an ordinary list (and stays one in the cell, so the next change
   copies it first: other holders of the value never see a change). The list
   is always a copy: a struct may lend its buffer to a by-value parameter
   (see EMethod), and what the callee settles must not share it. *)
let settle_buf b = VList (Array.sub b.items 0 b.len)
let settle_bbuf b = VBytes (Bytes.sub_string b.bb 0 b.bl)

(* A `mut` argument that is a field of a struct variable (`mut s.items`)
   leaves its list's buffer in the struct, so the next such call changes it
   in place too. A struct holding a buffer is only ever in that variable's
   cell: settle turns it back into an ordinary value before it is read.
   Set once such a buffer is stored, so struct reads look for one only then. *)
let nested_bufs = ref false

let rec holds_buf = function VBuf _ | VBBuf _ -> true | VStruct (_, fs) -> List.exists (fun (_, x) -> holds_buf x) fs | _ -> false

let rec settle_deep v =
  match v with
  | VBuf b -> settle_buf b
  | VBBuf b -> settle_bbuf b
  | VStruct (n, fs) when holds_buf v -> VStruct (n, List.map (fun (k, x) -> (k, settle_deep x)) fs)
  | v -> v

let settle r =
  match !r with
  | VBuf b ->
    let v = settle_buf b in
    r := v;
    v
  | VBBuf b ->
    let v = settle_bbuf b in
    r := v;
    v
  | VStruct _ as v when !nested_bufs && holds_buf v ->
    let v = settle_deep v in
    r := v;
    v
  | v -> v

(* ---------- pure calls kept across a loop ----------
   As the native backend keeps a pure call whose arguments do not change in
   a loop, the interpreter reuses a pure call's result inside a loop when
   it calls the same function again with the same arguments. Same means the
   same value (lists, strings and structs are never changed in place once
   they are values), or an equal number, boolean or short string. The
   previous result is reused only after a real call, so a loop that never
   reaches the call never makes it, and a call that panics panics again
   (it is never recorded). Only the calls a loop makes in its own function
   are kept, from the outermost loop's start to its end, and only the last
   call of each function: this is not memoization. *)

(* The last call of a function in the running loop. [keep] is false for a
   function that is not pure, or once it missed many times in a row. *)
type entry = { mutable keep : bool; mutable args : value list; mutable result : value option; mutable misses : int }

type kept = { mutable calls : (fn_decl * entry) list; mutable methods : (string * entry) list }

let keeping : kept option ref = ref None

(* Built-in methods worth keeping: they build a value or walk a whole one. *)
let heavy_methods =
  [ "split"; "lines"; "trim"; "to_upper"; "to_lower"; "replace"; "chars"; "bytes"; "contains"; "starts_with";
    "ends_with"; "index_of"; "last_index_of"; "slice"; "parse_int"; "parse_float"; "reverse"; "sort"; "join"; "sum"; "take"; "skip";
    "to_list" ]

let same_value a b =
  a == b
  ||
  match (a, b) with
  | VInt x, VInt y -> Int64.equal x y
  | VFloat x, VFloat y -> Int64.equal (Int64.bits_of_float x) (Int64.bits_of_float y)
  | VBool x, VBool y -> x = y
  | VUnit, VUnit -> true
  | VStr x, VStr y | VBytes x, VBytes y -> String.length x <= 64 && String.equal x y
  | _ -> false

let new_entry keep = { keep; args = []; result = None; misses = 0 }

(* The previous result, if the function's last call had the same arguments. *)
let kept en avs =
  if not en.keep then None
  else
    match en.result with
    | Some _ as r when List.length avs = List.length en.args && List.for_all2 same_value avs en.args -> en.misses <- 0; r
    | _ -> None

(* Record a real call's result. A function whose arguments keep changing
   stops being compared. *)
let record en avs v =
  if en.keep then begin
    en.args <- avs;
    en.result <- Some v;
    en.misses <- en.misses + 1;
    if en.misses > 16 then en.keep <- false
  end;
  v

let in_loop f =
  match !keeping with
  | Some _ -> f ()
  | None -> (
    keeping := Some { calls = []; methods = [] };
    match f () with
    | v -> keeping := None; v
    | exception e -> keeping := None; raise e)

(* A type whose values can only be computed with: no capability, function,
   channel or group in it, and fully known (not a type parameter). *)
let rec plain_type t =
  match Types.repr t with
  | Types.TInt | TFloat | TBool | TUnit | TStr | TBytes | TFixed _ | TDyn _ -> true
  | TList a | TArray (a, _) -> plain_type a
  | TMap (k, v) -> plain_type k && plain_type v
  | TNamed (n, args) -> List.for_all plain_type args && not (Hashtbl.mem Types.authority n) && not (Hashtbl.mem Types.fn_holders n)
  | TFn _ | TCap _ | TChan _ | TAtomic | TShared _ | TGroup _ | TParam _ | TVar _ | TLen _ | TErr | TMut _ -> false

(* The names a function's body may call, and whether it starts tasks,
   selects or makes channels (the ways a computation on plain values could
   depend on timing). *)
let body_refs (d : fn_decl) =
  let names = ref [] and racy = ref false in
  let rec ex (e : expr) =
    match e.edesc with
    | EInt _ | EFloat _ | EBool _ | EUnit -> ()
    | EVar n -> if n = "channel" then racy := true else names := n :: !names
    | EStr ps -> List.iter (function SPExpr x -> ex x | SPLit _ -> ()) ps
    | EList es -> List.iter ex es
    | EBin (_, a, b) | EIndex (a, b) | EPipe (a, b) -> ex a; ex b
    | EUn (_, a) | ETry (a, None) | EField (a, _, _) | ENamed (_, _, a) | EMut a | EDyn (a, _) -> ex a
    | ETry (a, Some c) -> ex a; ex c
    | ECall (c, args) -> ex c; List.iter ex args
    | EMethod (r, m, _, args) -> names := ("::" ^ m) :: !names; ex r; List.iter ex args
    | EIf (c, b, eo) -> ex c; blk b; Option.iter ex eo
    | EMatch (x, arms) -> ex x; List.iter (fun (a : arm) -> Option.iter ex a.aguard; ex a.abody) arms
    | EBlock b -> blk b
    | EClosure (_, body) -> ex body
    | EStruct (_, _, fs) -> List.iter (fun (_, _, x) -> ex x) fs
    | EWith (b, fs) -> ex b; List.iter (fun (_, _, x) -> ex x) fs
    | ESafe (b, _, rest, _) -> ex b; ex rest
    | EGroup _ | ESelect _ -> racy := true
  and blk (b : block) = List.iter st b.stmts; Option.iter ex b.tail
  and st (s : stmt) =
    match s.sdesc with
    | SLet (_, _, _, _, e) | SExpr e | SReturn (Some e) | SLetPat (_, e) -> ex e
    | SAssign (l, r) -> ex l; ex r
    | SReturn None | SBreak | SContinue -> ()
    | SWhile (c, b) -> ex c; blk b
    | SFor (_, _, e, b) | SForPat (_, e, b) -> ex e; blk b
    | SDefer b -> blk b
  in
  blk d.fn_body;
  (!names, !racy)

let is_mut (a : Ast.expr) = match a.edesc with EMut _ -> true | _ -> false

(* The list a variable is building, read without settling it: for reads
   that cannot keep the list (an element, its length). *)
let peek env (e : Ast.expr) =
  match e.edesc with
  | EVar n -> (match find_var env n with Some { contents = VBuf b } -> Some b | _ -> None)
  | EField ({ edesc = EVar n; _ }, f, _) when !nested_bufs -> (
    (* a list field a struct variable is changing in place (`mut s.items`) *)
    match find_var env n with
    | Some { contents = VStruct (_, fs) } -> (
      match List.find_opt (fun (k, _) -> same_name k f) fs with Some (_, VBuf b) -> Some b | _ -> None)
    | _ -> None)
  | _ -> None

(* The variable's cell as a list it can change in place, made so if needed. *)
let own r =
  match !r with
  | VBuf b -> b
  | VList arr ->
    let n = Array.length arr in
    let b = { items = Array.make (max 8 (2 * n)) VUnit; len = n } in
    Array.blit arr 0 b.items 0 n;
    r := VBuf b;
    b
  | _ -> failwith "internal: not a list"

(* Closures capture by value: copy every visible binding, the innermost of
   each name. *)
let snapshot env =
  let out = ref [] in
  List.iter (fun s -> List.iter (fun (k, v) -> if lookup k !out = None then out := (k, ref (settle v)) :: !out) s.vars) env;
  { vars = List.rev !out }

(* The low [bits] bits of [n]: an unsigned value wraps modulo 2^bits. *)
let wrap bits n = if bits = 64 then n else Int64.logand n (Int64.sub (Int64.shift_left 1L bits) 1L)

(* The low [bits] bits of [n] as a signed value of that many bits,
   sign-extended: a signed value wraps in two's complement. *)
let sext bits n = if bits = 64 then n else Int64.shift_right (Int64.shift_left n (64 - bits)) (64 - bits)

(* The bytes a variable is changing, read without settling them. *)
let peek_bytes env (e : Ast.expr) = match e.edesc with EVar n -> (match find_var env n with Some { contents = VBBuf b } -> Some b | _ -> None) | _ -> None

(* The variable's cell as bytes it can change in place, made so if needed. *)
let own_bytes r =
  match !r with
  | VBBuf b -> b
  | VBytes s ->
    let n = String.length s in
    let b = { bb = Bytes.create (max 16 (2 * n)); bl = n } in
    Bytes.blit_string s 0 b.bb 0 n;
    r := VBBuf b;
    b
  | _ -> failwith "internal: not bytes"

(* Room for [need] bytes, doubling. *)
let bytes_grow b need =
  if need > Bytes.length b.bb then begin
    let nb = Bytes.create (max need (max 16 (2 * Bytes.length b.bb))) in
    Bytes.blit b.bb 0 nb 0 b.bl;
    b.bb <- nb
  end

let byte_of v sp =
  match v with
  | VInt n when n >= 0L && n <= 255L -> Char.chr (Int64.to_int n)
  | VInt n -> raise (Panic (Core.msg_byte_range n, sp))
  | _ -> failwith "internal: a byte"

(* A fixed-size integer method of Bytes (`u32_be`, `i8`): signed, bits,
   big-endian. *)
let fixed_spec name =
  match List.assoc_opt name Check.bytes_fixed with
  | Some t ->
    let s, bits = match t with Types.TFixed (s, b) -> (s, b) | _ -> (true, 64) in
    Some (s, bits, not (String.ends_with ~suffix:"_le" name))
  | None -> None

let check_span at n len sp = if at < 0L || at > Int64.of_int (len - n) then raise (Panic (Core.msg_bytes_span at n len, sp))

(* The reads of Bytes, on [len] bytes of [s] (a variable's buffer is read
   in place); None for the other methods. *)
let bytes_read s len name args sp =
  match (name, args) with
  | "len", [] -> Some (VInt (Int64.of_int len))
  | "is_empty", [] -> Some (VBool (len = 0))
  | "get", [ VInt i ] ->
    Some (if i >= 0L && i < Int64.of_int len then VEnum ("Option", "Some", [ VInt (Int64.of_int (Char.code s.[Int64.to_int i])) ]) else VEnum ("Option", "None", []))
  | _, [ VInt at ] -> (
    match fixed_spec name with
    | Some (signed, bits, be) ->
      let n = bits / 8 in
      check_span at n len sp;
      let a = Int64.to_int at in
      let x = ref 0L in
      for i = 0 to n - 1 do
        let k = if be then a + i else a + n - 1 - i in
        x := Int64.logor (Int64.shift_left !x 8) (Int64.of_int (Char.code s.[k]))
      done;
      Some (if signed then (if bits = 64 then VInt !x else VSInt (bits, sext bits !x)) else VUInt (bits, !x))
    | None -> None)
  | _ -> None

(* A change to bytes a variable owns: a method of Bytes_mutators, or "set"
   for `b[i] = x`. Checks come first, so a panic leaves them as they were. *)
let bytes_change b name args sp =
  match (name, args) with
  | "push", [ v ] ->
    let c = byte_of v sp in
    bytes_grow b (b.bl + 1);
    Bytes.set b.bb b.bl c;
    b.bl <- b.bl + 1
  | "push_all", [ VBytes x ] ->
    let n = String.length x in
    bytes_grow b (b.bl + n);
    Bytes.blit_string x 0 b.bb b.bl n;
    b.bl <- b.bl + n
  | "set", [ VInt i; v ] ->
    if i < 0L || i >= Int64.of_int b.bl then raise (Panic (Core.msg_bytes_index i b.bl, sp));
    let c = byte_of v sp in
    Bytes.set b.bb (Int64.to_int i) c
  | "truncate", [ VInt n ] ->
    if n < 0L || n > Int64.of_int b.bl then raise (Panic (Core.msg_bytes_truncate n b.bl, sp));
    b.bl <- Int64.to_int n
  | "clear", [] -> b.bl <- 0
  | "reserve", [ VInt n ] ->
    if n < 0L then raise (Panic (Core.msg_bytes_count n, sp));
    bytes_grow b (b.bl + Int64.to_int n)
  | _, [ VInt at; x ] when String.starts_with ~prefix:"put_" name -> (
    match fixed_spec (String.sub name 4 (String.length name - 4)) with
    | Some (_, bits, be) ->
      let n = bits / 8 in
      check_span at n b.bl sp;
      let a = Int64.to_int at in
      let x = ref (match x with VInt v | VUInt (_, v) | VSInt (_, v) -> v | _ -> failwith "internal: put") in
      for i = 0 to n - 1 do
        let k = if be then a + n - 1 - i else a + i in
        Bytes.set b.bb k (Char.chr (Int64.to_int (Int64.logand !x 255L)));
        x := Int64.shift_right_logical !x 8
      done
    | None -> failwith "internal: put")
  | _ -> failwith ("internal: bytes " ^ name)

let ubinop bits op x y sp =
  let u v = VUInt (bits, wrap bits v) in
  match op with
  | Add -> u (Int64.add x y)
  | Sub -> u (Int64.sub x y)
  | Mul -> u (Int64.mul x y)
  | (Div | Mod) when y = 0L -> raise (Panic ("division by zero", sp))
  | Div -> VUInt (bits, Int64.unsigned_div x y)
  | Mod -> VUInt (bits, Int64.unsigned_rem x y)
  | BitAnd -> VUInt (bits, Int64.logand x y)
  | BitOr -> VUInt (bits, Int64.logor x y)
  | BitXor -> VUInt (bits, Int64.logxor x y)
  (* as natively: a count of [bits] or more shifts every bit out *)
  | Shl -> if Int64.unsigned_compare y (Int64.of_int bits) >= 0 then VUInt (bits, 0L) else u (Int64.shift_left x (Int64.to_int y))
  | Shr -> if Int64.unsigned_compare y (Int64.of_int bits) >= 0 then VUInt (bits, 0L) else VUInt (bits, Int64.shift_right_logical x (Int64.to_int y))
  | Eq -> VBool (x = y)
  | Ne -> VBool (x <> y)
  | Lt -> VBool (Int64.unsigned_compare x y < 0)
  | Le -> VBool (Int64.unsigned_compare x y <= 0)
  | Gt -> VBool (Int64.unsigned_compare x y > 0)
  | Ge -> VBool (Int64.unsigned_compare x y >= 0)
  | _ -> failwith "internal: bad unsigned operands"

let rec binop op a b sp =
  match (op, a, b) with
  | _, VUInt (bits, x), VUInt (_, y) -> ubinop bits op x y sp
  (* a signed value works as an Int (division by zero, a negative shift
     count), then wraps to its width *)
  | _, VSInt (bits, x), VSInt (_, y) -> ( match binop op (VInt x) (VInt y) sp with VInt r -> VSInt (bits, sext bits r) | v -> v)
  (* integers first, compared directly rather than through compare_v *)
  | Lt, VInt x, VInt y -> VBool (Int64.compare x y < 0)
  | Le, VInt x, VInt y -> VBool (Int64.compare x y <= 0)
  | Gt, VInt x, VInt y -> VBool (Int64.compare x y > 0)
  | Ge, VInt x, VInt y -> VBool (Int64.compare x y >= 0)
  | Eq, VInt x, VInt y -> VBool (Int64.equal x y)
  | Ne, VInt x, VInt y -> VBool (not (Int64.equal x y))
  | Add, VInt x, VInt y -> VInt (Int64.add x y)
  | Sub, VInt x, VInt y -> VInt (Int64.sub x y)
  | Mul, VInt x, VInt y -> VInt (Int64.mul x y)
  | (Div | Mod), VInt _, VInt 0L -> raise (Panic ("division by zero", sp))
  (* as the native w_div/w_mod: dividing by -1 wraps instead of trapping *)
  | Div, VInt x, VInt -1L -> VInt (Int64.neg x)
  | Mod, VInt _, VInt -1L -> VInt 0L
  | Div, VInt x, VInt y -> VInt (Int64.div x y)
  | Mod, VInt x, VInt y -> VInt (Int64.rem x y)
  | BitAnd, VInt x, VInt y -> VInt (Int64.logand x y)
  | BitOr, VInt x, VInt y -> VInt (Int64.logor x y)
  | BitXor, VInt x, VInt y -> VInt (Int64.logxor x y)
  (* as the native w_shl/w_shr: a negative count panics, 64 or more shifts
     every bit out *)
  | (Shl | Shr), VInt _, VInt n when n < 0L -> raise (Panic ("negative shift count", sp))
  | Shl, VInt x, VInt n -> VInt (if n >= 64L then 0L else Int64.shift_left x (Int64.to_int n))
  | Shr, VInt x, VInt n -> VInt (Int64.shift_right x (Int64.to_int (min n 63L)))
  | Add, VFloat x, VFloat y -> VFloat (x +. y)
  | Sub, VFloat x, VFloat y -> VFloat (x -. y)
  | Mul, VFloat x, VFloat y -> VFloat (x *. y)
  | Div, VFloat x, VFloat y -> VFloat (x /. y)
  | Add, VStr x, VStr y -> VStr (x ^ y)
  | Add, VBytes x, VBytes y -> VBytes (x ^ y)
  | Add, VList x, VList y -> VList (Array.append x y)
  | Lt, VFloat x, VFloat y -> VBool (x < y)
  | Le, VFloat x, VFloat y -> VBool (x <= y)
  | Gt, VFloat x, VFloat y -> VBool (x > y)
  | Ge, VFloat x, VFloat y -> VBool (x >= y)
  | Range, VInt lo, VInt hi ->
    if hi <= lo then VList [||]
    else if Int64.sub hi lo < 0L || Int64.sub hi lo > Int64.of_int Sys.max_array_length then raise (Panic ("out of memory", sp))
    else VList (Array.init (Int64.to_int (Int64.sub hi lo)) (fun i -> VInt (Int64.add lo (Int64.of_int i))))
  | Eq, _, _ -> VBool (equal a b)
  | Ne, _, _ -> VBool (not (equal a b))
  | Lt, _, _ -> VBool (compare_v a b < 0)
  | Le, _, _ -> VBool (compare_v a b <= 0)
  | Gt, _, _ -> VBool (compare_v a b > 0)
  | Ge, _, _ -> VBool (compare_v a b >= 0)
  | _ -> failwith "internal: bad operands"

(* ---------- cooperative scheduler ----------
   Tasks are coroutines built on OCaml 5 effects. A task that cannot go on
   performs Block with the condition it waits for, optionally a socket to
   poll and a timer to wake up at; the scheduler resumes the first task whose
   condition holds, and when none can go on it sleeps until a socket is
   ready or the earliest timer.

   Virtual time (a test that takes `clock: virtual Clock`): the clock starts
   at [virtual_start_ms] and stands still while any task can go on. When no
   task can, and none waits on a socket or stdin, the earliest timer rings
   (of two at the same time, the one set first): the clock jumps to it and
   only its task wakes. The next timer, even one due at the same time, waits
   until every task is blocked again. A task waiting on real I/O holds the
   clock still until the I/O is done. *)

type io_wait = (sock * bool) option (* socket, true = wait for writing *)

(* [at]: seconds since the epoch, or on virtual time milliseconds since
   [virtual_start_ms]. [seq] orders timers set for the same time. *)
type timer = { at : float; seq : int; mutable rang : bool }

type _ Effect.t += Block : (unit -> bool) * io_wait * timer option -> unit Effect.t

let runq : ((unit -> bool) * io_wait * timer option * (unit -> unit)) Queue.t = Queue.create ()
let io_epoch = ref 0 (* advances after each round of waiting for I/O *)

(* 2026-01-01T00:00:00Z, where virtual time starts *)
let virtual_start_ms = 1767225600000L

(* Some ms: running on virtual time, ms milliseconds past the start *)
let virtual_now : float option ref = ref None

let now () = match !virtual_now with Some t -> t | None -> Unix.gettimeofday ()

let timer_seq = ref 0

(* A timer [ms] milliseconds after [from] (default: now). *)
let timer_after ?from ms =
  let ms = Int64.to_float (min ms 1_000_000_000_000L) in
  let from = match from with Some t -> t | None -> now () in
  incr timer_seq;
  { at = (if !virtual_now = None then from +. (ms /. 1000.) else from +. ms); seq = !timer_seq; rang = false }

let rung tm = if !virtual_now = None then now () >= tm.at else tm.rang

let clock_now_ms () =
  match !virtual_now with
  | Some t -> Int64.add virtual_start_ms (Int64.of_float t)
  | None -> Int64.of_float (Unix.gettimeofday () *. 1000.)

(* The task running now; main and tests run as tasks nobody cancels. *)
let current = ref { cancelled = false; scopes = []; sink = None; unwinding = false; updating = None }

(* Wait until [cond] holds. A cancelled task stops instead (raising
   Cancelled) unless [cancellable] is false, which is only for joining the
   tasks of a group that is being abandoned. As natively, an operation that
   can go on at once does not look at the cancel flag. *)
let stopped t = t.cancelled || List.exists (fun g -> g.gcancelled) t.scopes

let wait_until ?io ?tm ?(cancellable = true) cond =
  if not (cond ()) then begin
    let t = !current in
    (match t.updating with
     | Some sp when cancellable && not (stopped t) -> raise (Panic ("update must not wait", sp))
     | _ -> ());
    if cancellable && stopped t then raise Cancelled;
    let c = if cancellable then fun () -> cond () || stopped t else cond in
    Effect.perform (Block (c, io, tm));
    if cancellable && not (cond ()) then raise Cancelled
  end

(* ---- checkpoints ----
   A cancelled task also stops where it does not wait: at the top of every
   loop iteration and on entry to every function, as natively. Here every
   task shares one thread, so a task that computes without waiting would
   keep the others, and the deadline's own coroutine, from running: every
   1024 checkpoints it looks at the clock, and once it has run for 5 ms it
   steps aside for one round of the scheduler, which rings the timers that
   are due in order (a group's deadline among them) and lets the other
   tasks run, as other worker threads would natively. On virtual time it
   never steps aside: no timer comes due while a task computes, and tasks
   take turns in start order, as on the native runtime's single thread. A
   callback from C never stops at a checkpoint (nothing unwinds through C's
   frames, and C's frames cannot be suspended). Once a cancellation is
   unwinding the task, checkpoints let the defers it runs finish (a wait in
   one still stops it), until a group body's own deadline lands. *)
let cb_depth = ref 0
let check_ticks = ref 0
let slice_start = ref 0.

let checkpoint () =
  if !cb_depth = 0 && not !current.unwinding then begin
    if stopped !current then raise Cancelled;
    incr check_ticks;
    if !check_ticks land 1023 = 0 && !virtual_now = None && not (Queue.is_empty runq) then begin
      let t = Unix.gettimeofday () in
      if t -. !slice_start >= 0.005 then begin
        (try Effect.perform (Block ((fun () -> true), None, None)) with Effect.Unhandled _ -> ());
        slice_start := Unix.gettimeofday ();
        if stopped !current then raise Cancelled
      end
    end
  end

(* A stable sort of a copy of [a], with a checkpoint every 4096 comparisons:
   a cancellation stops it part way, and the list it was given, which it
   never touches, stays as it was. *)
let checked_sort cmp a =
  let c = Array.copy a in
  let n = ref 0 in
  Array.stable_sort
    (fun x y ->
      incr n;
      if !n land 4095 = 0 then checkpoint ();
      cmp x y)
    c;
  c

(* The POSIX number of an OCaml signal, for exit statuses (128 + n). OCaml
   numbers signals itself; Sys.signal_to_int only exists from 5.4. *)
let signal_number s =
  let table =
    [ (Sys.sighup, 1); (Sys.sigint, 2); (Sys.sigquit, 3); (Sys.sigill, 4); (Sys.sigabrt, 6); (Sys.sigfpe, 8);
      (Sys.sigkill, 9); (Sys.sigsegv, 11); (Sys.sigpipe, 13); (Sys.sigalrm, 14); (Sys.sigterm, 15) ]
  in
  match List.assoc_opt s table with Some n -> n | None -> if s > 0 then s else 0

let rec run_fiber t (f : unit -> unit) =
  Effect.Deep.match_with (fun () -> current := t; slice_start := Unix.gettimeofday (); f ()) ()
    { retc = (fun () -> ());
      exnc = raise;
      effc =
        (fun (type a) (e : a Effect.t) ->
          match e with
          | Block (cond, io, tm) ->
            Some
              (fun (k : (a, unit) Effect.Deep.continuation) ->
                Queue.push (cond, io, tm, fun () -> current := t; slice_start := Unix.gettimeofday (); Effect.Deep.continue k ()) runq)
          | _ -> None) }

let spawn_fiber t f = Queue.push ((fun () -> true), None, None, fun () -> run_fiber t f) runq

(* The deadline passed: cancel every task still running, and every task
   started from now on. *)
let cancel_group g =
  g.gcancelled <- true;
  List.iter (fun (t, r) -> if !r = None then t.cancelled <- true) g.tasks

let group_finished g = List.for_all (fun (_, r) -> !r <> None) g.tasks

(* ---------- output in start order ----------
   A task of an ordered group writes into its sink until it is the first
   unreleased task and the body has ended; then its held output goes to the
   group's parent and it writes through. Held output is limited to
   [hold_limit] bytes for the whole program: past it, the group that would
   hold more gives up order, releasing what it holds in start order. *)

let hold_limit = 4 * 1024 * 1024
let held_bytes = ref 0

(* ordered groups still running, newest (innermost) first *)
let live_groups : group list ref = ref []

let through k =
  let g = k.sgroup in
  (not g.ordered) || (g.body_done && match Queue.peek_opt g.waiting with Some f -> f == k | None -> false)

let rec put (out : string -> unit) sk s =
  match sk with
  | None -> out s
  | Some k ->
    if through k then put out k.sgroup.gparent s
    else if !held_bytes + String.length s > hold_limit then begin
      spill out k.sgroup;
      put out k.sgroup.gparent s
    end
    else begin
      Buffer.add_string k.held s;
      held_bytes := !held_bytes + String.length s
    end

and release out g k =
  if Buffer.length k.held > 0 then begin
    let s = Buffer.contents k.held in
    Buffer.reset k.held;
    held_bytes := !held_bytes - String.length s;
    put out g.gparent s
  end

(* give up order: release everything held, in start order *)
and spill out g =
  g.ordered <- false;
  Queue.iter (release out g) g.waiting;
  Queue.clear g.waiting

(* release what can go now: the finished tasks at the front, and the held
   output of the first unfinished one, which then writes through *)
let advance out g =
  if g.ordered && g.body_done then begin
    let rec go () =
      match Queue.peek_opt g.waiting with
      | Some k ->
        release out g k;
        if k.sdone then begin
          ignore (Queue.pop g.waiting);
          go ()
        end
      | None -> ()
    in
    go ()
  end

(* Reading stdin: a prompt the task printed must show, so every group that
   holds this task's output gives up order. *)
let rec unhold out = function
  | None -> ()
  | Some k ->
    if not (through k) then spill out k.sgroup;
    unhold out k.sgroup.gparent

(* The program is ending with a panic or a deadlock: release everything
   still held, innermost groups first, before the message. *)
let release_all out =
  List.iter (fun g -> if g.ordered then spill out g) !live_groups;
  live_groups := [];
  held_bytes := 0

(* ---------- channels ---------- *)

(* The next waiter that can still be woken; claim it for operation [w.idx]. *)
let rec pop_live q =
  match Queue.take_opt q with
  | None -> None
  | Some w when w.claim.fired = -1 -> w.claim.fired <- w.idx; Some w
  | Some _ -> pop_live q

let remove_waiter q w =
  let keep = Queue.fold (fun acc x -> if x == w then acc else x :: acc) [] q in
  Queue.clear q;
  List.iter (fun x -> Queue.push x q) (List.rev keep)

(* Try a send without waiting: handed to a waiting receiver, or buffered. *)
let try_send ch v =
  if ch.closed then `Closed
  else
    match pop_live ch.rq with
    | Some r -> r.v <- v; r.ok <- true; `Done
    | None -> if Queue.length ch.q < ch.cap then (Queue.push v ch.q; `Done) else `Blocked

(* Try a receive without waiting: from the buffer (then a waiting sender
   refills it), or straight from a waiting sender (unbuffered). *)
let try_recv ch =
  if not (Queue.is_empty ch.q) then begin
    let v = Queue.pop ch.q in
    (match pop_live ch.sq with Some s -> Queue.push s.v ch.q; s.ok <- true | None -> ());
    `Got v
  end
  else
    match pop_live ch.sq with
    | Some s -> s.ok <- true; `Got s.v
    | None -> if ch.closed then `Closed else `Blocked

(* Wait until a waker claims [cl], or until [tm] rings. A cancelled task gives
   up: its waiters become stale and are taken off their queues. *)
let wait_claim ?tm cl (queued : (waiter Queue.t * waiter) list) =
  (try
     wait_until ?tm (fun () -> cl.fired <> -1 || match tm with Some tm -> rung tm | None -> false);
     (* woken by the timer, but a deadline due no later rang first: stop *)
     if cl.fired = -1 && stopped !current then raise Cancelled
   with Cancelled ->
     cl.fired <- -2;
     List.iter (fun (q, w) -> remove_waiter q w) queued;
     raise Cancelled);
  (* woken: take back the waiters nobody claimed *)
  List.iter (fun (q, w) -> if cl.fired <> w.idx then remove_waiter q w) queued

let chan_send ch v sp =
  match try_send ch v with
  | `Done -> ()
  | `Closed -> raise (Panic ("send on a closed channel", sp))
  | `Blocked ->
    let w = { claim = { fired = -1 }; idx = 0; v; ok = false } in
    Queue.push w ch.sq;
    wait_claim w.claim [ (ch.sq, w) ];
    if not w.ok then raise (Panic ("send on a closed channel", sp))

let chan_recv ch =
  match try_recv ch with
  | `Got v -> Some v
  | `Closed -> None
  | `Blocked ->
    let w = { claim = { fired = -1 }; idx = 0; v = VUnit; ok = false } in
    Queue.push w ch.rq;
    wait_claim w.claim [ (ch.rq, w) ];
    if w.ok then Some w.v else None

(* Waiting senders and receivers are woken with nothing: senders panic,
   receivers get None. *)
let chan_close ch =
  ch.closed <- true;
  let rec drain q = match pop_live q with Some w -> w.ok <- false; drain q | None -> () in
  drain ch.rq;
  drain ch.sq

(* Clock.sleep: wait without holding up other tasks. *)
let sleep_ms (ms : int64) =
  if ms > 0L then begin
    let tm = timer_after ms in
    wait_until ~tm (fun () -> rung tm);
    (* a deadline due no later than the sleep rang first and stops it *)
    if stopped !current then raise Cancelled
  end

(* Kept callbacks (Foreign.kept_drain): the calls C made since the last
   look, turned into values on their channels, and the pipe that says one
   came. Nothing until a program gives C one. *)
let kept_drain : (unit -> unit) ref = ref (fun () -> ())
let kept_fd : Unix.file_descr option ref = ref None

(* Run tasks until [finished ()]. *)
let rec schedule finished sp =
  !kept_drain ();
  if not (finished ()) then begin
    let n = Queue.length runq in
    let rec pick i =
      if i = n then false
      else
        let ((cond, _, _, k) as entry) = Queue.pop runq in
        if cond () then (k (); true) else (Queue.push entry runq; pick (i + 1))
    in
    (* On the real clock several timers can be due at once (the scheduler
       was busy past them): they ring in order, the earliest first (of two
       due together, the one set first), before any other task, so a group's
       deadline that passed first stops a sleep or a timeout due after it.
       On virtual time only the timer that rang is due. *)
    let due =
      if !virtual_now <> None then None
      else
        Queue.fold
          (fun acc ((_, _, tm, _) as entry) ->
            match (tm, acc) with
            | Some t, Some (u, _) when (u.at, u.seq) <= (t.at, t.seq) -> acc
            | Some t, _ when rung t -> Some (t, entry)
            | _ -> acc)
          None runq
    in
    let ring_due () =
      match due with
      | Some (_, ((cond, _, _, k) as entry)) when cond () ->
        let rest = Queue.fold (fun acc e -> if e == entry then acc else e :: acc) [] runq in
        Queue.clear runq;
        List.iter (fun e -> Queue.push e runq) (List.rev rest);
        k ();
        true
      | _ -> false
    in
    if not (ring_due () || pick 0) then begin
      let waits =
        Queue.fold (fun acc (_, io, _, _) -> match io with Some ((s : sock), w) when not s.shut -> (s.fd, w) :: acc | _ -> acc) [] runq
      in
      (* C may call a kept callback at any time: not a deadlock *)
      let waits = match !kept_fd with Some fd -> (fd, false) :: waits | None -> waits in
      (* the timer due first; of two due together, the one set first *)
      let first =
        Queue.fold
          (fun acc (_, _, tm, _) ->
            match (tm, acc) with
            | Some t, Some u when (u.at, u.seq) <= (t.at, t.seq) -> acc
            | Some t, _ when not t.rang -> Some t
            | _ -> acc)
          None runq
      in
      if waits = [] && first = None then raise (Panic ("all tasks are blocked (deadlock)", sp));
      match (!virtual_now, first) with
      | Some t, Some tm when waits = [] ->
        (* every task is blocked and none on I/O: jump to the next timer *)
        virtual_now := Some (Float.max t tm.at);
        tm.rang <- true
      | _ ->
        (* on virtual time the clock stands still while a task waits on I/O *)
        let timeout = match (!virtual_now, first) with None, Some tm -> Float.max 0. (tm.at -. now ()) | _ -> -1. in
        (* select() cannot watch descriptors past FD_SETSIZE; then just pause
           briefly. Either way, waiting tasks retry their operation. *)
        let small = List.for_all (fun (fd, _) -> (Obj.magic fd : int) < 1000) waits in
        (if small then
           let rd = List.filter_map (fun (fd, w) -> if w then None else Some fd) waits in
           let wr = List.filter_map (fun (fd, w) -> if w then Some fd else None) waits in
           ignore (try Unix.select rd wr [] timeout with Unix.Unix_error (Unix.EINTR, _, _) -> ([], [], []))
         else Unix.sleepf (if timeout < 0. then 0.001 else Float.min timeout 0.001));
        incr io_epoch
    end;
    schedule finished sp
  end

(* ---------- sockets ----------
   Non-blocking sockets; a task that would block waits in the scheduler. *)
module Sock = struct
  (* retry after the scheduler's next round of waiting for I/O, or as soon as the socket is closed *)
  let wait ?within sk write =
    let e = !io_epoch in
    match within with
    | None -> wait_until ~io:(sk, write) (fun () -> sk.shut || !io_epoch > e)
    | Some (tm, _) -> wait_until ~io:(sk, write) ~tm (fun () -> sk.shut || !io_epoch > e || rung tm)

  (* read_within and write_within: whether the deadline has passed, and the error then *)
  let late = function Some (tm, _) -> rung tm | None -> false
  let late_err = function Some (_, ms) -> Error (Caps.Failed (sprintf "timed out after %Ld ms" ms)) | None -> assert false

  (* Run [op] as this socket's reader (or writer): [op claim] calls [claim ()]
     before each wait (a writer also before its first byte), which is false
     if another task holds the slot; the slot is held from then until [op]
     returns. *)
  let one_at_a_time sk write op =
    let held = ref false in
    let claim () =
      if !held then true
      else if (if write then sk.writing else sk.reading) then false
      else begin
        if write then sk.writing <- true else sk.reading <- true;
        held := true;
        true
      end
    in
    let release () = if !held then (if write then sk.writing <- false else sk.reading <- false) in
    match op claim with
    | r -> release (); r
    | exception e -> release (); raise e

  let busy what = Error (Caps.Failed ("another task is already " ^ what))

  let failed e = Error (Caps.Failed (Unix.error_message e))
  let closed_err what = Error (Caps.Failed (what ^ " is closed"))

  (* "host:port" with a host of [A-Za-z0-9.-] and a port 0..65535, or
     "[ipv6]:port" with the host kept in its brackets *)
  let port_of p = if p <> "" && String.length p <= 5 && String.for_all (fun c -> c >= '0' && c <= '9') p && int_of_string p <= 65535 then Some (int_of_string p) else None

  let parse_addr addr =
    if String.length addr > 0 && addr.[0] = '[' then
      match String.index_opt addr ']' with
      | Some k when k >= 2 && k + 1 < String.length addr && addr.[k + 1] = ':' -> (
        let inner = String.sub addr 1 (k - 1) in
        match (Unix.inet_addr_of_string inner, port_of (String.sub addr (k + 2) (String.length addr - k - 2))) with
        | ip, Some p when Unix.domain_of_sockaddr (Unix.ADDR_INET (ip, 0)) = Unix.PF_INET6 -> Some (String.lowercase_ascii (String.sub addr 0 (k + 1)), p)
        | _ -> None
        | exception Failure _ -> None)
      | _ -> None
    else
    match String.split_on_char ':' addr with
    | [ h; p ]
      when h <> "" && String.for_all (fun c -> (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c = '.' || c = '-') h
           && p <> "" && String.length p <= 5 && String.for_all (fun c -> c >= '0' && c <= '9') p
           && int_of_string p <= 65535 ->
      Some (String.lowercase_ascii h, int_of_string p)
    | _ -> None

  (* The addresses to try for an outgoing connection, IPv4 and IPv6, in the
     resolver's order; a bracketed host is an IPv6 address. *)
  let lookup h port =
    let h = if h = "localhost" then "127.0.0.1" else if h.[0] = '[' then String.sub h 1 (String.length h - 2) else h in
    Unix.getaddrinfo h (string_of_int port) [ Unix.AI_SOCKTYPE Unix.SOCK_STREAM ]
    |> List.filter_map (fun a -> match a.Unix.ai_addr with Unix.ADDR_INET _ as sa -> Some (a.Unix.ai_family, sa) | _ -> None)

  let resolve h =
    if h = "localhost" then Some Unix.inet_addr_loopback
    else
      try Some (Unix.inet_addr_of_string h)
      with Failure _ -> ( try Some (Unix.gethostbyname h).Unix.h_addr_list.(0) with Not_found | Invalid_argument _ -> None)

  let listen allowed addr =
    match parse_addr addr with
    | None -> Error (Caps.Failed "address must be HOST:PORT")
    | Some (h, port) ->
      if not (Caps.permits allowed ~host:h ~port) then Error (Caps.Denied (Printf.sprintf "listen: %s:%d is not granted" h port))
      else if h.[0] = '[' then (
        (* IPv6, and IPv4 too through mapped addresses *)
        let ip = Unix.inet_addr_of_string (String.sub h 1 (String.length h - 2)) in
        let fd = Unix.socket Unix.PF_INET6 Unix.SOCK_STREAM 0 in
        try
          Unix.setsockopt fd Unix.SO_REUSEADDR true;
          Unix.setsockopt fd Unix.IPV6_ONLY false;
          Unix.bind fd (Unix.ADDR_INET (ip, port));
          Unix.listen fd 4096;
          Unix.set_nonblock fd;
          let p = match Unix.getsockname fd with Unix.ADDR_INET (_, p) -> p | _ -> port in
          Ok ({ fd; shut = false; reading = false; writing = false; tls = Tls.Plain; client = None }, p)
        with Unix.Unix_error (e, _, _) -> Unix.close fd; failed e)
      else (
        match resolve h with
        | None -> Error (Caps.Failed ("cannot resolve " ^ h))
        | Some ip -> (
          let fd = Unix.socket Unix.PF_INET Unix.SOCK_STREAM 0 in
          try
            Unix.setsockopt fd Unix.SO_REUSEADDR true;
            Unix.bind fd (Unix.ADDR_INET (ip, port));
            Unix.listen fd 4096;
            Unix.set_nonblock fd;
            let p = match Unix.getsockname fd with Unix.ADDR_INET (_, p) -> p | _ -> port in
            Ok ({ fd; shut = false; reading = false; writing = false; tls = Tls.Plain; client = None }, p)
          with Unix.Unix_error (e, _, _) -> Unix.close fd; failed e))

  let accept sk =
    one_at_a_time sk false (fun claim ->
        let rec go () =
          if sk.shut then closed_err "listener"
          else
            match Unix.accept ~cloexec:true sk.fd with
            | c, _ -> (
              Unix.set_nonblock c;
              let conn = { fd = c; shut = false; reading = false; writing = false; tls = Tls.Plain; client = None } in
              match sk.tls with
              | Tls.Server ctx -> (
                match Tls.server ctx c with
                | s -> conn.tls <- Tls.Session s; Ok conn
                | exception Failure m -> Unix.close c; Error (Caps.Failed m))
              | _ -> Ok conn)
            | exception Unix.Unix_error ((Unix.EINTR | Unix.ECONNABORTED), _, _) -> go ()
            | exception Unix.Unix_error ((Unix.EAGAIN | Unix.EWOULDBLOCK), _, _) ->
              if claim () then (wait sk false; go ()) else busy "accepting on this listener"
            | exception Unix.Unix_error (e, _, _) -> failed e
        in
        go ())

  let connect (n : net) addr =
    match parse_addr addr with
    | None -> Error (Caps.Failed "address must be HOST:PORT")
    | Some (h, port) -> (
      if not (Caps.permits n.hosts ~host:h ~port) then Error (Caps.Denied (Printf.sprintf "net: %s:%d is not granted" h port))
      else
        match lookup h port with
        | [] -> Error (Caps.Failed ("cannot resolve " ^ h))
        | addrs ->
          (* each address in turn; the last failure is the error *)
          let rec try_ = function
            | [] -> assert false
            | (dom, sa) :: rest -> (
              let sk = { fd = Unix.socket dom Unix.SOCK_STREAM 0; shut = false; reading = false; writing = false; tls = Tls.Plain; client = n.client } in
              Unix.set_nonblock sk.fd;
              (* waits can be woken by any socket, so retry until this one says it is connected *)
              let rec go () =
                match Unix.connect sk.fd sa with
                | () -> Ok sk
                | exception Unix.Unix_error (Unix.EISCONN, _, _) -> Ok sk
                | exception Unix.Unix_error ((Unix.EINPROGRESS | Unix.EALREADY | Unix.EAGAIN | Unix.EINTR), _, _) -> (
                  (match wait sk true with () -> () | exception e -> Unix.close sk.fd; raise e);
                  match Unix.getsockopt_error sk.fd with
                  | Some e -> Unix.close sk.fd; failed e
                  | None -> go ())
                | exception Unix.Unix_error (e, _, _) -> Unix.close sk.fd; failed e
              in
              match go () with
              | Error _ as e when rest = [] -> e
              | Error _ -> try_ rest
              | ok -> ok)
          in
          try_ addrs)

  (* One TLS read or write step: Ok n, or Error (Some write) when the socket
     must be ready that way first, or Error None with the message in [m]. *)
  let tls_step s op b off len =
    match Tls.step s op b off len with
    | n when n >= 0 -> `Done n
    | n -> `Wait (n = Tls.want_write)
    | exception Failure m -> `Failed m

  let read ?within sk =
    one_at_a_time sk false (fun claim ->
        let b = Bytes.create 65536 in
        let rec go () =
          if sk.shut then closed_err "connection"
          else
            match sk.tls with
            | Tls.Session s -> (
              match tls_step s 0 b 0 65536 with
              | `Done n -> Ok (Bytes.sub_string b 0 n)
              | `Wait w -> if late within then late_err within else if claim () then (wait ?within sk w; go ()) else busy "reading this connection"
              | `Failed m -> Error (Caps.Failed m))
            | _ ->
            match Unix.read sk.fd b 0 65536 with
            | n -> Ok (Bytes.sub_string b 0 n)
            | exception Unix.Unix_error (Unix.EINTR, _, _) -> go ()
            | exception Unix.Unix_error ((Unix.EAGAIN | Unix.EWOULDBLOCK), _, _) ->
              if late within then late_err within else if claim () then (wait ?within sk false; go ()) else busy "reading this connection"
            | exception Unix.Unix_error (e, _, _) -> failed e
        in
        go ())

  let write ?within sk s =
    one_at_a_time sk true (fun claim ->
        let rec go off =
          if sk.shut then closed_err "connection"
          else if off >= String.length s then Ok ()
          else
            match sk.tls with
            | Tls.Session t -> (
              match tls_step t 1 (Bytes.unsafe_of_string s) off (min (String.length s - off) 0x3fffffff) with
              | `Done n -> go (off + n)
              | `Wait w -> if late within then late_err within else if claim () then (wait ?within sk w; go off) else busy "writing this connection"
              | `Failed m -> Error (Caps.Failed m))
            | _ ->
            match Unix.single_write_substring sk.fd s off (String.length s - off) with
            | n -> go (off + n)
            | exception Unix.Unix_error (Unix.EINTR, _, _) -> go off
            | exception Unix.Unix_error ((Unix.EAGAIN | Unix.EWOULDBLOCK), _, _) ->
              if late within then late_err within else if claim () then (wait ?within sk true; go off) else busy "writing this connection"
            | exception Unix.Unix_error (e, _, _) -> failed e
        in
        (* a writer holds the slot from its first byte: a second writer that
           sent part of its data before finding the slot taken would mix
           the two into the stream *)
        if claim () then go 0 else busy "writing this connection")

  let close sk =
    if not sk.shut then begin
      sk.shut <- true;
      (match sk.tls with
       | Tls.Session s -> Tls.close s
       | Tls.Server c -> Tls.ctx_free c
       | Tls.Plain -> ());
      try Unix.close sk.fd with Unix.Unix_error _ -> ()
    end

  (* Net.connect_tls: connect, then run the client handshake, which checks
     the server's certificate against the host. *)
  let connect_tls ?(offer = true) (n : net) addr =
    match parse_addr addr with
    | None -> Error (Caps.Failed "address must be HOST:PORT")
    | Some (h, _) -> (
      match connect n addr with
      | Error e -> Error e
      | Ok sk -> (
        let h = if h.[0] = '[' then String.sub h 1 (String.length h - 2) else h in
        match Tls.client_with sk.client offer sk.fd h with
        | exception Failure m -> close sk; Error (Caps.Failed m)
        | s ->
          sk.tls <- Tls.Session s;
          let rec go () =
            match tls_step s 2 Bytes.empty 0 0 with
            | `Done _ -> Ok sk
            | `Wait w -> (match wait sk w with () -> go () | exception e -> close sk; raise e)
            | `Failed m -> close sk; Error (Caps.Failed m)
          in
          go ()))

  (* Conn.start_tls: the client handshake on a connection already open,
     checking the server's certificate against [host]. It holds the reading
     and the writing side, so no other task's bytes land in it; a failed
     handshake closes the connection. *)
  let start_tls sk host =
    if sk.shut then closed_err "connection"
    else if sk.tls <> Tls.Plain then Error (Caps.Failed "tls: the connection already speaks TLS")
    else if host = "" || String.length host >= 256 || String.contains host '\000' then Error (Caps.Failed "tls: start_tls needs the server's host name")
    else if sk.reading || sk.writing then busy "using this connection"
    else begin
      sk.reading <- true;
      sk.writing <- true;
      let finish r = sk.reading <- false; sk.writing <- false; (match r with Error _ -> close sk | Ok _ -> ()); r in
      match Tls.client_with sk.client true sk.fd host with
      | exception Failure m -> finish (Error (Caps.Failed m))
      | s ->
        sk.tls <- Tls.Session s;
        let rec go () =
          match tls_step s 2 Bytes.empty 0 0 with
          | `Done _ -> finish (Ok ())
          | `Wait w -> (match wait sk w with () -> go () | exception e -> ignore (finish (Error (Caps.Failed "cancelled"))); raise e)
          | `Failed m -> finish (Error (Caps.Failed m))
        in
        go ()
    end

  (* Listen.on_tls: a listener whose connections speak TLS with this
     certificate and key (PEM text). *)
  let listen_tls allowed alpn addr cert key =
    match listen allowed addr with
    | Error e -> Error e
    | Ok (sk, p) -> (
      match Tls.server_ctx cert key alpn with
      | c -> sk.tls <- Tls.Server c; Ok (sk, p)
      | exception Failure m -> close sk; Error (Caps.Failed m))

  (* Net.get: one plain HTTP/1.1 GET over a socket, read until the server
     closes. Redirects are returned, not followed. *)
  let http_get (n : net) url =
    match Caps.parse_url url with
    | Error m -> Error (Caps.Failed m)
    | Ok u ->
      if not (Caps.permits n.hosts ~host:u.host ~port:u.port) then
        Error (Caps.Denied (Printf.sprintf "net: %s:%d is not granted" u.host u.port))
      else
        match (if u.https then connect_tls ~offer:false else connect) n (Printf.sprintf "%s:%d" u.host u.port) with
        | Error e -> Error e
        | Ok sk ->
          let result =
            match write sk (Caps.http_request u) with
            | Error e -> Error e
            | Ok () ->
              let b = Buffer.create 4096 in
              let rec go () =
                match read sk with
                | Error (Caps.Failed m) when m = Caps.tls_cut -> Caps.parse_http ~cut:true (Buffer.contents b)
                | Error e -> Error e
                | Ok "" -> Caps.parse_http (Buffer.contents b)
                | Ok s ->
                  Buffer.add_string b s;
                  if Buffer.length b > Caps.max_response then Error (Caps.Failed "net: the response is larger than 64 MiB") else go ()
              in
              go ()
          in
          close sk;
          result
end

(* Where limen_eprint writes: the running program's Stderr (set by [run]
   and [make_rt]). *)
let eprint_sink : (string -> unit) ref = ref (fun s -> prerr_string s; flush stderr)

(* Foreign functions: C libraries loaded with dlopen, called through the
   generic stub in ffi_stubs.c. The native backend links the same libraries
   and calls each function through its prototype. *)
module Foreign = struct
  type carg = AInt of int64 | AFloat of float | APtr of string | ABlob of string | AOut | AInOut of int64 array

  external dl_open : string -> nativeint * string = "limen_ffi_open"
  external dl_sym : nativeint -> string -> nativeint = "limen_ffi_sym"
  external call_c : nativeint -> carg array -> float array -> int -> bool -> int * int64 array * int64 array = "limen_ffi_call"
  external call_var : nativeint -> int -> carg array -> float array -> int -> int * int64 array * int64 array = "limen_ffi_call_var"
  external abi_kind : unit -> int = "limen_ffi_abi"
  external is_young : string -> bool = "limen_ffi_is_young" [@@noalloc]
  external buf_addr : (int, Bigarray.int8_unsigned_elt, Bigarray.c_layout) Bigarray.Array1.t -> nativeint = "limen_ffi_buf_addr"

  (* The buffers of `mut b: Bytes` arguments to blocking calls whose task
     was cancelled: C may still write to them, so they are never freed. *)
  let abandoned_bufs = ref []
  external cb_take : bool -> int = "limen_ffi_cb_take"
  external cb_free : bool -> int -> unit = "limen_ffi_cb_free"
  external cb_addr : bool -> int -> nativeint = "limen_ffi_cb_addr"
  external cb_fail : unit -> unit = "limen_ffi_cb_fail"
  external kept_open : int -> int -> nativeint = "limen_ffi_kept_open"
  external kept_pipe : unit -> int = "limen_ffi_kept_fd"
  external kept_take : unit -> (int * int64 array * float array * string array) list = "limen_ffi_kept_take"
  external job_start : nativeint -> int -> carg array -> float array -> int -> nativeint * int = "limen_ffi_job_start"
  external job_done : nativeint -> bool = "limen_ffi_job_done"
  external job_finish : nativeint -> int * int64 array * int64 array = "limen_ffi_job_finish"
  external job_abandon : nativeint -> unit = "limen_ffi_job_abandon"
  external sql_start : nativeint array -> nativeint -> string -> string -> int -> nativeint * int = "limen_sql_start"
  external sql_done : nativeint -> bool = "limen_sql_done"
  external sql_stop : nativeint -> unit = "limen_sql_stop"
  external sql_finish : nativeint -> string = "limen_sql_finish"
  external sql_open : nativeint array -> string -> string -> int -> string = "limen_sql_open"
  external cstr : int64 -> string = "limen_ffi_cstr"
  external peek : int64 -> int -> string = "limen_ffi_peek"
  external sandbox_enter : string -> bool -> bool -> string -> int = "limen_sandbox_enter"

  let permits allowed lib = List.mem "*" allowed || List.mem lib allowed
  let only allowed l = if (l = "*" && List.mem "*" allowed) || (l <> "*" && permits allowed l) then [ l ] else []

  let libs : (string, nativeint) Hashtbl.t = Hashtbl.create 4
  let syms : (string * string, nativeint) Hashtbl.t = Hashtbl.create 16

  (* On Linux lib<name>.so is the name the linker looks for (-l<name>), and it
     may be a linker script rather than the library: glibc's libm.so and
     libc.so, ncurses' libncurses.so, say, name the real shared object
     (libm.so.6) in GROUP ( ... ) or INPUT ( ... ). The linker follows the
     script and the program records the object it names, so the dynamic
     linker loads that; dlopen cannot read a script ("invalid ELF header").
     Given dlopen's error for a script, whose message starts with the path it
     found, the shared objects the script names, in order (AS_NEEDED and -l
     entries left out). *)
  let script_targets err =
    match String.index_opt err ':' with
    | None -> []
    | Some i ->
      let path = String.sub err 0 i in
      if not (Filename.is_relative path) && Filename.check_suffix path ".so" && Sys.file_exists path then
        match In_channel.with_open_bin path (fun ic -> really_input_string ic (min 4096 (in_channel_length ic))) with
        | exception _ -> []
        | text ->
          (* drop comments, then split on spaces and parentheses *)
          let buf = Buffer.create (String.length text) in
          let i = ref 0 and n = String.length text in
          while !i < n do
            if !i + 1 < n && text.[!i] = '/' && text.[!i + 1] = '*' then begin
              (match Interp_util.find_sub text "*/" (!i + 2) with Some j -> i := j + 2 | None -> i := n);
              Buffer.add_char buf ' '
            end
            else begin
              let c = text.[!i] in
              Buffer.add_char buf (if c = '(' || c = ')' || c = ',' || c = '\n' || c = '\t' || c = '\r' then ' ' else c);
              incr i
            end
          done;
          let words = List.filter (( <> ) "") (String.split_on_char ' ' (Buffer.contents buf)) in
          let rec go acc depth = function
            | ("GROUP" | "INPUT") :: rest -> go acc 1 rest
            | "AS_NEEDED" :: rest -> go acc 2 rest
            | w :: rest when depth > 0 ->
              let so = Interp_util.find_sub w ".so" 0 <> None && not (String.starts_with ~prefix:"-l" w) in
              go (if so && depth = 1 then w :: acc else acc) depth rest
            | _ :: rest -> go acc 0 rest
            | [] -> List.rev acc
          in
          if String.length text > 0 && text.[0] = '\x7f' then [] else go [] 0 words
      else []

  (* lib<name>.dylib on macOS, lib<name>.so elsewhere (or what a linker
     script of that name names); "c" is the program itself *)
  let load lib : (nativeint, string) result =
    match Hashtbl.find_opt libs lib with
    | Some h -> Ok h
    | None ->
      let try_open names =
        List.fold_left
          (fun acc n -> match acc with Ok _ -> acc | Error _ -> let h, e = dl_open n in if h <> 0n then Ok h else Error e)
          (Error "") names
      in
      let r = if lib = "c" then try_open [ "" ] else try_open [ "lib" ^ lib ^ ".dylib"; "lib" ^ lib ^ ".so" ] in
      let r =
        match r with
        | Error e -> (
          match script_targets e with
          | [] -> r
          | targets -> ( match try_open targets with Ok h -> Ok h | Error _ -> r))
        | Ok _ -> r
      in
      (match r with Ok h -> Hashtbl.replace libs lib h | Error _ -> ());
      r

  (* Resolve the foreign functions of granted libraries before the program
     starts, so a missing library or symbol is an error up front, as a link
     error is natively. A library the grants do not cover is never loaded
     (loading runs its initialisers): calls into it panic before reaching it. *)
  let resolve granted (items : item list) : (unit, string * Span.t) result =
    List.fold_left
      (fun acc it ->
        match (acc, it) with
        | Ok (), IFn ({ fn_foreign = Some { flib = lib; fsym = sym; ftrusted }; _ } as d) when lib <> "limen" && (ftrusted || permits granted lib) -> (
          match load lib with
          | Error e -> Error (sprintf "foreign: cannot load library `%s`: %s" lib e, d.fn_span)
          | Ok h ->
            let p = dl_sym (if lib = "c" then 0n else h) sym in
            if p = 0n then Error (sprintf "foreign: library `%s` has no function `%s`" lib sym, d.fn_span)
            else (Hashtbl.replace syms (lib, sym) p; Ok ()))
        | _ -> acc)
      (Ok ()) items

  let handle v = VStruct ("Handle", [ ("addr", VInt v) ])

  let copy allowed p n sp =
    if allowed = [] then raise (Panic ("foreign: no library is granted, so C memory cannot be read", sp));
    if n < 0L then raise (Panic (sprintf "foreign.copy: negative length %Ld" n, sp));
    if p = 0L && n > 0L then raise (Panic ("foreign.copy: null pointer", sp));
    if n > Int64.of_int Sys.max_string_length then raise (Panic (sprintf "foreign.copy: length %Ld is too large" n, sp));
    VBytes (peek p (Int64.to_int n))

  (* The runtime's handle table (Ffi.runtime_fns): id -> pointer, uses in
     progress, closed. Ids are random so they cannot be guessed. *)
  type entry = { ptr : int64; mutable uses : int; mutable closed : bool }
  let handles : (int64, entry) Hashtbl.t = Hashtbl.create 8
  let id_rng = lazy (Random.State.make_self_init ())

  let runtime_helper sym args sp =
    let ptr_of = function
      | Some e -> e.ptr
      | None -> 0L
    in
    (* SQLite's functions for limen_sql_run and limen_sql_open, in the order of Ffi.sql_syms *)
    let sql_api () =
      let find s =
        match Hashtbl.find_opt syms ("sqlite3", s) with
        | Some p -> p
        | None -> ( match Hashtbl.find_opt libs "sqlite3" with Some l -> dl_sym l s | None -> 0n)
      in
      let api = Array.of_list (List.map find Ffi.sql_syms) in
      if Array.exists (fun p -> p = 0n) api then failwith ("internal: " ^ sym ^ " without SQLite's functions");
      api
    in
    match (sym, args) with
    | "limen_copy", [ VStruct (_, [ (_, VInt p) ]); VInt n ] -> copy [ "limen" ] p n sp
    | "limen_crypto", [ VInt op; VBytes a; VBytes b; VBytes c; VBytes d ] -> VBytes (Tls.crypto (Int64.to_int op) a b c d)
    | "limen_handle_new", [ VStruct (_, [ (_, VInt p) ]) ] ->
      let rec fresh () =
        let id = Int64.logand (Random.State.int64 (Lazy.force id_rng) Int64.max_int) 0x3FFFFFFFFFFFFFFFL in
        if id = 0L || Hashtbl.mem handles id then fresh () else id
      in
      let id = fresh () in
      Hashtbl.replace handles id { ptr = p; uses = 0; closed = false };
      VInt id
    | "limen_handle_acquire", [ VInt id ] -> (
      match Hashtbl.find_opt handles id with
      | Some e when not e.closed -> e.uses <- e.uses + 1; handle e.ptr
      | _ -> handle 0L)
    | "limen_handle_release", [ VInt id ] -> (
      match Hashtbl.find_opt handles id with
      | Some e when e.uses > 0 ->
        e.uses <- e.uses - 1;
        if e.closed && e.uses = 0 then (Hashtbl.remove handles id; handle (ptr_of (Some e))) else handle 0L
      | _ -> handle 0L)
    | "limen_handle_close", [ VInt id ] -> (
      match Hashtbl.find_opt handles id with
      | Some e when not e.closed ->
        e.closed <- true;
        if e.uses = 0 then (Hashtbl.remove handles id; handle e.ptr) else handle 0L
      | _ -> handle 0L)
    | "limen_sql_run", [ VStruct (_, [ (_, VInt db) ]); VStr text; VBytes params; VInt mode ] ->
      (* one statement on the blocking-call pool (limen_sql_start); a
         cancelled task stops it and still waits for it, as natively *)
      let job, fd = sql_start (sql_api ()) (Int64.to_nativeint db) text params (Int64.to_int mode) in
      if job = 0n then raise (Panic ("sql: cannot start a thread for a statement", sp));
      let s = { fd = (Obj.magic fd : Unix.file_descr); shut = false; reading = false; writing = false; tls = Tls.Plain; client = None } in
      (try wait_until ~io:(s, false) ~cancellable:(not !current.unwinding) (fun () -> sql_done job)
       with e ->
         sql_stop job;
         wait_until ~io:(s, false) ~cancellable:false (fun () -> sql_done job);
         ignore (sql_finish job);
         raise e);
      VBytes (sql_finish job)
    | "limen_sql_open", [ VStr root; VStr name; VInt flags ] -> VBytes (sql_open (sql_api ()) root name (Int64.to_int flags))
    | "limen_bytes_int", [ VBytes b; VInt at ] ->
      if at < 0L || Int64.add at 8L > Int64.of_int (String.length b) then raise (Panic ("limen_bytes_int: no 8 bytes there", sp));
      VInt (String.get_int64_ne b (Int64.to_int at))
    | "limen_bytes_float", [ VBytes b; VInt at ] ->
      if at < 0L || Int64.add at 8L > Int64.of_int (String.length b) then raise (Panic ("limen_bytes_float: no 8 bytes there", sp));
      VFloat (Int64.float_of_bits (String.get_int64_ne b (Int64.to_int at)))
    | "limen_float_bits", [ VFloat x ] -> VInt (Int64.bits_of_float x)
    | "limen_float_from_bits", [ VInt n ] -> VFloat (Int64.float_of_bits n)
    | "limen_eprint", [ VStr s ] -> !eprint_sink (s ^ "\n"); VUnit
    | _ -> failwith ("internal: runtime helper " ^ sym)

  (* ---- the calling convention (see the comment at the top of ffi_stubs.c) ---- *)

  type abi = X64 | Arm64 | Apple

  let abi = lazy (match abi_kind () with 0 -> X64 | 1 -> Arm64 | _ -> Apple)

  let int32 n = Int64.of_int32 (Int64.to_int32 n)

  (* A fixed-size integer from the 64 bits C left: the low ones, as the type
     reads them. *)
  let fixed s bits n = if s then VSInt (bits, sext bits n) else VUInt (bits, wrap bits n)

  (* Kept callbacks: a slot per channel and C signature, for the rest of
     the program (C may still hold the pointer), 32 at most as natively. *)
  let kept_slots : (chan * Ffi.cty list) option array = Array.make 32 None

  let kept_take_all () =
    List.iter
      (fun (k, a, d, strs) ->
        match kept_slots.(k) with
        | None -> ()
        | Some (ch, cps) ->
          let i = ref 0 and f = ref 0 in
          let vs =
            List.map
              (fun (t : Ffi.cty) ->
                match t with
                | Ffi.Float -> let x = d.(!f) in incr f; VFloat x
                | t -> (
                  let n = a.(!i) and str = strs.(!i) in
                  incr i;
                  match t with
                  | Ffi.Fixed (s, b) -> fixed s b n
                  | Ffi.Bool -> VBool (int32 n <> 0L)
                  | Ffi.Handle -> handle n
                  | Ffi.Str -> VStr str
                  | _ -> VInt n))
              cps
          in
          let v = match vs with [] -> VUnit | [ v ] -> v | vs -> VStruct (Ast.tuple_name (List.length vs), List.mapi (fun i v -> (string_of_int i, v)) vs) in
          (* never waits: a waiting receiver gets it, or it is queued past
             the capacity; a closed channel drops it *)
          if not ch.closed then match pop_live ch.rq with Some r -> r.v <- v; r.ok <- true | None -> Queue.push v ch.q)
      (kept_take ())

  (* A new program: the last one's channels are gone, and C's calls still
     queued for them are dropped. *)
  let kept_reset () =
    if !kept_fd <> None then ignore (kept_take ());
    Array.fill kept_slots 0 32 None;
    kept_fd := None;
    kept_drain := fun () -> ()

  (* The pointer C gets for [ch] under C signature [cps]. *)
  let kept_ptr ch cps sp =
    let rec find k = if k = 32 then None else match kept_slots.(k) with Some (c, ps) when c == ch && ps = cps -> Some k | _ -> find (k + 1) in
    let rec free k = if k = 32 then -1 else if kept_slots.(k) = None then k else free (k + 1) in
    let k =
      match find 0 with
      | Some k -> k
      | None ->
        let k = free 0 in
        if k < 0 then raise (Panic ("foreign: C keeps 32 channels already, the most a program can give it", sp));
        kept_slots.(k) <- Some (ch, cps);
        k
    in
    (* the string arguments, by their integer word *)
    let mask, _ =
      List.fold_left
        (fun (m, i) (t : Ffi.cty) -> match t with Ffi.Float -> (m, i) | Ffi.Str -> (m lor (1 lsl i), i + 1) | _ -> (m, i + 1))
        (0, 0) cps
    in
    let p = kept_open k mask in
    kept_fd := Some (Obj.magic (kept_pipe ()) : Unix.file_descr);
    kept_drain := kept_take_all;
    p

  (* A struct's bytes, at C's layout. *)
  let struct_bytes (fs : (string * Ffi.cty) list) v =
    let offs, size = Ffi.layout fs in
    let b = Bytes.make size '\000' in
    let vals = match v with VStruct (_, vs) -> vs | _ -> failwith "internal: foreign struct" in
    List.iter2
      (fun (f, t) o ->
        match (t, List.assoc f vals) with
        | Ffi.Int, VInt n -> Bytes.set_int64_le b o n
        | Ffi.Fixed (_, 8), (VSInt (_, n) | VUInt (_, n)) -> Bytes.set_int8 b o (Int64.to_int n)
        | Ffi.Fixed (_, 16), (VSInt (_, n) | VUInt (_, n)) -> Bytes.set_int16_le b o (Int64.to_int n)
        | Ffi.Fixed (_, 32), (VSInt (_, n) | VUInt (_, n)) -> Bytes.set_int32_le b o (Int64.to_int32 n)
        | Ffi.Fixed (_, _), (VSInt (_, n) | VUInt (_, n)) -> Bytes.set_int64_le b o n
        | Ffi.Bool, VBool x -> Bytes.set_int32_le b o (if x then 1l else 0l)
        | Ffi.Float, VFloat x -> Bytes.set_int64_le b o (Int64.bits_of_float x)
        | Ffi.Handle, VStruct (_, [ (_, VInt n) ]) -> Bytes.set_int64_le b o n
        | _ -> failwith "internal: foreign struct field")
      fs offs;
    b

  (* A struct from C's bytes. *)
  let struct_of_bytes name (fs : (string * Ffi.cty) list) b =
    let offs, _ = Ffi.layout fs in
    VStruct
      ( name,
        List.map2
          (fun (f, t) o ->
            ( f,
              match t with
              | Ffi.Fixed (s, 8) -> fixed s 8 (Int64.of_int (Bytes.get_uint8 b o))
              | Ffi.Fixed (s, 16) -> fixed s 16 (Int64.of_int (Bytes.get_uint16_le b o))
              | Ffi.Fixed (s, 32) -> fixed s 32 (Int64.of_int32 (Bytes.get_int32_le b o))
              | Ffi.Fixed (s, n) -> fixed s n (Bytes.get_int64_le b o)
              | Ffi.Bool -> VBool (Bytes.get_int32_le b o <> 0l)
              | Ffi.Float -> VFloat (Int64.float_of_bits (Bytes.get_int64_le b o))
              | Ffi.Handle -> handle (Bytes.get_int64_le b o)
              | _ -> VInt (Bytes.get_int64_le b o) ))
          fs offs )

  let word b k = let w = Bytes.make 8 '\000' in Bytes.blit b (8 * k) w 0 (min 8 (Bytes.length b - (8 * k))); Bytes.get_int64_le w 0

  (* How a struct travels. x86-64: up to 16 bytes, each eightbyte in an
     integer register unless it is a Float alone (SSE); larger, in memory.
     arm64: 1 to 4 Floats in floating-point registers (a homogeneous
     aggregate); up to 16 bytes in integer registers; larger, copied and
     passed by pointer. *)
  type cls = Words of bool list (* per eightbyte: an SSE one *) | Hfa of int | Memory | Indirect

  let classify (fs : (string * Ffi.cty) list) =
    let offs, size = Ffi.layout fs in
    match Lazy.force abi with
    | X64 ->
      if size > 16 then Memory
      else
        Words
          (List.init ((size + 7) / 8) (fun k ->
               List.for_all2 (fun (_, t) o -> o / 8 <> k || t = Ffi.Float) fs offs))
    | Arm64 | Apple ->
      if List.length fs <= 4 && List.for_all (fun (_, t) -> t = Ffi.Float) fs then Hfa (List.length fs)
      else if size <= 16 then Words (List.init ((size + 7) / 8) (fun _ -> false))
      else Indirect

  (* An argument as the call stub sees it. *)
  type arg =
    | Word of carg (* integer-like, 8 bytes *)
    | Small of int * int64 (* a narrower integer or a Bool (a C int): its size in bytes, and its value *)
    | Dbl of float
    | Agg of (string * Ffi.cty) list * Bytes.t

  (* Lay out a plain call's arguments: the stub's integer words (registers,
     then the stack image) and its 8 doubles. [sret]: the result comes back
     through memory, whose pointer takes x86-64's first integer register. *)
  let place ~sret (args : arg list) =
    let abi = Lazy.force abi in
    let gcap = match abi with X64 -> if sret then 5 else 6 | Arm64 | Apple -> 8 in
    let gp = Array.make gcap (AInt 0L) and ng = ref 0 in
    let fp = Array.make 8 0.0 and nf = ref 0 in
    let sbytes = Bytes.make 128 '\000' and sptr = Array.make 16 None and soff = ref 0 in
    let align a = soff := (!soff + a - 1) / a * a in
    let st_word c = align 8; sptr.(!soff / 8) <- Some c; soff := !soff + 8 in
    let st_bytes b =
      align 8;
      Bytes.blit b 0 sbytes !soff (Bytes.length b);
      soff := !soff + ((Bytes.length b + 7) / 8 * 8)
    in
    let gp_word c = if !ng < gcap then (gp.(!ng) <- c; incr ng) else st_word c in
    let dbl x = if !nf < 8 then (fp.(!nf) <- x; incr nf) else st_word (AInt (Int64.bits_of_float x)) in
    List.iter
      (function
        | Word c -> gp_word c
        | Small (size, n) ->
          if !ng < gcap then (gp.(!ng) <- AInt n; incr ng)
          else if abi = Apple then begin
            (* Apple packs a narrower argument on the stack at its own
               alignment *)
            align size;
            (match size with
             | 1 -> Bytes.set_int8 sbytes !soff (Int64.to_int n)
             | 2 -> Bytes.set_int16_le sbytes !soff (Int64.to_int n)
             | _ -> Bytes.set_int32_le sbytes !soff (Int64.to_int32 n));
            soff := !soff + size
          end
          else st_word (AInt n)
        | Dbl x -> dbl x
        | Agg (fs, b) -> (
          match classify fs with
          | Memory -> st_bytes b
          | Indirect -> gp_word (ABlob (Bytes.to_string b))
          | Hfa n ->
            if !nf + n <= 8 then List.iteri (fun k _ -> dbl (Int64.float_of_bits (word b k))) (List.init n Fun.id)
            else (nf := 8; st_bytes b)
          | Words cls ->
            let ni = List.length (List.filter not cls) and nd = List.length (List.filter Fun.id cls) in
            if !ng + ni <= gcap && !nf + nd <= 8 then List.iteri (fun k sse -> if sse then dbl (Int64.float_of_bits (word b k)) else gp_word (AInt (word b k))) cls
            else begin
              if abi <> X64 then ng := gcap;
              st_bytes b
            end))
      args;
    let nslots = (!soff + 7) / 8 in
    if gcap + nslots > 24 then failwith "internal: foreign call too large";
    let stack = Array.init nslots (fun k -> match sptr.(k) with Some c -> c | None -> AInt (word sbytes k)) in
    (Array.append gp stack, fp)

  (* The stub result kind for a result type, and whether it comes back
     through memory. *)
  let ret_kind (t : Ffi.cty) =
    match t with
    | Ffi.Float -> (1, false)
    | Ffi.Struct (_, fs) -> (
      match classify fs with
      | Memory | Indirect -> (8, Lazy.force abi = X64)
      | Hfa 1 -> (1, false)
      | Hfa 2 -> (3, false)
      | Hfa 3 -> (6, false)
      | Hfa _ -> (7, false)
      | Words [ false ] -> (0, false)
      | Words [ true ] -> (1, false)
      | Words [ false; false ] -> (2, false)
      | Words [ true; true ] -> (3, false)
      | Words [ false; true ] -> (4, false)
      | Words _ -> (5, false))
    | _ -> (0, false)

  (* ---- callbacks: slots of the trampoline pools in ffi_stubs.c ---- *)

  (* slot key -> what to do when C calls it *)
  let cb_handlers : (int, int64 array -> float array -> int64) Hashtbl.t = Hashtbl.create 8

  (* the failure of a callback, raised again (as Fatal) once C is left *)
  let cb_failure : (string * Span.t) option ref = ref None

  let cb_wait = "a callback from C cannot wait (for a task, a channel, a timer or input)"

  let () =
    Callback.register "limen_ffi_callback" (fun key ints floats ->
        match Hashtbl.find_opt cb_handlers key with Some h -> h ints floats | None -> 0L)

  (* The handler for Limen function [name], with C parameters [ps] and result
     [r]: it converts the arguments, calls it, and converts the result. A
     panic, or waiting, ends the program: nothing unwinds through C. *)
  let cb_handler ~call ~cap (name, (cd : fn_decl)) ps r =
    fun ints floats ->
      try
        let ii = ref 0 and fi = ref 0 in
        let args =
          List.map
            (fun (t : Ffi.cty) ->
              match t with
              | Ffi.Float -> let x = floats.(!fi) in incr fi; VFloat x
              | _ -> (
                let n = ints.(!ii) in
                incr ii;
                match t with
                | Ffi.Fixed (s, b) -> fixed s b n
                | Ffi.Bool -> VBool (int32 n <> 0L)
                | Ffi.Handle -> handle n
                | Ffi.Str -> VStr (cstr n)
                | _ -> VInt n))
            ps
        in
        let args = if List.length cd.fn_params > List.length ps then cap :: args else args in
        let res =
          incr cb_depth;
          Fun.protect ~finally:(fun () -> decr cb_depth) (fun () -> call name args)
        in
        match (r, res) with
        | Ffi.Fixed _, (VSInt (_, n) | VUInt (_, n)) -> n
        | Ffi.Int, VInt n -> n
        | Ffi.Float, VFloat x -> Int64.bits_of_float x
        | Ffi.Bool, VBool b -> if b then 1L else 0L
        | Ffi.Handle, VStruct (_, [ (_, VInt n) ]) -> n
        | _ -> 0L
      with e ->
        let failure =
          match e with
          | Panic (m, s) -> ("in a callback from C: " ^ m, s)
          | Fatal (m, s) -> (m, s)
          | Stack_overflow -> ("in a callback from C: stack overflow", cd.fn_span)
          | Effect.Unhandled _ | Cancelled -> (cb_wait, cd.fn_span)
          | e -> ("internal: " ^ Printexc.to_string e, cd.fn_span)
        in
        if !cb_failure = None then cb_failure := Some failure;
        cb_fail ();
        0L

  (* [call name args] calls the top-level function [name], [fns] finds its
     declaration, and [structs] a struct's. *)
  let invoke ?(cells = []) ~call ~fns ~structs (d : fn_decl) args sp =
    let cs = match Ffi.of_decl ~structs d with Ok cs -> cs | Error _ -> failwith "internal: foreign signature" in
    let cap, args =
      if cs.trusted then (VUnit, args)
      else
        match args with
        | (VCap c as cap) :: rest ->
          (* a revocable Foreign: refused once revoked *)
          let rec allowed_of = function
            | CForeign allowed -> allowed
            | CRevocable (r, c) -> if revoked r then raise (Panic ("foreign: revoked", sp)) else allowed_of c
            | _ -> failwith "internal: foreign capability"
          in
          let allowed = allowed_of c in
          if not (permits allowed cs.lib) then raise (Panic (Ffi.denied_msg cs.lib, sp));
          (cap, rest)
        | _ -> failwith "internal: foreign capability"
    in
    match (cs.lib, args) with
    | "limen", args -> runtime_helper cs.sym args sp
    | _ ->
    let taken = ref [] in
    (* `mut b: Bytes`: C writes into a copy outside the OCaml heap (which
       may move while C runs), read back after the call; in order *)
    let bufs = ref [] in
    let release () =
      List.iter (fun (pool, k) -> cb_free pool k; Hashtbl.remove cb_handlers ((if pool then 32 else 0) + k)) !taken;
      taken := []
    in
    Fun.protect ~finally:release @@ fun () ->
    let rec conv ps args =
      match (ps, args) with
      | [], _ -> []
      | (p : Ffi.param) :: ps, _ when p.out -> Word AOut :: conv ps args
      | (p : Ffi.param) :: ps, VBytes s :: args when p.inout && p.cty = Ffi.Bytes ->
        let n = String.length s in
        let ba = Bigarray.Array1.create Bigarray.int8_unsigned Bigarray.c_layout (max 1 n) in
        String.iteri (fun i c -> ba.{i} <- Char.code c) s;
        bufs := (ba, n) :: !bufs;
        Word (AInt (Int64.of_nativeint (buf_addr ba))) :: conv ps args
      | (p : Ffi.param) :: ps, a :: args when p.inout ->
        (* `mut p`: a pointer to slots holding the place's value, read back
           after the call *)
        let w =
          match (p.cty, a) with
          | Ffi.Int, VInt n -> [| n |]
          | Ffi.Fixed _, (VSInt (_, n) | VUInt (_, n)) -> [| n |]
          | Ffi.Float, VFloat x -> [| Int64.bits_of_float x |]
          | Ffi.Bool, VBool b -> [| (if b then 1L else 0L) |]
          | Ffi.Handle, VStruct (_, [ (_, VInt n) ]) -> [| n |]
          | Ffi.Struct (_, fs), v -> let b = struct_bytes fs v in Array.init ((Bytes.length b + 7) / 8) (word b)
          | _ -> failwith "internal: a foreign `mut` argument"
        in
        Word (AInOut w) :: conv ps args
      | p :: ps, a :: args ->
        let c =
          match (p.cty, a) with
          | Ffi.Int, VInt n -> Word (AInt n)
          | Ffi.Fixed (_, 64), (VSInt (_, n) | VUInt (_, n)) -> Word (AInt n)
          | Ffi.Fixed (_, b), (VSInt (_, n) | VUInt (_, n)) -> Small (b / 8, n)
          | Ffi.Float, VFloat x -> Dbl x
          | Ffi.Bool, VBool b -> Small (4, if b then 1L else 0L)
          | (Ffi.Str | Ffi.Bytes), (VStr s | VBytes s) -> Word (APtr s)
          | Ffi.Handle, VStruct (_, [ (_, VInt n) ]) -> Word (AInt n)
          | Ffi.Struct (_, fs), v -> Agg (fs, struct_bytes fs v)
          | Ffi.Fn (cps, r), VFn m ->
            let pool = r = Ffi.Float in
            let k = cb_take pool in
            if k < 0 then raise (Panic ("foreign: too many callbacks in use at once (the interpreter has room for 32)", sp));
            taken := (pool, k) :: !taken;
            Hashtbl.replace cb_handlers ((if pool then 32 else 0) + k) (cb_handler ~call ~cap (m, fns m) cps r);
            Word (AInt (Int64.of_nativeint (cb_addr pool k)))
          | Ffi.Kept cps, VChan ch -> Word (AInt (Int64.of_nativeint (kept_ptr ch cps sp)))
          | _ -> failwith "internal: foreign argument"
        in
        c :: conv ps args
      | _ :: _, [] -> failwith "internal: foreign arity"
    in
    let cargs = conv cs.params args in
    (* C may keep a pointer into a string it was lent (strtod's end) and use
       it in a later call while the string lives, as SPEC.md allows. A
       string still in the minor heap moves at the next collection, so
       promote it first: from then on its address stays put. *)
    if List.exists (function Word (APtr s) -> is_young s | _ -> false) cargs then Gc.minor ();
    let fp = match Hashtbl.find_opt syms (cs.lib, cs.sym) with Some p -> p | None -> failwith "internal: unresolved foreign function" in
    let copy = !taken <> [] in
    let kind, sret = ret_kind cs.ret in
    let status, words, outs =
      match cs.fixed with
      | _ when cs.blocking && !cb_depth = 0 ->
        (* a blocking call runs on a thread of its own while the task waits
           for it like for a socket; a cancelled task leaves it behind, and
           the thread frees what it holds when C returns. In a callback
           from C the task cannot wait, and the call runs here. *)
        let ints, floats, flags =
          match cs.fixed with
          | None -> let ints, floats = place ~sret cargs in (ints, floats, 0)
          | Some k ->
            let word_of = function Word c -> c | Small (_, n) -> AInt n | Dbl x -> AInt (Int64.bits_of_float x) | Agg _ -> AInt 0L in
            let ints, floats =
              if Lazy.force abi = Apple then (List.map word_of cargs, [])
              else
                ( List.filter_map (function Dbl _ -> None | a -> Some (word_of a)) cargs,
                  List.filter_map (function Dbl x -> Some x | _ -> None) cargs )
            in
            (Array.of_list ints, Array.of_list floats, k + 256)
        in
        let job, fd = job_start fp flags ints floats kind in
        if job = 0n then raise (Panic ("foreign: cannot start a thread for a blocking call", sp));
        let s = { fd = (Obj.magic fd : Unix.file_descr); shut = false; reading = false; writing = false; tls = Tls.Plain; client = None } in
        (try wait_until ~io:(s, false) ~cancellable:(not !current.unwinding) (fun () -> job_done job)
         with e -> job_abandon job; abandoned_bufs := !bufs @ !abandoned_bufs; raise e);
        job_finish job
      | None ->
        let ints, floats = place ~sret cargs in
        call_c fp ints floats kind copy
      | Some k ->
        let word_of = function Word c -> c | Small (_, n) -> AInt n | Dbl x -> AInt (Int64.bits_of_float x) | Agg _ -> AInt 0L in
        let ints, floats =
          if Lazy.force abi = Apple then (List.map word_of cargs, [])
          else
            ( List.filter_map (function Dbl _ -> None | a -> Some (word_of a)) cargs,
              List.filter_map (function Dbl x -> Some x | _ -> None) cargs )
        in
        call_var fp (k + if copy then 256 else 0) (Array.of_list ints) (Array.of_list floats) kind
    in
    if status <> 0 then begin
      let m, s = Option.value ~default:("internal: a callback failed", sp) !cb_failure in
      cb_failure := None;
      raise (Fatal (m, s))
    end;
    let of_raw (t : Ffi.cty) n =
      match t with
      | Ffi.Int -> VInt n
      | Ffi.Fixed (s, b) -> fixed s b n
      | Ffi.Float -> VFloat (Int64.float_of_bits n)
      | Ffi.Bool -> VBool (int32 n <> 0L)
      | Ffi.Handle -> handle n
      | Ffi.Str -> VStr (cstr n)
      | _ -> VUnit
    in
    let ret =
      match cs.ret with
      | Ffi.Unit -> []
      | Ffi.Struct (n, fs) ->
        let b = Bytes.create (8 * Array.length words) in
        Array.iteri (fun k w -> Bytes.set_int64_le b (8 * k) w) words;
        [ struct_of_bytes n fs b ]
      | t -> [ of_raw t words.(0) ]
    in
    (* the out slots, then each `mut` parameter's slots, in order *)
    let k = ref 0 in
    let inouts = ref [] in
    let bufs = ref (List.rev !bufs) in
    let outs =
      List.filter_map
        (fun (p : Ffi.param) ->
          if p.out then (incr k; Some (of_raw p.cty outs.(!k - 1)))
          else if p.inout then begin
            let v =
              match p.cty with
              | Ffi.Struct (n, fs) ->
                let _, size = Ffi.layout fs in
                let nw = (size + 7) / 8 in
                let b = Bytes.make (8 * nw) '\000' in
                for i = 0 to nw - 1 do Bytes.set_int64_le b (8 * i) outs.(!k + i) done;
                k := !k + nw;
                struct_of_bytes n fs b
              | Ffi.Bytes -> (
                match !bufs with
                | (ba, n) :: rest -> bufs := rest; VBytes (String.init n (fun i -> Char.chr ba.{i}))
                | [] -> failwith "internal: a foreign `mut` Bytes")
              | t -> incr k; of_raw t outs.(!k - 1)
            in
            inouts := v :: !inouts;
            None
          end
          else None)
        cs.params
    in
    if cells <> [] then List.iter2 (fun c v -> c := v) cells (List.rev !inouts);
    match ret @ outs with
    | [] -> VUnit
    | [ v ] -> v
    | vs -> VStruct (Ast.tuple_name (List.length vs), List.mapi (fun i v -> (string_of_int i, v)) vs)

end

(* ---------- processes ----------
   Same rules as the native runtime: the program name must be granted exactly
   (or `*`), arguments go as a list with no shell, the child's environment is
   PATH plus the variables the Env grant names, stdin is /dev/null, stdout
   comes through a pipe this task waits on, stderr through an unlinked
   temporary file. A child killed by signal N exits with 128 + N. *)
module Proc = struct
  (* The allowlist entries are Caps.exec_entry's: a program or `*`, then the
     argument prefixes it is limited to, matched word for word from the
     first argument. As exec_permits and Cap_exec_only in the C runtime. *)
  let prog_is e p = let q = Caps.exec_prog e in q = "*" || q = p

  let rec prefix_matches ws args =
    match (ws, args) with [], _ -> true | w :: ws, a :: args -> w = a && prefix_matches ws args | _ :: _, [] -> false

  let words p = if p = "" then [] else String.split_on_char ' ' p

  (* [args] None: with some arguments *)
  let permits_args allowed p args =
    List.exists
      (fun e ->
        prog_is e p
        && match (Caps.exec_prefixes e, args) with [], _ | _, None -> true | ps, Some args -> List.exists (fun q -> prefix_matches (words q) args) ps)
      allowed

  let permits allowed p = permits_args allowed p None

  let only allowed p =
    if String.contains p '\n' then []
    else if p = "*" then if List.mem "*" allowed then [ p ] else []
    else
      let mine = List.filter (fun e -> prog_is e p) allowed in
      if mine = [] then []
      else if List.exists (fun e -> Caps.exec_prefixes e = []) mine then [ p ]
      else [ String.concat "\n" (p :: List.concat_map Caps.exec_prefixes mine) ]

  (* `exec.only_args(program, prefixes)`: the prefixes [allowed] covers *)
  let only_args allowed p qs =
    if String.contains p '\n' || String.contains p '\000' || p = "*" then []
    else
      let covers q =
        List.exists
          (fun e ->
            prog_is e p
            && match Caps.exec_prefixes e with
               | [] -> true
               | ps -> List.exists (fun r -> r = "" || q = r || String.starts_with ~prefix:(r ^ " ") q) ps)
          allowed
      in
      let qs = List.filter_map (fun q -> if String.contains q '\n' || String.contains q '\000' then None else Some (Caps.words q)) qs in
      match List.filter covers qs with [] -> [] | kept -> [ String.concat "\n" (p :: kept) ]

  let run ~env_grant allowed prog args : (int * string * string, Caps.ioerr) result =
    if String.contains prog '\000' then Error (Caps.Failed "exec: the program name contains a NUL byte")
    else if List.exists (fun a -> String.contains a '\000') args then Error (Caps.Failed "exec: an argument contains a NUL byte")
    else if not (permits_args allowed prog (Some args)) then
      Error (Caps.Denied (sprintf "exec: `%s` is not granted%s" prog (if permits allowed prog then " with these arguments" else "")))
    else
      match Filename.temp_file "limen-exec-" "" with
      | exception Sys_error m -> Error (Caps.Failed m)
      | tmp -> (
        let errfd = Unix.openfile tmp [ Unix.O_RDWR; Unix.O_CLOEXEC ] 0o600 in
        Sys.remove tmp;
        let devnull = Unix.openfile "/dev/null" [ Unix.O_RDONLY; Unix.O_CLOEXEC ] 0 in
        let rd, wr = Unix.pipe ~cloexec:true () in
        let close_all fds = List.iter (fun fd -> try Unix.close fd with Unix.Unix_error _ -> ()) fds in
        let env =
          Array.of_list
            (List.filter
               (fun kv ->
                 match String.index_opt kv '=' with
                 | Some i -> let k = String.sub kv 0 i in k = "PATH" || List.mem "*" env_grant || List.mem k env_grant
                 | None -> false)
               (Array.to_list (Unix.environment ())))
        in
        match Unix.create_process_env prog (Array.of_list (prog :: args)) env devnull wr errfd with
        | exception Unix.Unix_error (e, _, _) ->
          close_all [ rd; wr; errfd; devnull ];
          Error (Caps.Failed (sprintf "exec: cannot run `%s`: %s" prog (Unix.error_message e)))
        | pid ->
          close_all [ wr; devnull ];
          Unix.set_nonblock rd;
          let sk = { fd = rd; shut = false; reading = false; writing = false; tls = Tls.Plain; client = None } in
          let b = Buffer.create 4096 and chunk = Bytes.create 65536 in
          let rec drain () =
            match Unix.read rd chunk 0 65536 with
            | 0 -> ()
            | n -> Buffer.add_subbytes b chunk 0 n; drain ()
            | exception Unix.Unix_error ((Unix.EAGAIN | Unix.EWOULDBLOCK | Unix.EINTR), _, _) -> Sock.wait sk false; drain ()
            | exception Unix.Unix_error _ -> ()
          in
          drain ();
          Unix.close rd;
          let rec reap () = try snd (Unix.waitpid [] pid) with Unix.Unix_error (Unix.EINTR, _, _) -> reap () in
          let code =
            match reap () with
            | Unix.WEXITED n -> n
            | Unix.WSIGNALED s | Unix.WSTOPPED s -> 128 + signal_number s
          in
          ignore (Unix.lseek errfd 0 Unix.SEEK_SET);
          let ic = Unix.in_channel_of_descr errfd in
          let err = In_channel.input_all ic in
          close_in ic;
          Ok (code, Buffer.contents b, err))
end

(* ---------- stdin ----------
   Read like a socket: a task waiting for input waits in the scheduler, and
   other tasks keep running. One task reads at a time (each gets whole
   lines); the others wait their turn. A regular file is read directly. *)
module Stdin = struct
  let buf = Buffer.create 4096
  let eof = ref false
  let busy = ref false
  let sk = { fd = Unix.stdin; shut = false; reading = false; writing = false; tls = Tls.Plain; client = None }
  let direct = lazy (try (Unix.fstat Unix.stdin).Unix.st_kind = Unix.S_REG with Unix.Unix_error _ -> true)

  let reset () = Buffer.clear buf; eof := false; busy := false

  (* run [f] as the reader; a task cancelled while it waits lets the next one in *)
  let exclusive f =
    wait_until (fun () -> not !busy);
    busy := true;
    match f () with
    | v -> busy := false; v
    | exception e -> busy := false; raise e

  let rec fill () =
    let ready () = Lazy.force direct || match Unix.select [ Unix.stdin ] [] [] 0. with r, _, _ -> r <> [] | exception Unix.Unix_error _ -> true in
    if not (ready ()) then (Sock.wait sk false; fill ())
    else
      let b = Bytes.create 65536 in
      match Unix.read Unix.stdin b 0 65536 with
      | 0 -> eof := true
      | n -> Buffer.add_subbytes buf b 0 n
      | exception Unix.Unix_error (Unix.EINTR, _, _) -> fill ()
      | exception Unix.Unix_error ((Unix.EAGAIN | Unix.EWOULDBLOCK), _, _) -> Sock.wait sk false; fill ()
      | exception Unix.Unix_error _ -> eof := true

  let take n =
    let s = Buffer.contents buf in
    Buffer.clear buf;
    Buffer.add_string buf (String.sub s n (String.length s - n))

  let read_line () =
    exclusive (fun () ->
        let rec go () =
          let s = Buffer.contents buf in
          match String.index_opt s '\n' with
          | Some i -> take (i + 1); Some (String.sub s 0 i)
          | None when !eof -> if s = "" then None else (take (String.length s); Some s)
          | None -> fill (); go ()
        in
        Option.map (fun l -> if String.ends_with ~suffix:"\r" l then String.sub l 0 (String.length l - 1) else l) (go ()))

  let read_all () =
    exclusive (fun () ->
        while not !eof do fill () done;
        let s = Buffer.contents buf in
        Buffer.clear buf;
        s)
end

let rec pmatch p v binds =
  match (p.pdesc, v) with
  | PWild, _ -> true
  | PBind n, _ -> bind binds n v; true
  | PInt n, VInt m -> Int64.equal n m
  | PInt n, (VUInt (_, m) | VSInt (_, m)) -> Int64.equal n m
  | PStr s, VStr t -> s = t
  | PBool b, VBool c -> b = c
  | PVariant (_, vn, args), VEnum (_, vn', vals) ->
    vn = vn'
    &&
    let args = fill_rest args (List.length vals) in
    List.length args = List.length vals && List.for_all2 (fun p v -> pmatch p v binds) args vals
  | PTuple [], VUnit -> true
  | PTuple ps, VStruct (_, fs) when List.length (fill_rest ps (List.length fs)) = List.length fs ->
    List.for_all2 (fun p (_, v) -> pmatch p v binds) (fill_rest ps (List.length fs)) fs
  | PList ps, VList a -> (
    let n = Array.length a in
    match list_parts ps with
    | before, None, _ -> List.length before = n && List.for_all2 (fun p i -> pmatch p a.(i) binds) before (List.init n Fun.id)
    | before, Some rest, after ->
      let k = List.length before and j = List.length after in
      k + j <= n
      && List.for_all2 (fun p i -> pmatch p a.(i) binds) before (List.init k Fun.id)
      && List.for_all2 (fun p i -> pmatch p a.(n - j + i) binds) after (List.init j Fun.id)
      && ((match rest with Some name -> bind binds name (VList (Array.sub a k (n - k - j))) | None -> ());
          true))
  | PStruct (_, _, fields, _), VStruct (_, fs) -> List.for_all (fun (n, _, q) -> pmatch q (field_of n fs) binds) fields
  | PAs (q, n, _), _ -> pmatch q v binds && (bind binds n v; true)
  | POr alts, _ ->
    (* a failed alternative's bindings are undone *)
    let saved = binds.vars in
    List.exists (fun alt -> pmatch alt v binds || (binds.vars <- saved; false)) alts
  | _ -> false


(* `limen test --coverage`: where each statement and block value that ran
   starts, as (file, offset). None when coverage is off, which costs one
   load per statement. *)
let coverage : (string * int, unit) Hashtbl.t option ref = ref None

let covered (sp : Span.t) = match !coverage with Some t -> Hashtbl.replace t (sp.file, sp.lo) () | None -> ()

let rec eval rt env e : value =
  match e.edesc with
  | EInt n -> (match Types.repr e.ety with Types.TFixed (false, b) -> VUInt (b, n) | Types.TFixed (true, b) -> VSInt (b, sext b n) | _ -> VInt n)
  | EFloat x -> VFloat x
  | EBool b -> VBool b
  | EUnit -> VUnit
  | EStr parts ->
    VStr (String.concat "" (List.map (function SPLit s -> s | SPExpr x -> show (eval rt env x)) parts))
  | EVar n -> (
    match e.ecallee with
    | Some d -> VFn d.fn_name
    | None ->
      let v = eval_var rt env n e.espan in
      (* a top-level function: remember which, so later calls skip the search *)
      (match v with VFn m when m == n || String.equal m n -> e.ecallee <- Hashtbl.find_opt rt.fns n | _ -> ());
      v)
  | EList es -> VList (Array.of_list (List.map (eval rt env) es))
  | EBin (And, a, b) -> if as_bool (eval rt env a) then eval rt env b else VBool false
  | EBin (Or, a, b) -> if as_bool (eval rt env a) then VBool true else eval rt env b
  | EBin (Else, a, b) -> (
    match eval rt env a with
    | VEnum (_, ("Some" | "Ok"), [ x ]) -> x
    | _ -> eval rt env b)
  | EBin (op, a, b) ->
    let x = eval rt env a in
    let y = eval rt env b in
    binop op x y e.espan
  | EUn (Neg, a) -> (
    match eval rt env a with
    | VInt n -> VInt (Int64.neg n)
    | VSInt (b, n) -> VSInt (b, sext b (Int64.neg n))
    | VFloat x -> VFloat (-.x)
    | _ -> failwith "internal: neg")
  | EUn (Not, a) -> VBool (not (as_bool (eval rt env a)))
  | EUn (BitNot, a) -> (
    match eval rt env a with
    | VInt n -> VInt (Int64.lognot n)
    | VUInt (b, n) -> VUInt (b, wrap b (Int64.lognot n))
    | VSInt (b, n) -> VSInt (b, Int64.lognot n)
    | _ -> failwith "internal: bitwise not")
  | ENamed _ -> failwith "internal: the checker puts named arguments in order"
  | EMut _ -> failwith "internal: a mut argument outside a call"
  | ECall (c, args) when List.exists is_mut args ->
    (* a call with `mut` arguments: never kept, since it changes the caller *)
    let fv =
      match c.ecallee with
      | Some d -> `Fn d
      | None -> ( match eval rt env c with VFn n -> `Fn (Hashtbl.find rt.fns n) | v -> `Value v)
    in
    (match fv with
     | `Fn d when d.fn_foreign <> None ->
       (* C gets each `mut` place's value in a temporary and the place gets
          the temporary back once C returns; a cancelled blocking call
          leaves the place as it was *)
       let cells = List.map (arg_cell rt env) args in
       let muts = List.filter_map (fun ((a : expr), (c, _)) -> if is_mut a then Some c else None) (List.combine args cells) in
       Fun.protect ~finally:(fun () -> List.iter (fun (_, back) -> back ()) cells) (fun () ->
           Foreign.invoke ~cells:muts d (List.map (fun (c, _) -> settle c) cells) e.espan
             ~call:(fun m args -> call_fn rt (Hashtbl.find rt.fns m) args)
             ~fns:(Hashtbl.find rt.fns) ~structs:(Hashtbl.find_opt rt.structs))
     | `Fn d -> mut_call rt d (List.map (arg_cell rt env) args)
     | `Value (VClosure (ps, body, cenv)) ->
       (* a closure's parameters are bound to the cells, as a function's are *)
       let cells = List.map (arg_cell rt env) args in
       Fun.protect ~finally:(fun () -> List.iter (fun (_, back) -> back ()) cells) (fun () ->
           checkpoint ();
           let sc = scope () in
           List.iter2 (fun p (c, _) -> sc.vars <- (p, c) :: sc.vars) ps cells;
           try eval rt (sc :: cenv) body with Return v -> v)
     | `Value _ -> failwith "internal: a mut call of a value")
  | EMethod (recv, name, _, args) when is_mut recv || List.exists is_mut args ->
    let recv = arg_cell rt env recv in
    let args = List.map (arg_cell rt env) args in
    let d =
      match !(fst recv) with
      | VStruct (n, _) | VEnum (n, _, _) -> Hashtbl.find_opt rt.fns (n ^ "::" ^ name)
      | _ -> None
    in
    (match d with Some d -> mut_call rt d (recv :: args) | None -> failwith ("internal: a mut call of method " ^ name))
  | ECall ({ ecallee = Some d; _ }, args) when d.fn_foreign = None -> (
    (* a call to a known top-level function: no name to look up *)
    let avs = List.map (eval rt env) args in
    match !keeping with
    | Some k -> (
      let en =
        match List.assq_opt d k.calls with
        | Some en -> en
        | None ->
          let keep = d.fn_gen = [] && List.for_all (fun (a : expr) -> plain_type a.ety) args && pure_fn rt d in
          let en = new_entry keep in
          k.calls <- (d, en) :: k.calls;
          en
      in
      match kept en avs with
      | Some v -> v
      | None -> record en avs (call_fn rt d avs))
    | _ -> call_fn rt d avs)
  | ECall (c, args) ->
    let fv = eval rt env c in
    let avs = List.map (eval rt env) args in
    apply rt fv avs e.espan
  | EMethod (recv, "remove", _, [ arg ]) when (match Types.repr recv.ety with TMap _ -> true | _ -> false) ->
    (* the place first, then the key *)
    let root, path = place rt env recv in
    let k = key_of (eval rt env arg) in
    place_set rt root path (fun cur ->
        match cur () with VMap mv -> VMap { mv with m = KM.remove k mv.m } | _ -> failwith "internal: remove");
    VUnit
  | EMethod ({ edesc = EVar n; _ }, name, _, args)
    when (match find_var env n with Some { contents = VBytes _ | VBBuf _ } -> List.mem name Check.bytes_mutators | _ -> false) ->
    (* in place, in bytes this variable owns; the arguments first, since
       they may read the variable *)
    let avs = List.map (eval rt env) args in
    bytes_change (own_bytes (Option.get (find_var env n))) name avs e.espan;
    VUnit
  | EMethod (recv, name, _, args) when Types.repr recv.ety = TBytes && List.mem name Check.bytes_mutators ->
    (* the place first, then the arguments *)
    let root, path = place rt env recv in
    let avs = List.map (eval rt env) args in
    place_set rt root path (fun cur ->
        match cur () with
        | VBytes x ->
          let b = { bb = Bytes.of_string x; bl = String.length x } in
          bytes_change b name avs e.espan;
          settle_bbuf b
        | _ -> failwith "internal: a bytes change");
    VUnit
  | EMethod ({ edesc = EVar n; _ }, "push", _, [ arg ]) when (match find_var env n with Some { contents = VList _ | VBuf _ } -> true | _ -> false) ->
    (* in place, growing by doubling; the argument first, since it may read
       the list (which turns it back into an ordinary one) *)
    let v = eval rt env arg in
    let b = own (Option.get (find_var env n)) in
    if b.len = Array.length b.items then begin
      let bigger = Array.make (2 * b.len) VUnit in
      Array.blit b.items 0 bigger 0 b.len;
      b.items <- bigger
    end;
    b.items.(b.len) <- v;
    b.len <- b.len + 1;
    VUnit
  | EMethod ({ edesc = EVar n; _ }, "truncate", _, [ arg ]) when (match find_var env n with Some { contents = VList _ | VBuf _ } -> true | _ -> false) -> (
    (* in place, keeping the room, as natively *)
    match eval rt env arg with
    | VInt k ->
      let r = Option.get (find_var env n) in
      let len = match !r with VBuf b -> b.len | VList a -> Array.length a | _ -> 0 in
      if k < 0L || k > Int64.of_int len then raise (Panic (Core.msg_list_truncate k len, e.espan));
      let k = Int64.to_int k in
      if k < len then begin
        let b = own r in
        Array.fill b.items k (b.len - k) VUnit;
        b.len <- k
      end;
      VUnit
    | _ -> failwith "internal: truncate")
  | EMethod (recv, "truncate", _, [ arg ]) when (match Types.repr recv.ety with TList _ -> true | _ -> false) ->
    (* the place first, then the argument *)
    let root, path = place rt env recv in
    let k = match eval rt env arg with VInt k -> k | _ -> failwith "internal: truncate" in
    place_set rt root path (fun cur ->
        match cur () with
        | VList arr ->
          let len = Array.length arr in
          if k < 0L || k > Int64.of_int len then raise (Panic (Core.msg_list_truncate k len, e.espan));
          VList (Array.sub arr 0 (Int64.to_int k))
        | _ -> failwith "internal: truncate");
    VUnit
  | EMethod (recv, "push", _, [ arg ]) ->
    (* the place first, then the argument *)
    let root, path = place rt env recv in
    let v = eval rt env arg in
    place_set rt root path (fun cur ->
        match cur () with VList arr -> VList (Array.append arr [| v |]) | _ -> failwith "internal: push");
    VUnit
  | EMethod ({ edesc = EVar en; _ }, name, _, args) when find_var env en = None && Hashtbl.mem rt.enums en ->
    apply rt (ctor_value rt en name) (List.map (eval rt env) args) e.espan
  | EMethod (recv, name, _, args) when peek_bytes env recv <> None && name <> "slice" && name <> "to_list" && name <> "to_str" ->
    (* a read of bytes being changed in place, without settling them *)
    let avs = List.map (eval rt env) args in
    let b = Option.get (peek_bytes env recv) in
    (match bytes_read (Bytes.unsafe_to_string b.bb) b.bl name avs e.espan with
     | Some v -> v
     | None -> call_method rt (settle_bbuf b) name avs e.espan)
  | EMethod (recv, name, _, args) -> (
    match peek env recv with
    | Some b when name = "len" && args = [] -> VInt (Int64.of_int b.len)
    | Some b when name = "is_empty" && args = [] -> VBool (b.len = 0)
    | Some b ->
      (* the method sees a copy; it reads the whole list anyway *)
      let rv = VList (Array.sub b.items 0 b.len) in
      let avs = List.map (eval rt env) args in
      call_method rt rv name avs e.espan
    | None -> (
      let rv =
        match recv.edesc with
        | EVar n
          when !nested_bufs
               && List.for_all (fun (a : expr) -> match a.edesc with EVar _ | EInt _ | EBool _ -> true | _ -> false) args -> (
          (* a struct variable holding a list buffer is lent to the method
             as it is, not settled: settling copies the list, and a loop
             such as `while !h.is_empty()` would copy it every time. The
             parameter can't change it, and anything the method keeps of it
             is settled, which copies; the arguments are plain, so nothing
             changes the variable while the method runs. *)
          match find_var env n with Some { contents = VStruct _ as v } when holds_buf v -> v | _ -> eval rt env recv)
        | _ -> eval rt env recv
      in
      let avs = List.map (eval rt env) args in
      match (!keeping, rv) with
      | Some k, (VStr _ | VBytes _ | VList _) when List.mem name heavy_methods ->
        let en =
          match List.assoc_opt name k.methods with
          | Some en -> en
          | None ->
            let en = new_entry true in
            k.methods <- (name, en) :: k.methods;
            en
        in
        let avs' = rv :: avs in
        (match kept en avs' with Some v -> v | None -> record en avs' (call_method rt rv name avs e.espan))
      | _ -> call_method rt rv name avs e.espan))
  | EField ({ edesc = EVar en; _ }, name, _) when find_var env en = None && Hashtbl.mem rt.enums en ->
    ctor_value rt en name
  | EField ({ edesc = EVar en; _ }, name, _)
    when !nested_bufs && (match find_var env en with Some { contents = VStruct _ as v } -> holds_buf v | _ -> false) ->
    (* one field of a struct variable that holds a list buffer: read it
       without settling the whole struct, so a `self.n` between two
       `mut self.items` calls leaves the buffer to change in place *)
    settle_deep (field rt !(Option.get (find_var env en)) name)
  | EField (recv, name, _) -> field rt (eval rt env recv) name
  | EIndex (a, i) when peek_bytes env a <> None -> (
    match eval rt env i with
    | VInt k ->
      let b = Option.get (peek_bytes env a) in
      if k < 0L || k >= Int64.of_int b.bl then raise (Panic (Core.msg_bytes_index k b.bl, e.espan));
      vint (Char.code (Bytes.get b.bb (Int64.to_int k)))
    | _ -> failwith "internal: index")
  | EIndex (a, i) when peek env a <> None -> (
    let b = Option.get (peek env a) in
    match eval rt env i with
    | VInt k ->
      if k < 0L || k >= Int64.of_int b.len then
        raise (Panic (Core.msg_list_index k b.len, e.espan));
      b.items.(Int64.to_int k)
    | _ -> failwith "internal: index")
  | EIndex (a, i) -> (
    (* the collection, then the index *)
    let av = eval rt env a in
    match (av, eval rt env i) with
    | VMap mv, k -> (
      match KM.find_opt (key_of k) mv.m with
      | Some (_, v) -> v
      | None -> raise (Panic (Core.msg_key (show ~top:false k), e.espan)))
    | VList arr, VInt k ->
      if k < 0L || k >= Int64.of_int (Array.length arr) then
        raise (Panic (Core.msg_list_index k (Array.length arr), e.espan));
      arr.(Int64.to_int k)
    | VBytes b, VInt k ->
      if k < 0L || k >= Int64.of_int (String.length b) then
        raise (Panic (Core.msg_bytes_index k (String.length b), e.espan));
      vint (Char.code b.[Int64.to_int k])
    | _ -> failwith "internal: index")
  | ETry (x, ctx) -> (
    match eval rt env x with
    | VEnum (_, ("Ok" | "Some"), [ v ]) -> v
    | VEnum (_, ("Err" | "None"), _) as r when ctx = None -> raise (Return r)
    | VEnum (_, ("Err" | "None"), cause) -> (
      (* `x? "context"`: the error becomes `dyn Error` (values carry their
         type, so that changes nothing here), wrapped with the context *)
      let text = eval rt env (Option.get ctx) in
      let err = match cause with [ c ] -> VStruct ("WrappedError", [ ("context", text); ("inner", c) ]) | _ -> text in
      raise (Return (VEnum ("Result", "Err", [ err ]))))
    | _ -> failwith "internal: try")
  | EIf (c, b, els) -> (
    if as_bool (eval rt env c) then eval_block rt env b
    else match els with Some x -> eval rt env x | None -> VUnit)
  | EMatch (s, arms) ->
    let v = eval rt env s in
    let rec go = function
      | [] -> raise (Panic ("no `match` arm matched " ^ show ~top:false v, e.espan))
      | a :: rest ->
        let binds = scope () in
        if pmatch a.apat v binds && (match a.aguard with Some g -> as_bool (eval rt (binds :: env) g) | None -> true) then
          eval rt (binds :: env) a.abody
        else go rest
    in
    go arms
  | ESelect arms ->
    (* evaluate every channel and value first, in order; then run the first
       ready arm, or `_`, or wait until one is ready *)
    let ops =
      List.map
        (fun a ->
          let on = match a.sguard with Some g -> as_bool (eval rt env g) | None -> true in
          match a.sop with
          | SelRecv (b, ch) -> let c = eval rt env ch in if on then `Recv (b, c) else `Off
          | SelSend (ch, v) ->
            let c = eval rt env ch in
            let x = eval rt env v in
            if on then `Send (c, x) else `Off
          | SelAfter (clk, ms) ->
            ignore (eval rt env clk);
            let ms = match eval rt env ms with VInt n -> n | _ -> 0L in
            if on then `After ms else `Off
          | SelDefault -> `Default)
        arms
    in
    if (not (List.exists (function `Recv _ | `Send _ | `After _ | `Default -> true | `Off -> false) ops)) then
      raise (Panic ("every arm of this `select` is turned off by its guard", e.espan));
    let closed_send () = raise (Panic ("send on a closed channel", e.espan)) in
    (* a timeout counts from now, after every operand was evaluated *)
    let start = now () in
    let ops = List.mapi (fun i op -> (i, op)) ops in
    (* the first operation that can happen now, in order: (arm, received) *)
    let rec first = function
      | [] -> None
      | (i, `Recv (_, VChan ch)) :: rest -> (
        match try_recv ch with `Got v -> Some (i, Some v) | `Closed -> Some (i, None) | `Blocked -> first rest)
      | (i, `Send (VChan ch, x)) :: rest -> (
        match try_send ch x with `Done -> Some (i, None) | `Closed -> closed_send () | `Blocked -> first rest)
      | (i, `After ms) :: _ when ms <= 0L -> Some (i, None)
      | _ :: rest -> first rest
    in
    let i, got =
      match (first ops, List.find_opt (fun (_, op) -> op = `Default) ops) with
      | Some r, _ -> r
      | None, Some (d, _) -> (d, None)
      | None, None ->
        (* wait on every channel at once; the first to act claims the select *)
        let cl = { fired = -1 } in
        let queued =
          List.filter_map
            (fun (i, op) ->
              match op with
              | `Recv (_, VChan ch) -> let w = { claim = cl; idx = i; v = VUnit; ok = false } in Queue.push w ch.rq; Some (ch.rq, w)
              | `Send (VChan ch, x) -> let w = { claim = cl; idx = i; v = x; ok = false } in Queue.push w ch.sq; Some (ch.sq, w)
              | _ -> None)
            ops
        in
        (* the earliest timeout wins; on a tie, the first written *)
        let after =
          List.fold_left
            (fun best (i, op) ->
              match (op, best) with
              | `After ms, _ ->
                let tm = timer_after ~from:start ms in
                (match best with Some (_, b) when b.at <= tm.at -> best | _ -> Some (i, tm))
              | _ -> best)
            None ops
        in
        wait_claim ?tm:(Option.map snd after) cl queued;
        if cl.fired = -1 then cl.fired <- fst (Option.get after); (* the timeout *)
        let i = cl.fired in
        match List.find_opt (fun (_, w) -> w.idx = i) queued with
        | Some (_, w) -> (
          match List.assoc i ops with
          | `Recv _ -> (i, if w.ok then Some w.v else None)
          | _ -> if w.ok then (i, None) else closed_send ())
        | None -> (i, None)
    in
    let binds = scope () in
    (match List.assoc i ops with
     | `Recv (b, _) -> Option.iter (fun (n, _) -> bind binds n (match got with Some v -> some v | None -> none)) b
     | _ -> ());
    eval rt (binds :: env) (List.nth arms i).sbody
  | EBlock b -> eval_block rt env b
  | EClosure (ps, body) -> VClosure (List.map (fun (n, _, _) -> n) ps, body, [ snapshot env ])
  | EStruct (name, _, fields) ->
    let decl = Hashtbl.find rt.structs name in
    let vals = List.map (fun (f, _, x) -> (f, eval rt env x)) fields in
    VStruct (name, List.map (fun (f, _, _) -> (f, field_of f vals)) decl.st_fields)
  | EDyn (x, _) -> eval rt env x (* values carry their type, so methods dispatch on it *)
  | EPipe _ -> failwith "pipes are expanded when modules load"
  | ESafe (base, x, rest, flat) -> (
    match eval rt env base with
    | VEnum (_, "Some", [ v ]) ->
      let r = eval rt (scope_of x v :: env) rest in
      if flat then r else some r
    | _ -> none)
  | EWith (base, fields) -> (
    (* the base first, then the new values; a plain variable is read last,
       as the native backend does to reuse it in place *)
    let early = match base.edesc with EVar _ -> None | _ -> Some (eval rt env base) in
    let vals = List.map (fun (fname, _, x) -> (fname, eval rt env x)) fields in
    match (match early with Some v -> v | None -> eval rt env base) with
    | VStruct (n, fs) -> VStruct (n, List.map (fun (k, v) -> (k, Option.value ~default:v (List.assoc_opt k vals))) fs)
    | _ -> failwith "internal: with on a non-struct")
  | EGroup (name, interleaved, until, b) ->
    (* tasks are coroutines; the group waits until every one has a result *)
    let t = !current in
    let g =
      { tasks = []; kept = []; gcancelled = false; gparent = t.sink; ordered = not interleaved; body_done = false;
        waiting = Queue.create () }
    in
    if g.ordered then live_groups := g :: !live_groups;
    let finish () = live_groups := List.filter (fun o -> o != g) !live_groups in
    (* the body has ended: the tasks' output can start to go out *)
    let body_ended () =
      if not g.body_done then begin
        g.body_done <- true;
        advance rt.out g
      end
    in
    let joined = ref false in
    (match until with
     | None -> ()
     | Some (clk, ms) ->
       ignore (eval rt env clk);
       let ms = match eval rt env ms with VInt n -> n | _ -> 0L in
       if ms <= 0L then g.gcancelled <- true
       else begin
         (* the deadline: a coroutine of its own that cancels the tasks when the time comes *)
         let tm = timer_after ms in
         spawn_fiber { cancelled = false; scopes = []; sink = None; unwinding = false; updating = None } (fun () ->
             wait_until ~tm ~cancellable:false (fun () -> !joined || rung tm);
             if not !joined then cancel_group g)
       end);
    let sc = scope_of name (VGroup g) in
    (try
       (match until with
        | None -> ignore (eval_block rt (sc :: env) b)
        | Some _ -> (
          (* the deadline stops the body at its next wait; then the join goes on *)
          t.scopes <- g :: t.scopes;
          let leave () = t.scopes <- List.tl t.scopes in
          try ignore (eval_block rt (sc :: env) b); leave () with
          | Cancelled when g.gcancelled && (not t.cancelled) && not (List.exists (fun o -> o.gcancelled) (List.tl t.scopes)) ->
            t.unwinding <- false;
            leave ()
          | e -> leave (); raise e));
       body_ended ();
       wait_until (fun () -> group_finished g)
     with e ->
       (* abandoned (a panic, or this task was cancelled): a cancellation
          reaches the group's tasks too; either way wait for them *)
       body_ended ();
       if stopped !current then cancel_group g;
       wait_until ~cancellable:false (fun () -> group_finished g);
       joined := true;
       finish ();
       raise e);
    joined := true;
    finish ();
    let results = List.rev_map snd g.tasks in
    (* a panic ended only its task; the group passes the first one on *)
    List.iter (fun r -> match !r with Some (Failed (m, s)) -> raise (Panic (m, s)) | _ -> ()) results;
    let result r =
      match (!r, until) with
      | Some (Done v), None -> v
      | Some (Done v), Some _ -> some v
      | _, Some _ -> none (* cancelled *)
      | _ -> VUnit
    in
    let kept = List.rev g.kept in
    VList (Array.of_list (List.concat (List.map2 (fun keep r -> if keep then [ result r ] else []) kept results)))

and eval_var rt env n sp =
  match find_var env n with
  | Some r -> settle r
  | None -> (
    if Hashtbl.mem rt.fns n then VFn n
    else
      match Hashtbl.find_opt rt.ctors n with
      | Some en -> ctor_value rt en n
      | None ->
        if n = "panic" then VPanicFn
        else if n = "channel" then VChanFn
        else if n = "atomic" || n = "shared" then VBuiltin n
        else if n = "assert" || n = "assert_eq" || n = "map" || n = "catch" || n = "bytes" || n = "bytes_of" || n = "keep" then VBuiltin n
        else raise (Panic ("internal: unbound name " ^ n, sp)))

and ctor_value rt en vn =
  let e = Hashtbl.find rt.enums en in
  match List.find (fun (v, _, _) -> v = vn) e.en_variants with
  | _, _, [] -> VEnum (en, vn, [])
  | _ -> VCtor (en, vn)

and field rt v name =
  match (v, name) with
  | VStruct (_, fs), _ -> field_of name fs
  | VCap CRoot, "net" -> VCap (CNet { hosts = rt.grants.net; client = None })
  | VCap CRoot, "fs" -> (
    match rt.grants.fs with
    | Some (root, ro) -> VCap (CFs { Caps.root = Some root; ro; top = root })
    | None -> VCap (CFs { Caps.root = None; ro = true; top = "/" }))
  | VCap CRoot, "stdout" -> VCap CStdout
  | VCap CRoot, "stderr" -> VCap CStderr
  | VCap CRoot, "clock" -> VCap CClock
  | VCap CRoot, "listen" -> VCap (CListen (rt.grants.listen, ""))
  | VCap CRoot, "rand" -> VCap CRand
  | VCap CRoot, "stdin" -> VCap CStdin
  | VCap CRoot, "env" -> VCap (CEnv rt.grants.env)
  | VCap CRoot, "exec" -> VCap (CExec (List.filter_map Caps.exec_entry rt.grants.exec))
  | VCap CRoot, "foreign" -> VCap (CForeign rt.grants.foreign)
  | _ -> failwith ("internal: field " ^ name)

and apply rt fv args sp =
  match fv with
  | VFn n when String.length n > 5 && (String.sub n 0 6 = "List::" || String.sub n 0 5 = "Map::")
               && (match Hashtbl.find_opt rt.fns n with Some d -> d.fn_span.file = Prelude.methods_file | None -> false) ->
    limen_method rt n args sp
  | VFn n ->
    let d = Hashtbl.find rt.fns n in
    if d.fn_foreign <> None then
      Foreign.invoke d args sp
        ~call:(fun m args -> call_fn rt (Hashtbl.find rt.fns m) args)
        ~fns:(Hashtbl.find rt.fns) ~structs:(Hashtbl.find_opt rt.structs)
    else call_fn rt d args
  | VClosure (ps, body, cenv) -> (
    checkpoint ();
    let sc = scope () in
    List.iter2 (fun p a -> bind sc p a) ps args;
    try eval rt (sc :: cenv) body with Return v -> v)
  | VCtor (en, vn) -> VEnum (en, vn, args)
  | VBuiltin "assert" -> (
    match args with
    | [ VBool true ] -> VUnit
    | _ -> raise (Panic ("assertion failed", sp)))
  | VBuiltin "assert_eq" -> (
    match args with
    | [ a; b ] when equal a b -> VUnit
    | [ a; b ] -> raise (Panic (sprintf "assertion failed: %s != %s" (show ~top:false a) (show ~top:false b), sp))
    | _ -> raise (Panic ("assertion failed", sp)))
  | VBuiltin "keep" -> VUnit
  | VBuiltin "catch" -> (
    match args with
    | [ f ] -> ( try ok (apply rt f [] sp) with Panic (m, _) -> VEnum ("Result", "Err", [ VStr m ]))
    | _ -> failwith "internal: catch")
  | VBuiltin "bytes" -> (
    match args with
    | [ VList xs ] ->
      VBytes
        (String.init (Array.length xs) (fun i ->
             match xs.(i) with
             | VInt n when n >= 0L && n <= 255L -> Char.chr (Int64.to_int n)
             | VInt n -> raise (Panic (Core.msg_byte_range n, sp))
             | _ -> failwith "internal: bytes"))
    | _ -> failwith "internal: bytes")
  | VBuiltin "bytes_of" -> (
    match args with
    | [ v; VInt n ] ->
      let c = byte_of v sp in
      if n < 0L then raise (Panic (Core.msg_bytes_count n, sp));
      VBytes (String.make (Int64.to_int n) c)
    | _ -> failwith "internal: bytes_of")
  | VBuiltin "map" -> (
    match args with
    | [] -> VMap empty_map
    | [ VList pairs ] ->
      VMap
        (Array.fold_left
           (fun mv p -> match p with VStruct (_, [ (_, k); (_, v) ]) -> map_put mv k v | _ -> mv)
           empty_map pairs)
    | _ -> failwith "internal: map")
  | VChanFn -> (
    match args with
    | [ VInt n ] when n >= 0L ->
      VChan
        { q = Queue.create (); cap = (if n > Int64.of_int max_int then max_int else Int64.to_int n); closed = false;
          rq = Queue.create (); sq = Queue.create () }
    | _ -> raise (Panic ("channel capacity cannot be negative", sp)))
  | VBuiltin "atomic" -> (match args with [ VInt n ] -> VAtomic (ref n) | _ -> failwith "internal: atomic")
  | VBuiltin "shared" -> (match args with [ v ] -> VShared { sv = v; busy = false } | _ -> failwith "internal: shared")
  | VPanicFn -> (
    match args with [ VStr m ] -> raise (Panic (m, sp)) | _ -> raise (Panic ("panic", sp)))
  | _ -> failwith "internal: not callable"

and call_fn rt d args =
  checkpoint ();
  let sc = scope () in
  List.iter2 (fun p a -> bind sc p.prm_name a) d.fn_params args;
  run_body rt d sc

(* A call whose parameters are bound to these cells: a `mut` parameter's
   cell is the caller's own variable, or one written back to its place. *)
and call_fn_cells rt d cells =
  checkpoint ();
  let sc = scope () in
  List.iter2 (fun p c -> sc.vars <- (p.prm_name, c) :: sc.vars) d.fn_params cells;
  run_body rt d sc

and run_body rt d sc =
  match !keeping with
  | None -> ( try eval_block rt [ sc ] d.fn_body with Return v -> v)
  | saved -> (
    (* a call starts afresh: only a loop's own calls are kept *)
    keeping := None;
    match eval_block rt [ sc ] d.fn_body with
    | v -> keeping := saved; v
    | exception Return v -> keeping := saved; v
    | exception e -> keeping := saved; raise e)

(* A call with `mut` arguments: each place gets what the callee wrote
   however the call ends (a value, a return, a panic or a cancellation).
   A write-back cannot raise: its key or index was checked when the place
   was read before the call, and nothing can change the root during it. *)
and mut_call rt d cells =
  Fun.protect ~finally:(fun () -> List.iter (fun (_, back) -> back ()) cells) (fun () -> call_fn_cells rt d (List.map fst cells))

(* The cell an argument is passed in, and what to do once the call ends.
   `mut x` passes the variable's own cell. `mut p` for a path evaluates
   its indexes once, left to right, reads the place (panicking as reading
   it does) into a fresh cell and writes that cell back to the place; the
   caller's place cannot be seen during the call, so writing it back at
   the end is the same as changing it in place. Any other argument is a
   fresh cell holding its value. *)
and arg_cell rt env (a : expr) =
  match a.edesc with
  | EMut { edesc = EVar n; _ } -> (
    match find_var env n with Some r -> (r, ignore) | None -> failwith "internal: a mut variable")
  | EMut p -> (
    let root, path = place rt env p in
    match (path, !root) with
    | _ :: _, VStruct _ when List.for_all (function `Field _ -> true | `Index _ -> false) path ->
      (* fields of a struct variable: the place's list buffer, if it has
         one, passes as it is and stays in the struct afterwards *)
      let cell = ref (List.fold_left (place_get rt) !root path) in
      ( cell,
        fun () ->
          let v = !cell in
          (match v with VBuf _ -> nested_bufs := true | _ -> ());
          root := place_change rt !root path (fun _ -> v) )
    | `Index (VInt k, sp) :: rest, VBuf b ->
      (* a list variable's buffer is read as it is, not settled, so the
         write-back changes it in place *)
      if k < 0L || k >= Int64.of_int b.len then raise (Panic (Core.msg_list_index k b.len, sp));
      let cell = ref (List.fold_left (place_get rt) b.items.(Int64.to_int k) rest) in
      (cell, fun () -> place_set rt root path (fun _ -> settle cell))
    | _ ->
      let cell = ref (List.fold_left (place_get rt) (settle root) path) in
      (cell, fun () -> place_set rt root path (fun _ -> settle cell)))
  | _ -> (ref (eval rt env a), ignore)

(* A place: its root variable's cell and the steps to it, each index and
   key evaluated once, left to right, as written. *)
and place rt env (p : expr) =
  let rec steps (x : expr) =
    match x.edesc with
    | EVar n -> ( match find_var env n with Some r -> (r, []) | None -> failwith "internal: a place's variable")
    | EField (b, f, _) -> let r, ss = steps b in (r, `Field f :: ss)
    | EIndex (b, i) -> let r, ss = steps b in (r, `Index (eval rt env i, x.espan) :: ss)
    | _ -> failwith "internal: a place"
  in
  let root, rev_steps = steps p in
  (root, List.rev rev_steps)

(* One step down a place, panicking as reading it does. *)
and place_get rt v = function
  | `Field f -> field rt v f
  | `Index (k, sp) -> (
    match (v, k) with
    | VMap mv, k -> (
      match KM.find_opt (key_of k) mv.m with
      | Some (_, x) -> x
      | None -> raise (Panic (Core.msg_key (show ~top:false k), sp)))
    | VList arr, VInt i ->
      if i < 0L || i >= Int64.of_int (Array.length arr) then
        raise (Panic (Core.msg_list_index i (Array.length arr), sp));
      arr.(Int64.to_int i)
    | _ -> failwith "internal: a place's index")

(* Change the value at [path] from [root]'s cell with [g], as
   [place_change] does. A list the variable holds is changed in place at
   the first index (made its own first), so a write into a row of a long
   list does not copy the whole list. *)
and place_set rt root path g =
  match (path, !root) with
  | `Index (VInt k, sp) :: rest, (VList _ | VBuf _) ->
    let b = own root in
    if k < 0L || k >= Int64.of_int b.len then raise (Panic (Core.msg_list_index k b.len, sp));
    let i = Int64.to_int k in
    b.items.(i) <- place_change rt b.items.(i) rest g
  | _ :: _, VStruct _ when !nested_bufs && List.for_all (function `Field _ -> true | `Index _ -> false) path ->
    (* fields of a struct variable that may hold a list buffer: rebuild
       only the fields on the way, so `self.n = ...` leaves a buffer in
       `self.items` to change in place; the old value, if read, is settled *)
    let rec go v = function
      | [] -> g (fun () -> settle_deep v)
      | `Field f :: rest -> (
        match v with
        | VStruct (sn, fs) -> VStruct (sn, List.map (fun (k, y) -> if same_name k f then (k, go y rest) else (k, y)) fs)
        | _ -> failwith "internal: a place's field")
      | `Index _ :: _ -> failwith "internal: a field path"
    in
    root := go !root path
  | _ -> root := place_change rt (settle root) path g

(* [v] with the value at [path] replaced by [g] of it; [g] gets the old
   value to read on demand, since a map entry being set need not exist.
   Value semantics: every container on the way is rebuilt. *)
and place_change rt v path g =
  match path with
  | [] -> g (fun () -> v)
  | (`Field f as s) :: rest -> (
    match v with
    | VStruct (sn, fs) -> VStruct (sn, List.map (fun (k, y) -> if same_name k f then (k, place_change rt (place_get rt v s) rest g) else (k, y)) fs)
    | _ -> failwith "internal: a place's field")
  | (`Index (k, sp) as s) :: rest -> (
    match (v, k) with
    | VMap mv, k -> VMap (map_put mv k (if rest = [] then g (fun () -> place_get rt v s) else place_change rt (place_get rt v s) rest g))
    | VList arr, VInt i ->
      if i < 0L || i >= Int64.of_int (Array.length arr) then
        raise (Panic (Core.msg_list_index i (Array.length arr), sp));
      let arr' = Array.copy arr in
      arr'.(Int64.to_int i) <- place_change rt arr.(Int64.to_int i) rest g;
      VList arr'
    | VBytes x, VInt i when rest = [] ->
      (* a byte: `s.data[i] = v` *)
      let b = { bb = Bytes.of_string x; bl = String.length x } in
      if i < 0L || i >= Int64.of_int b.bl then raise (Panic (Core.msg_bytes_index i b.bl, sp));
      bytes_change b "set" [ k; g (fun () -> vint (Char.code x.[Int64.to_int i])) ] sp;
      settle_bbuf b
    | _ -> failwith "internal: a place's index")

(* Pure: no task, select or channel anywhere it can reach, no C function,
   no interface bounds; together with plain argument types at the call,
   its result depends on its arguments alone. Recursion counts as pure
   while being decided. *)
and pure_fn rt (d : fn_decl) =
  match Hashtbl.find_opt rt.pure d.fn_name with
  | Some b -> b
  | None ->
    Hashtbl.replace rt.pure d.fn_name true;
    let b =
      d.fn_foreign = None && d.fn_bounds = []
      &&
      let names, racy = body_refs d in
      (not racy)
      && List.for_all
           (fun n ->
             if String.starts_with ~prefix:"::" n then
               Hashtbl.fold (fun k d' ok -> ok && ((not (String.ends_with ~suffix:n k)) || pure_fn rt d')) rt.fns true
             else match Hashtbl.find_opt rt.fns n with Some d' -> pure_fn rt d' | None -> true)
           names
    in
    Hashtbl.replace rt.pure d.fn_name b;
    b

and eval_block rt env b =
  (* only a `let` directly in the block binds into its own scope; a block
     without one shares the enclosing scope, and lookups stay short *)
  let env = if List.exists (fun s -> match s.sdesc with SLet _ | SLetPat _ -> true | _ -> false) b.stmts then scope () :: env else env in
  run_stmts rt env b.stmts b.tail

(* A `defer` runs the rest of its block, then its own body however that rest
   ends: a value, return, break, continue, a panic or a cancellation. The body
   sees the names in scope at the defer (later `let`s do not shadow them) and
   their values when it runs. A panic in the body replaces whatever was
   leaving the block. *)
and run_stmts rt env ss tail =
  match ss with
  | [] -> ( match tail with Some e -> covered e.espan; eval rt env e | None -> VUnit)
  | { sdesc = SDefer d; _ } :: rest -> (
    (* the scopes as they are now: later lets are not seen, but the values
       of the names already there are, as they are when it runs *)
    let at_defer = List.map (fun s -> { vars = s.vars }) env in
    let run_defer () = ignore (eval_block rt at_defer d) in
    match run_stmts rt env rest tail with
    | v -> run_defer (); v
    | exception (Cancelled as e) -> !current.unwinding <- true; run_defer (); raise e
    | exception e -> run_defer (); raise e)
  | s :: rest -> covered s.sspan; exec rt env s; run_stmts rt env rest tail

and exec rt env s =
  match s.sdesc with
  | SLet (_, n, _, _, e) ->
    let v = eval rt env e in
    bind (List.hd env) n v
  | SAssign (lhs, rhs) -> assign rt env lhs (eval rt env rhs)
  | SExpr e -> ignore (eval rt env e)
  | SReturn eo -> raise (Return (match eo with Some e -> eval rt env e | None -> VUnit))
  | SWhile (c, b) -> (
    in_loop @@ fun () ->
    try
      while checkpoint (); as_bool (eval rt env c) do
        try ignore (eval_block rt env b) with Continue_ -> ()
      done
    with Break_ -> ())
  | SFor (n, _, { edesc = EBin (Range, lo, hi); _ }, b) -> (
    let lo = match eval rt env lo with VInt x -> x | _ -> failwith "internal: range" in
    let hi = match eval rt env hi with VInt x -> x | _ -> failwith "internal: range" in
    let i = ref lo in
    in_loop @@ fun () ->
    try
      while checkpoint (); !i < hi do
        let sc = scope_of n (VInt !i) in
        i := Int64.add !i 1L;
        try ignore (eval_block rt (sc :: env) b) with Continue_ -> ()
      done
    with Break_ -> ())
  | SFor (n, _, e, b) -> (
    match eval rt env e with
    | VList arr -> (
      in_loop @@ fun () ->
      try
        Array.iter
          (fun v ->
            checkpoint ();
            let sc = scope_of n v in
            try ignore (eval_block rt (sc :: env) b) with Continue_ -> ())
          arr
      with Break_ -> ())
    | _ -> failwith "internal: for")
  | SBreak -> raise Break_
  | SContinue -> raise Continue_
  | SDefer _ -> failwith "internal: defer outside a block"

(* Value semantics: assigning into a field or element rebuilds the container.
   The place's indexes and keys are evaluated once, left to right. *)
and assign rt env lhs v =
  match lhs.edesc with
  | EVar n -> ( match find_var env n with Some r -> r := v | None -> failwith "internal: assign")
  | EIndex ({ edesc = EVar n; _ }, i) when (match find_var env n with Some { contents = VBytes _ | VBBuf _ } -> true | _ -> false) ->
    (* in place, in bytes this variable owns *)
    let k = eval rt env i in
    bytes_change (own_bytes (Option.get (find_var env n))) "set" [ k; v ] lhs.espan
  | EIndex ({ edesc = EVar n; _ }, i) when (match find_var env n with Some { contents = VList _ | VBuf _ } -> true | _ -> false) -> (
    (* in place, in a list this variable owns *)
    match eval rt env i with
    | VInt k ->
      let b = own (Option.get (find_var env n)) in
      if k < 0L || k >= Int64.of_int b.len then
        raise (Panic (Core.msg_list_index k b.len, lhs.espan));
      b.items.(Int64.to_int k) <- v
    | _ -> failwith "internal: assign index")
  | _ ->
    let root, path = place rt env lhs in
    place_set rt root path (fun _ -> v)

(* The built-in methods written in Limen (std/methods.lmn), done directly:
   pushing onto a list copies it here, so the Limen loops would be quadratic.
   Same results as the Limen source, which the native backend compiles. *)
and limen_method rt n args sp =
  let call f xs = apply rt f xs sp in
  let lt a b = as_bool (binop Lt a b sp) in
  let tup a b = VStruct (Ast.tuple_name 2, [ ("0", a); ("1", b) ]) in
  let lst l = VList (Array.of_list l) in
  let pick better a key =
    if Array.length a = 0 then none
    else begin
      let best = ref a.(0) and bk = ref (key a.(0)) in
      for i = 1 to Array.length a - 1 do
        let k = key a.(i) in
        if better k !bk then (best := a.(i); bk := k)
      done;
      some !best
    end
  in
  (* entries grouped by key in order of first appearance *)
  let grouped a key init add fin =
    let tbl = Hashtbl.create 16 and order = ref [] in
    Array.iter
      (fun x ->
        let k = key x in
        let kk = key_of k in
        match Hashtbl.find_opt tbl kk with
        | Some (k, acc) -> Hashtbl.replace tbl kk (k, add acc x)
        | None -> Hashtbl.replace tbl kk (k, init x); order := kk :: !order)
      a;
    VMap (List.fold_left (fun mv kk -> let k, acc = Hashtbl.find tbl kk in map_put mv k (fin acc)) empty_map (List.rev !order))
  in
  let distinct a key =
    let seen = Hashtbl.create 16 in
    lst (List.filter (fun x -> let k = key_of (key x) in if Hashtbl.mem seen k then false else (Hashtbl.replace seen k (); true)) (Array.to_list a))
  in
  let sized a k f = if k < 1L then VList [||] else f (Int64.to_int (Int64.min k (Int64.of_int max_int))) in
  match (n, args) with
  | "List::any", [ VList a; f ] -> VBool (Array.exists (fun x -> as_bool (call f [ x ])) a)
  | "List::all", [ VList a; f ] -> VBool (Array.for_all (fun x -> as_bool (call f [ x ])) a)
  | "List::count", [ VList a; f ] -> vint (Array.fold_left (fun n x -> if as_bool (call f [ x ]) then n + 1 else n) 0 a)
  | "List::find", [ VList a; f ] -> ( match Array.find_opt (fun x -> as_bool (call f [ x ])) a with Some x -> some x | None -> none)
  | "List::sum_by", [ VList a; f ] ->
    VInt (Array.fold_left (fun s x -> match call f [ x ] with VInt n -> Int64.add s n | _ -> s) 0L a)
  | "List::min", [ VList a ] -> pick lt a Fun.id
  | "List::max", [ VList a ] -> pick (fun x y -> lt y x) a Fun.id
  | "List::min_by", [ VList a; f ] -> pick lt a (fun x -> call f [ x ])
  | "List::max_by", [ VList a; f ] -> pick (fun x y -> lt y x) a (fun x -> call f [ x ])
  | "List::flat_map", [ VList a; f ] ->
    VList (Array.concat (List.map (fun x -> match call f [ x ] with VList b -> b | _ -> [||]) (Array.to_list a)))
  | "List::take_while", [ VList a; f ] ->
    let i = ref 0 in
    while !i < Array.length a && as_bool (call f [ a.(!i) ]) do incr i done;
    VList (Array.sub a 0 !i)
  | "List::skip_while", [ VList a; f ] ->
    let i = ref 0 in
    while !i < Array.length a && as_bool (call f [ a.(!i) ]) do incr i done;
    VList (Array.sub a !i (Array.length a - !i))
  | "List::with_index", [ VList a ] -> VList (Array.mapi (fun i x -> tup (vint i) x) a)
  | "List::zip", [ VList a; VList b ] -> VList (Array.init (min (Array.length a) (Array.length b)) (fun i -> tup a.(i) b.(i)))
  | "List::distinct", [ VList a ] -> distinct a Fun.id
  | "List::distinct_by", [ VList a; f ] -> distinct a (fun x -> call f [ x ])
  | "List::sort_by", [ VList a; f ] ->
    let keyed = Array.map (fun x -> (call f [ x ], x)) a in
    VList (Array.map snd (checked_sort (fun (k1, _) (k2, _) -> compare_v k1 k2) keyed))
  | "List::partition", [ VList a; f ] ->
    let yes, no = List.partition (fun x -> as_bool (call f [ x ])) (Array.to_list a) in
    tup (lst yes) (lst no)
  | "List::chunks", [ VList a; VInt k ] ->
    sized a k (fun k ->
        let len = Array.length a in
        VList (Array.init ((len + k - 1) / k) (fun i -> VList (Array.sub a (i * k) (min k (len - (i * k)))))))
  | "List::windows", [ VList a; VInt k ] ->
    sized a k (fun k -> VList (Array.init (max 0 (Array.length a - k + 1)) (fun i -> VList (Array.sub a i k))))
  | "List::chunk_by", [ VList a; f ] ->
    let runs = ref [] and cur = ref [] and ck = ref VUnit in
    Array.iteri
      (fun i x ->
        let k = call f [ x ] in
        if i > 0 && not (as_bool (binop Eq k !ck sp)) then (runs := lst (List.rev !cur) :: !runs; cur := []);
        cur := x :: !cur;
        ck := k)
      a;
    if !cur <> [] then runs := lst (List.rev !cur) :: !runs;
    lst (List.rev !runs)
  | "List::group_by", [ VList a; f ] -> grouped a (fun x -> call f [ x ]) (fun x -> [ x ]) (fun l x -> x :: l) (fun l -> lst (List.rev l))
  | "List::count_by", [ VList a; f ] -> grouped a (fun x -> call f [ x ]) (fun _ -> 1) (fun n _ -> n + 1) vint
  | "List::tally", [ VList a ] -> grouped a Fun.id (fun _ -> 1) (fun n _ -> n + 1) vint
  | "Map::map_values", [ VMap mv; f ] ->
    VMap (List.fold_left (fun m (k, v) -> map_put m k (call f [ v ])) empty_map (map_entries mv))
  | "Map::filter", [ VMap mv; f ] ->
    VMap (List.fold_left (fun m (k, v) -> if as_bool (call f [ k; v ]) then map_put m k v else m) empty_map (map_entries mv))
  | "Map::merge", [ VMap mv; VMap other ] -> VMap (List.fold_left (fun m (k, v) -> map_put m k v) mv (map_entries other))
  | _ -> call_fn rt (Hashtbl.find rt.fns n) args

(* Shared: one task at a time holds the value (a task's update can step
   aside at a checkpoint while it holds it); the others wait, as natively,
   not cancellably: the holder never waits, so it lets go soon. The
   function of an update must not wait (wait_until), and must not use a
   Shared at all, as natively. A panic or a cancellation in it leaves the
   value as it was. *)
and shared_call rt sh name args sp =
  let t = !current in
  if t.updating <> None then raise (Panic ("update must not wait: its function uses a Shared value", sp));
  wait_until ~cancellable:false (fun () -> not sh.busy);
  match (name, args) with
  | "get", [] -> sh.sv
  | "set", [ v ] -> sh.sv <- v; VUnit
  | "update", [ f ] ->
    sh.busy <- true;
    t.updating <- Some sp;
    let v =
      Fun.protect
        ~finally:(fun () -> t.updating <- None; sh.busy <- false)
        (fun () -> apply rt f [ sh.sv ] sp)
    in
    sh.sv <- v;
    v
  | _ -> failwith "internal: shared"

and call_method rt v name args sp =
  let call f xs = apply rt f xs sp in
  let user_method = match v with VStruct (n, _) | VEnum (n, _, _) -> Hashtbl.find_opt rt.fns (n ^ "::" ^ name) | _ -> None in
  match user_method with
  | Some d -> call_fn rt d (v :: args)
  | None ->
  match (v, name, args) with
  | VStr _, "message", [] -> call_fn rt (Hashtbl.find rt.fns "$Str::message") [ v ]
  | VEnum ("IoError", _, _), "message", [] -> call_fn rt (Hashtbl.find rt.fns "$IoError::message") [ v ]
  | _, "cause", [] -> none (* `cause` is optional in `Error` *)
  | VMap mv, "len", [] -> vint (KM.cardinal mv.m)
  | VMap mv, "is_empty", [] -> VBool (KM.is_empty mv.m)
  | VMap mv, "get", [ k ] -> ( match KM.find_opt (key_of k) mv.m with Some (_, v) -> some v | None -> none)
  | VMap mv, "contains", [ k ] -> VBool (KM.mem (key_of k) mv.m)
  | VMap mv, "keys", [] -> VList (Array.of_list (List.map fst (map_entries mv)))
  | VMap mv, "values", [] -> VList (Array.of_list (List.map snd (map_entries mv)))
  | VMap mv, "entries", [] ->
    VList (Array.of_list (List.map (fun (k, v) -> VStruct (Ast.tuple_name 2, [ ("0", k); ("1", v) ])) (map_entries mv)))
  | VStr s, "len", [] -> vint (String.length s)
  | VStr s, "is_empty", [] -> VBool (s = "")
  | VStr s, "lines", [] -> VList (Array.map (fun l -> VStr l) (Core.lines s))
  | VStr s, "split", [ VStr sep ] -> VList (Array.map (fun p -> VStr p) (Core.split s sep))
  | VStr s, "trim", [] -> VStr (Core.trim s)
  | VStr s, "contains", [ VStr t ] -> VBool (find_sub s t 0 <> None)
  | VStr s, "starts_with", [ VStr t ] -> VBool (String.starts_with ~prefix:t s)
  | VStr s, "ends_with", [ VStr t ] -> VBool (String.ends_with ~suffix:t s)
  | VStr s, "to_upper", [] -> VStr (String.uppercase_ascii s)
  | VStr s, "to_lower", [] -> VStr (String.lowercase_ascii s)
  | VStr s, "replace", [ VStr a; VStr b ] -> VStr (replace_all s a b)
  | VStr s, "parse_int", [] -> ( match Core.parse_int s with Some n -> some (VInt n) | None -> none)
  | VStr s, "parse_float", [] -> ( match parse_float s with Some x -> some (VFloat x) | None -> none)
  | VStr s, "slice", [ VInt lo; VInt hi ] ->
    let n = String.length s in
    let lo = clamp lo n in
    let hi = max lo (clamp hi n) in
    VStr (String.sub s lo (hi - lo))
  | VStr s, "index_of", [ VStr t ] -> ( match find_sub s t 0 with Some i -> some (vint i) | None -> none)
  | VStr s, "last_index_of", [ VStr t ] -> ( match find_last_sub s t with Some i -> some (vint i) | None -> none)
  | VStr s, "chars", [] -> VList (Array.map (fun c -> VStr c) (Core.chars s))
  | VStr s, "to_bytes", [] -> VBytes s
  | VBytes b, "len", [] -> vint (String.length b)
  | VBytes b, "is_empty", [] -> VBool (b = "")
  | VBytes b, "get", [ VInt i ] -> if i >= 0L && i < Int64.of_int (String.length b) then some (vint (Char.code b.[Int64.to_int i])) else none
  | VBytes b, "slice", [ VInt lo; VInt hi ] ->
    let n = String.length b in
    let lo = clamp lo n in
    let hi = max lo (clamp hi n) in
    VBytes (String.sub b lo (hi - lo))
  | VBytes b, "to_list", [] -> VList (Array.init (String.length b) (fun i -> vint (Char.code b.[i])))
  | VBytes b, "to_str", [] -> VStr b
  | VBytes b, name, args when bytes_read b (String.length b) name args sp <> None -> Option.get (bytes_read b (String.length b) name args sp)
  | VStr s, "bytes", [] -> VList (Array.init (String.length s) (fun i -> vint (Char.code s.[i])))
  | VInt n, "to_char", [] -> VStr (Core.of_code n)
  | VInt a, "min", [ VInt b ] -> VInt (min a b)
  | VInt a, "max", [ VInt b ] -> VInt (max a b)
  | VInt n, "to_str", [] -> VStr (Int64.to_string n)
  | VInt n, "to_float", [] -> VFloat (Int64.to_float n)
  | (VInt n | VUInt (_, n) | VSInt (_, n)), ("to_uint8" | "to_uint16" | "to_uint32" | "to_uint64"), [] ->
    let b = match name with "to_uint8" -> 8 | "to_uint16" -> 16 | "to_uint32" -> 32 | _ -> 64 in
    VUInt (b, wrap b n)
  | (VInt n | VUInt (_, n) | VSInt (_, n)), ("to_int8" | "to_int16" | "to_int32"), [] ->
    let b = match name with "to_int8" -> 8 | "to_int16" -> 16 | _ -> 32 in
    VSInt (b, sext b n)
  | (VUInt (_, n) | VSInt (_, n)), "to_int", [] -> VInt n
  | VUInt (_, n), "to_str", [] -> VStr (Printf.sprintf "%Lu" n)
  | VSInt (_, n), "to_str", [] -> VStr (Int64.to_string n)
  | VUInt (_, n), "to_float", [] -> VFloat (Core.u2f n)
  | VSInt (_, n), "to_float", [] -> VFloat (Int64.to_float n)
  | VUInt (b, x), "min", [ VUInt (_, y) ] -> VUInt (b, if Int64.unsigned_compare x y <= 0 then x else y)
  | VUInt (b, x), "max", [ VUInt (_, y) ] -> VUInt (b, if Int64.unsigned_compare x y >= 0 then x else y)
  | VSInt (b, x), "min", [ VSInt (_, y) ] -> VSInt (b, min x y)
  | VSInt (b, x), "max", [ VSInt (_, y) ] -> VSInt (b, max x y)
  | VSInt (b, n), "abs", [] -> VSInt (b, sext b (if n < 0L then Int64.neg n else n))
  | (VUInt (b, x) | VSInt (b, x)), ("rotate_left" | "rotate_right"), [ VInt k ] ->
    let k = Int64.to_int (Int64.rem k (Int64.of_int b)) in
    let k = if k < 0 then k + b else k in
    let k = if name = "rotate_right" then (b - k) mod b else k in
    let x = wrap b x in
    let r = if k = 0 then x else wrap b (Int64.logor (Int64.shift_left x k) (Int64.shift_right_logical x (b - k))) in
    (match v with VSInt _ -> VSInt (b, sext b r) | _ -> VUInt (b, r))
  | VInt n, "abs", [] -> VInt (if n < 0L then Int64.neg n else n)
  | VInt _, "shift_right_unsigned", [ VInt k ] when k < 0L -> raise (Panic ("negative shift count", sp))
  | VInt n, "shift_right_unsigned", [ VInt k ] -> VInt (if k >= 64L then 0L else Int64.shift_right_logical n (Int64.to_int k))
  | VFloat x, "to_str", [] -> VStr (fmt_float x)
  | VFloat x, "to_int", [] -> VInt (float_to_int x)
  | VFloat x, "abs", [] -> VFloat (Float.abs x)
  | VFloat x, "sqrt", [] -> VFloat (Float.sqrt x)
  | VFloat x, "to_fixed", [ VInt d ] -> VStr (Core.to_fixed x d)
  | VBool b, "to_str", [] -> VStr (string_of_bool b)
  | VList a, "len", [] -> vint (Array.length a)
  | VList a, "to_list", [] -> VList a
  | VList a, "is_empty", [] -> VBool (Array.length a = 0)
  | VList a, "get", [ VInt i ] -> if i >= 0L && i < Int64.of_int (Array.length a) then some a.(Int64.to_int i) else none
  | VList a, "first", [] -> if Array.length a > 0 then some a.(0) else none
  | VList a, "last", [] -> if Array.length a > 0 then some a.(Array.length a - 1) else none
  | VList a, "contains", [ x ] -> VBool (Array.exists (equal x) a)
  | VList a, "reverse", [] ->
    let n = Array.length a in
    VList (Array.init n (fun i -> a.(n - 1 - i)))
  | VList a, "sort", [] -> VList (checked_sort compare_v a)
  | VList a, "take", [ VInt k ] -> VList (Array.sub a 0 (clamp k (Array.length a)))
  | VList a, "skip", [ VInt k ] ->
    let k = clamp k (Array.length a) in
    VList (Array.sub a k (Array.length a - k))
  | VList a, "filter", [ f ] -> VList (Array.of_list (List.filter (fun x -> as_bool (call f [ x ])) (Array.to_list a)))
  | VList a, "map", [ f ] -> VList (Array.map (fun x -> call f [ x ]) a)
  | VList a, "fold", [ init; f ] -> Array.fold_left (fun acc x -> call f [ acc; x ]) init a
  | VList a, "join", [ VStr sep ] -> VStr (String.concat sep (List.map (fun x -> show x) (Array.to_list a)))
  | VList a, "sum", [] -> VInt (Array.fold_left (fun acc x -> match x with VInt n -> Int64.add acc n | _ -> acc) 0L a)
  | VEnum ("Option", vn, _), "is_some", [] -> VBool (vn = "Some")
  | VEnum ("Option", vn, _), "is_none", [] -> VBool (vn = "None")
  | VEnum ("Option", "Some", [ x ]), "map", [ f ] -> some (call f [ x ])
  | VEnum ("Option", _, _), "map", [ _ ] -> none
  | VEnum ("Result", vn, _), "is_ok", [] -> VBool (vn = "Ok")
  | VEnum ("Result", vn, _), "is_err", [] -> VBool (vn = "Err")
  | VEnum ("Result", "Err", [ e ]), "map_error", [ f ] -> VEnum ("Result", "Err", [ call f [ e ] ])
  | (VEnum ("Result", _, _) as r), "map_error", [ _ ] -> r
  | VGroup g, (("go" | "#go") as go), [ c ] ->
    (* an ordered group holds the task's output in a sink of its own *)
    let sink =
      if g.ordered && not g.gcancelled then begin
        let k = { sgroup = g; held = Buffer.create 0; sdone = false } in
        Queue.push k g.waiting;
        Some k
      end
      else g.gparent
    in
    let t = { cancelled = g.gcancelled; scopes = []; sink; unwinding = false; updating = None } in
    let res = ref (if g.gcancelled then Some Stopped else None) in
    g.tasks <- (t, res) :: g.tasks;
    g.kept <- (go = "go") :: g.kept;
    (* a task cancelled before it started never runs *)
    if not g.gcancelled then
      spawn_fiber t (fun () ->
          res :=
            Some
              (if t.cancelled then Stopped
               else try Done (apply rt c [] sp) with Panic (m, s) -> Failed (m, s) | Cancelled -> Stopped);
          (* finished: its output goes out once the tasks before it have *)
          match sink with
          | Some k when k.sgroup == g ->
            k.sdone <- true;
            advance rt.out g
          | _ ->
            (* nothing will read it again (no result, no panic, no held
               output): drop it now, so a group that runs for ever stays
               small, as natively *)
            if go = "#go" && (match !res with Some (Failed _) -> false | _ -> true) then begin
              let rec drop ts ks =
                match (ts, ks) with
                | ((_, r) :: ts', _ :: ks') when r == res -> (ts', ks')
                | (x :: ts', k :: ks') -> let ts'', ks'' = drop ts' ks' in (x :: ts'', k :: ks'')
                | _ -> (ts, ks)
              in
              let ts, ks = drop g.tasks g.kept in
              g.tasks <- ts;
              g.kept <- ks
            end);
    VUnit
  | VAtomic a, "get", [] -> VInt !a
  | VAtomic a, "set", [ VInt n ] -> a := n; VUnit
  | VAtomic a, "add", [ VInt n ] -> a := Int64.add !a n; VInt !a
  | VAtomic a, "swap", [ VInt n ] -> let old = !a in a := n; VInt old
  | VAtomic a, "compare_and_set", [ VInt old; VInt n ] -> if !a = old then (a := n; VBool true) else VBool false
  | VShared sh, ("get" | "set" | "update"), _ -> shared_call rt sh name args sp
  | VChan ch, "send", [ v ] -> chan_send ch v sp; VUnit
  | VChan ch, "recv", [] -> ( match chan_recv ch with Some v -> some v | None -> none)
  | VChan ch, "close", [] ->
    if ch.closed then raise (Panic ("close of a closed channel", sp));
    chan_close ch;
    VUnit
  | VCap CRand, "int", [ VInt lo; VInt hi ] ->
    if hi <= lo then raise (Panic (sprintf "rand.int: empty range %Ld..%Ld" lo hi, sp));
    VInt (rand_int lo hi sp)
  | VCap c, _, _ -> cap_call rt c name args sp
  | _ -> raise (Panic (sprintf "internal: no method `%s` on %s" name (show ~top:false v), sp))

and sock_result : 'a. ('a, Caps.ioerr) result -> ('a -> value) -> value = fun r f -> io_result f r

and cap_call rt c name args sp =
  match (c, name, args) with
  | CRevoker r, "revoke", [] ->
    if not r.off then begin
      r.off <- true;
      List.iter (fun (r', sk) -> if under r' r then Sock.close sk) !revocable_socks;
      revocable_socks := List.filter (fun (_, sk) -> not sk.shut) !revocable_socks
    end;
    VUnit
  | CRevoker r, "is_revoked", [] -> VBool (revoked r)
  | _, "revocable", [] ->
    let r = { off = false; parent = (match c with CRevocable (p, _) -> Some p | _ -> None) } in
    VStruct (Ast.tuple_name 2, [ ("0", VCap (CRevocable (r, c))); ("1", VCap (CRevoker r)) ])
  | CRevocable (r, inner), _, _ -> revocable_call rt r inner name args sp
  | CStdout, "print", [ VStr s ] -> put rt.out !current.sink (s ^ "\n"); VUnit
  | CStdout, "write", [ VStr s ] -> put rt.out !current.sink s; VUnit
  (* stderr is written at once, past the order groups keep for stdout *)
  | CStderr, "print", [ VStr s ] -> rt.err (s ^ "\n"); VUnit
  | CStderr, "write", [ VStr s ] -> rt.err s; VUnit
  | CClock, "now_ms", [] -> VInt (clock_now_ms ())
  | CClock, "sleep", [ VInt ms ] -> sleep_ms ms; VUnit
  | CRand, "float", [] -> VFloat (Core.rand_unit (rand_u64 sp))
  | CRand, "bytes", [ VInt n ] -> VBytes (rand_bytes (Int64.to_int n) sp)
  | CStdin, "read_line", [] -> (
    unhold rt.out !current.sink;
    match Stdin.read_line () with Some l -> some (VStr l) | None -> none)
  | CStdin, "read_all", [] ->
    unhold rt.out !current.sink;
    VStr (Stdin.read_all ())
  | CEnv names, "get", [ VStr n ] ->
    if List.mem "*" names || List.mem n names then match Sys.getenv_opt n with Some v -> some (VStr v) | None -> none
    else none
  | CRoot, "args", [] -> VList (Array.of_list (List.map (fun a -> VStr a) rt.grants.args))
  | CFs fs, "append", [ VStr p; VStr data ] -> io_result (fun () -> VUnit) (Caps.append fs p data)
  | CFs fs, "list", [ VStr p ] -> io_result (fun l -> VList (Array.of_list (List.map (fun s -> VStr s) l))) (Caps.list fs p)
  | CFs fs, "remove", [ VStr p ] -> io_result (fun () -> VUnit) (Caps.remove fs p)
  | CFs fs, "make_dir", [ VStr p ] -> io_result (fun () -> VUnit) (Caps.make_dir fs p)
  | CFs fs, "is_dir", [ VStr p ] -> VBool (Caps.is_dir fs p)
  | CFs fs, "rename", [ VStr a; VStr b ] -> io_result (fun () -> VUnit) (Caps.rename fs a b)
  | CFs fs, "copy", [ VStr a; VStr b ] -> io_result (fun () -> VUnit) (Caps.copy fs a b)
  | CFs fs, "touch", [ VStr p ] -> io_result (fun () -> VUnit) (Caps.touch fs p)
  | CFs fs, "set_executable", [ VStr p; VBool on ] -> io_result (fun () -> VUnit) (Caps.set_executable fs p on)
  | CFs fs, "read_link", [ VStr p ] -> io_result (fun s -> VStr s) (Caps.read_link fs p)
  | CFs fs, "info", [ VStr p ] ->
    io_result
      (fun (size, ms, is_file, is_dir) ->
        VStruct ("FileInfo", [ ("size", vint size); ("modified_ms", vint ms); ("is_file", VBool is_file); ("is_dir", VBool is_dir) ]))
      (Caps.info fs p)
  | CNet n, "only", [ VStr h ] -> VCap (CNet { n with hosts = Caps.attenuate n.hosts h })
  | CNet n, "trusting", [ VStr pem ] -> io_result (fun t -> VCap (CNet { n with client = Some t })) (Result.map_error (fun m -> Caps.Failed m) (Tls.trust n.client pem))
  | CNet n, "presenting", [ VStr cert; VStr key ] ->
    io_result (fun t -> VCap (CNet { n with client = Some t })) (Result.map_error (fun m -> Caps.Failed m) (Tls.present n.client cert key))
  | CNet n, "offering", [ VList names ] ->
    let wire = Tls.alpn_wire (Array.to_list (Array.map (function VStr s -> s | _ -> failwith "internal: protocol") names)) in
    io_result (fun t -> VCap (CNet { n with client = Some t })) (Result.map_error (fun m -> Caps.Failed m) (Result.bind wire (Tls.offer n.client)))
  | CNet n, "get", [ VStr url ] ->
    io_result
      (fun (status, hs, body) ->
        let headers = List.fold_left (fun m (k, v) -> map_put m (VStr k) (VStr v)) empty_map hs in
        VStruct ("HttpResponse", [ ("status", vint status); ("headers", VMap headers); ("body", VStr body) ]))
      (Sock.http_get n url)
  | CFs fs, "under", [ VStr p ] -> VCap (CFs (Caps.under fs p))
  | CFs fs, "read_only", [] -> VCap (CFs { fs with ro = true })
  | CFs fs, "read", [ VStr p ] -> io_result (fun s -> VStr s) (Caps.read fs p)
  | CFs fs, "read_at", [ VStr p; VInt off; VInt n ] -> io_result (fun s -> VBytes s) (Caps.read_at fs p off n)
  | CFs fs, "write", [ VStr p; VStr data ] -> io_result (fun () -> VUnit) (Caps.write fs p data)
  | CFs fs, "exists", [ VStr p ] -> VBool (Caps.exists fs p)
  | CFs fs, "full_path", [ VStr p ] -> io_result (fun s -> VStr s) (Caps.full_path fs p)
  | CFs fs, "is_read_only", [] -> VBool fs.ro
  | CNet n, "connect", [ VStr addr ] -> sock_result (Sock.connect n addr) (fun fd -> VCap (CConn fd))
  | CNet n, "connect_tls", [ VStr addr ] -> sock_result (Sock.connect_tls n addr) (fun fd -> VCap (CConn fd))
  | CListen (allowed, alpn), "on_tls", [ VStr addr; VStr cert; VStr key ] ->
    sock_result (Sock.listen_tls allowed alpn addr cert key) (fun (fd, port) -> VCap (CListener (fd, port)))
  | CListen (allowed, _), "offering", [ VList names ] ->
    io_result (fun w -> VCap (CListen (allowed, w)))
      (Result.map_error (fun m -> Caps.Failed m) (Tls.alpn_wire (Array.to_list (Array.map (function VStr s -> s | _ -> failwith "internal: protocol") names))))
  | CListen (allowed, _), "on", [ VStr addr ] -> sock_result (Sock.listen allowed addr) (fun (fd, port) -> VCap (CListener (fd, port)))
  | CListener (fd, _), "accept", [] -> sock_result (Sock.accept fd) (fun c -> VCap (CConn c))
  | CListener (_, port), "port", [] -> vint port
  | (CListener (fd, _) | CConn fd), "close", [] -> Sock.close fd; VUnit
  | CConn fd, "read", [] -> sock_result (Sock.read fd) (fun s -> VStr s)
  | CConn fd, "write", [ VStr s ] -> sock_result (Sock.write fd s) (fun () -> VUnit)
  | CConn fd, "protocol", [] -> VStr (match fd.tls with Tls.Session s when not fd.shut -> Tls.protocol s | _ -> "")
  | CConn fd, "start_tls", [ VStr host ] -> sock_result (Sock.start_tls fd host) (fun () -> VUnit)
  | CConn fd, "read_within", [ _; VInt ms ] ->
    let ms = max ms 0L in
    sock_result (Sock.read ~within:(timer_after ms, ms) fd) (fun s -> VStr s)
  | CConn fd, "write_within", [ _; VInt ms; VStr s ] ->
    let ms = max ms 0L in
    sock_result (Sock.write ~within:(timer_after ms, ms) fd s) (fun () -> VUnit)
  | CForeign allowed, "only", [ VStr l ] -> VCap (CForeign (Foreign.only allowed l))
  | CForeign allowed, "allows", [ VStr l ] -> VBool (Foreign.permits allowed l)
  | CForeign allowed, "copy", [ VStruct (_, [ (_, VInt p) ]); VInt n ] -> Foreign.copy allowed p n sp
  | CExec allowed, "only", [ VStr p ] -> VCap (CExec (Proc.only allowed p))
  | CExec allowed, "only_args", [ VStr p; VList qs ] ->
    VCap (CExec (Proc.only_args allowed p (Array.to_list (Array.map (function VStr q -> q | _ -> failwith "internal: exec prefix") qs))))
  | CExec allowed, "run", [ VStr p; VList args ] ->
    let args = Array.to_list (Array.map (function VStr a -> a | _ -> failwith "internal: exec argument") args) in
    io_result
      (fun (code, o, e) -> VStruct ("ProcessOutput", [ ("code", vint code); ("stdout", VStr o); ("stderr", VStr e) ]))
      (Proc.run ~env_grant:rt.grants.env allowed p args)
  | _ -> failwith ("internal: capability method " ^ name)

(* A method of a revocable capability: what it gives once revoked, the same
   as the native runtime; before, the inner capability's, with what it
   narrows to or opens kept under the switch. *)
and revocable_call rt r inner name args sp =
  let kind = cap_name inner in
  let denied () = io_result (fun () -> VUnit) (Error (Caps.Denied (String.lowercase_ascii kind ^ ": revoked"))) in
  (* a Listener or Conn was closed when its switch went off: it answers as closed *)
  if revoked r && kind <> "Listener" && kind <> "Conn" then
    match (kind, name) with
    | "Fs", ("exists" | "is_dir") | "Foreign", "allows" -> VBool false
    | "Fs", "is_read_only" -> VBool true
    | "Env", "get" -> none
    | "Foreign", "copy" -> raise (Panic ("foreign: revoked", sp))
    | _, ("only" | "only_args" | "under" | "read_only") -> VCap (CRevocable (r, inner))
    | _ -> denied ()
  else
    let keep sk = revocable_socks := (r, sk) :: List.filter (fun (_, s) -> not s.shut) !revocable_socks in
    match cap_call rt inner name args sp with
    | VCap c -> VCap (CRevocable (r, c))
    | VEnum ("Result", "Ok", [ VCap c ]) ->
      (match c with CListener (sk, _) | CConn sk -> keep sk | _ -> ());
      VEnum ("Result", "Ok", [ VCap (CRevocable (r, c)) ])
    | v -> v

(* The status a process exits with when `main` returns [n]: the low 8 bits,
   as the operating system keeps them (the native backend gets the same from
   returning n from C's main). *)
let exit_code n = Int64.to_int (Int64.logand n 255L)

(* Run `main`. Returns its value, or the panic message and location. *)
(* Restrict this process to [grants] (limen_sandbox.h). Ok true when the
   operating system enforces it, Ok false when it has no sandbox here. *)
let sandbox (g : grants) : (bool, string) result =
  let root, ro = match g.fs with Some (r, ro) -> (r, ro) | None -> ("", false) in
  match Foreign.sandbox_enter root ro (g.net <> [] || g.listen <> []) (String.concat "\n" (List.map (fun e -> Caps.exec_prog (Option.value ~default:e (Caps.exec_entry e))) g.exec)) with
  | 0 -> Ok true
  | _ -> Ok false
  | exception Failure m -> Error m

(* Stderr, unless a caller captures it *)
let to_stderr s = prerr_string s; flush stderr

let run ?(before_main = fun () -> ()) ~out ?(err = to_stderr) ~grants (user_items : item list) : (value, string * Span.t) result =
  seed_rand grants.seed;
  let rt =
    { fns = Hashtbl.create 16; structs = Hashtbl.create 16; enums = Hashtbl.create 16;
      ctors = Hashtbl.create 16; out; err; grants; pure = Hashtbl.create 16 }
  in
  eprint_sink := err;
  let owners = Hashtbl.create 16 in
  List.iter
    (function
      | IIface _ | IType _ -> ()
      | IFn d -> Hashtbl.replace rt.fns d.fn_name d
      | IStruct s -> Hashtbl.replace rt.structs s.st_name s
      | IEnum e ->
        Hashtbl.replace rt.enums e.en_name e;
        List.iteri (fun i (v, _, _) -> Hashtbl.replace variant_pos (e.en_name, v) i) e.en_variants;
        List.iter
          (fun (v, _, _) -> Hashtbl.replace owners v (e.en_name :: Option.value ~default:[] (Hashtbl.find_opt owners v)))
          e.en_variants)
    (Prelude.items () @ user_items);
  Hashtbl.iter (fun v ens -> match ens with [ en ] -> Hashtbl.replace rt.ctors v en | _ -> ()) owners;
  match Hashtbl.find_opt rt.fns "main" with
  | None -> Error ("no `main` function", Span.dummy)
  | Some d -> (
    match Foreign.resolve grants.foreign user_items with
    | Error e -> Error e
    | Ok () ->
    before_main ();
    let args = match d.fn_params with [] -> [] | _ -> [ VCap CRoot ] in
    (* main is a coroutine too, so it can wait on groups and channels *)
    Queue.clear runq;
    live_groups := [];
    held_bytes := 0;
    Stdin.reset ();
    Foreign.kept_reset ();
    Sys.set_signal Sys.sigpipe Sys.Signal_ignore;
    let result = ref None in
    try
      spawn_fiber { cancelled = false; scopes = []; sink = None; unwinding = false; updating = None } (fun () -> result := Some (call_fn rt d args));
      schedule (fun () -> !result <> None) d.fn_span;
      Queue.clear runq;
      (* a `dyn Error` from main is reported by its message *)
      match (Option.get !result, d.fn_ret) with
      | ( VEnum ("Result", "Err", [ e ]),
          Some { tdesc = TyName ("Result", [ _; { tdesc = TyName ("dyn", [ { tdesc = TyName ("Error", []); _ } ]); _ } ]); _ } ) ->
        let m = ref None in
        spawn_fiber { cancelled = false; scopes = []; sink = None; unwinding = false; updating = None } (fun () -> m := Some (call_method rt e "message" [] d.fn_span));
        schedule (fun () -> !m <> None) d.fn_span;
        Queue.clear runq;
        Ok (VEnum ("Result", "Err", [ Option.get !m ]))
      | r, _ -> Ok r
    with
    | Panic (m, sp) | Fatal (m, sp) -> Queue.clear runq; release_all rt.out; Error (m, sp)
    | Stack_overflow -> Queue.clear runq; release_all rt.out; Error ("stack overflow", d.fn_span))

let make_rt ~out ?(err = to_stderr) ~grants (user_items : item list) =
  let rt =
    { fns = Hashtbl.create 16; structs = Hashtbl.create 16; enums = Hashtbl.create 16;
      ctors = Hashtbl.create 16; out; err; grants; pure = Hashtbl.create 16 }
  in
  eprint_sink := err;
  let owners = Hashtbl.create 16 in
  List.iter
    (function
      | IIface _ | IType _ -> ()
      | IFn d -> Hashtbl.replace rt.fns d.fn_name d
      | IStruct s -> Hashtbl.replace rt.structs s.st_name s
      | IEnum e ->
        Hashtbl.replace rt.enums e.en_name e;
        List.iteri (fun i (v, _, _) -> Hashtbl.replace variant_pos (e.en_name, v) i) e.en_variants;
        List.iter
          (fun (v, _, _) -> Hashtbl.replace owners v (e.en_name :: Option.value ~default:[] (Hashtbl.find_opt owners v)))
          e.en_variants)
    (Prelude.items () @ user_items);
  Hashtbl.iter (fun v ens -> match ens with [ en ] -> Hashtbl.replace rt.ctors v en | _ -> ()) owners;
  rt

(* Run every `test` block in its own coroutine scheduler; a panic fails
   only that test. Returns (name, Ok () | Error (message, location), seconds)
   for the tests [select] picks. *)
let run_tests_timed ?(select = fun _ -> true) ~out (user_items : item list) :
    (string * (unit, string * Span.t) result * float) list =
  let rt = make_rt ~out ~grants:no_grants user_items in
  Sys.set_signal Sys.sigpipe Sys.Signal_ignore;
  let resolved = Foreign.resolve no_grants.foreign user_items in
  List.filter_map
    (function
      | IFn ({ fn_test = Some name; fn_bench = false; _ } as d) when select name ->
        let start = Unix.gettimeofday () in
        Queue.clear runq;
        let finished = ref false in
        (* capabilities the test asked for: a fresh directory as Fs, the real
           Clock or (`clock: virtual Clock`) one on virtual time *)
        let dir = if Caps.takes_fs d then Some (Caps.test_dir ()) else None in
        let args =
          List.map
            (fun (p : param) ->
              match (p.prm_ty.tdesc, dir) with
              | TyName ("Fs", _), Some dir -> VCap (CFs { Caps.root = Some dir; ro = false; top = dir })
              | _ -> VCap CClock)
            d.fn_params
        in
        virtual_now := if d.fn_virtual then Some 0. else None;
        let r =
          match resolved with
          | Error e -> Error e
          | Ok () ->
          try
            spawn_fiber { cancelled = false; scopes = []; sink = None; unwinding = false; updating = None } (fun () -> ignore (call_fn rt d args); finished := true);
            schedule (fun () -> !finished) d.fn_span;
            Ok ()
          with
          | Panic (m, sp) | Fatal (m, sp) -> release_all out; Error (m, sp)
          | Stack_overflow -> release_all out; Error ("stack overflow", d.fn_span)
        in
        Queue.clear runq;
        live_groups := [];
        virtual_now := None;
        Foreign.kept_reset ();
        Option.iter Caps.remove_tree dir;
        Some (name, r, Unix.gettimeofday () -. start)
      | _ -> None)
    user_items

let run_tests ~out user_items = List.map (fun (n, r, _) -> (n, r)) (run_tests_timed ~out user_items)
