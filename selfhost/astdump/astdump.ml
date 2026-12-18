(* Print the syntax tree of FILE as the Limen parser in selfhost/parser.lmn
   does. First the tree in the compiler's own position-free format
   (src/astdump.ml, the one the formatter tests compare), then the spans the
   tree carries: a line `spans`, then one line per `use` and per item with
   every span in it, in the order a walk of the tree meets them. A parse
   error prints ERROR CODE LO HI, followed by its message and notes. *)
open Limen
open Ast

let out = Buffer.create 4096
let sp (s : Span.t) = Printf.bprintf out " %d:%d" s.lo s.hi

let rec ty (t : ty_expr) =
  sp t.tspan;
  match t.tdesc with
  | TyName (_, args) -> List.iter ty args
  | TyUnit | TyInt _ -> ()
  | TyFn (ps, r) -> List.iter ty ps; ty r
  | TyMut t -> ty t

let rec pat (p : pat) =
  sp p.pspan;
  match p.pdesc with
  | PVariant (_, _, args) | PTuple args | PList args | POr args -> List.iter pat args
  | PStruct (_, nsp, fields, _) -> sp nsp; List.iter (fun (_, fsp, q) -> sp fsp; pat q) fields
  | PAs (q, _, nsp) -> pat q; sp nsp
  | PWild | PBind _ | PInt _ | PStr _ | PBool _ | PRest _ -> ()

let opt f = function Some x -> f x | None -> ()

let rec expr (e : expr) =
  sp e.espan;
  match e.edesc with
  | EInt _ | EFloat _ | EBool _ | EUnit | EVar _ -> ()
  | EStr parts -> List.iter (function SPLit _ -> () | SPExpr x -> expr x) parts
  | EList es -> List.iter expr es
  | EBin (_, a, b) | EPipe (a, b) | EIndex (a, b) -> expr a; expr b
  | EUn (_, a) -> expr a
  | ECall (f, args) -> expr f; List.iter expr args
  | EMethod (r, _, msp, args) -> expr r; sp msp; List.iter expr args
  | EField (r, _, fsp) -> expr r; sp fsp
  | ETry (a, c) -> expr a; opt expr c
  | EIf (c, b, e) -> expr c; block b; opt expr e
  | EIfLet (cs, b, x) -> conds cs; block b; opt expr x
  | EMatch (s, arms) ->
    expr s;
    List.iter (fun a -> pat a.apat; opt expr a.aguard; expr a.abody) arms
  | EBlock b -> block b
  | EClosure (ps, body) -> List.iter (fun (_, t, psp) -> sp psp; opt ty t) ps; expr body
  | EStruct (_, nsp, fields) -> sp nsp; List.iter (fun (_, fsp, x) -> sp fsp; expr x) fields
  | EWith (b, fields) -> expr b; List.iter (fun (_, fsp, x) -> sp fsp; expr x) fields
  | EGroup (_, _, until, b) -> List.iter expr (until_exprs until); block b
  | EDyn (x, _) -> expr x
  | ESelect arms ->
    List.iter
      (fun a ->
        sp a.sspan_;
        (match a.sop with
         | SelRecv (b, c) -> opt (fun (_, bsp) -> sp bsp) b; expr c
         | SelSend (c, v) -> expr c; expr v
         | SelAfter (c, ms) -> expr c; expr ms
         | SelDefault -> ());
        opt expr a.sguard;
        expr a.sbody)
      arms
  | ESafe (b, _, rest, _) -> expr b; expr rest
  | ENamed (_, nsp, x) -> sp nsp; expr x
  | EMut x -> expr x

and conds cs = List.iter (function CLet (at, p, e) -> sp at; pat p; expr e | CExpr e -> expr e) cs

and block b =
  sp b.bspan;
  List.iter stmt b.stmts;
  opt expr b.tail

and stmt s =
  sp s.sspan;
  match s.sdesc with
  | SLet (_, _, nsp, t, e) -> sp nsp; opt ty t; expr e
  | SAssign (a, b) -> expr a; expr b
  | SExpr e | SYield e -> expr e
  | SReturn e -> opt expr e
  | SWhile (c, b) -> expr c; block b
  | SFor (_, nsp, e, b) -> sp nsp; expr e; block b
  | SLetPat (p, e) -> pat p; expr e
  | SForPat (p, e, b) -> pat p; expr e; block b
  | SWhileLet (cs, b) -> conds cs; block b
  | SLetElse (p, e, b) -> pat p; expr e; opt block b
  | SBreak | SContinue -> ()
  | SLabelled (_, lsp, s) -> sp lsp; stmt s
  | SBreakTo (_, lsp) | SContinueTo (_, lsp) -> sp lsp
  | SDefer b -> block b

let param p = sp p.prm_span; ty p.prm_ty
let bounds bs = List.iter (fun (_, ts) -> List.iter ty ts) bs

(* an item's `@deprecated` attribute, written after the rest of it *)
let deprecated_sp it = opt (fun (_, dsp) -> sp dsp) (Astdump.deprecated_of it)

(* its `@derive`: each name, then the attribute *)
let derive_sp = function
  | IStruct { st_derive = Some (ns, asp); _ } | IEnum { en_derive = Some (ns, asp); _ } -> List.iter (fun (_, nsp) -> sp nsp) ns; sp asp
  | _ -> ()

let item_parts = function
  | IFn d ->
    sp d.fn_span;
    List.iter param d.fn_params;
    opt ty d.fn_ret;
    bounds d.fn_bounds;
    opt (fun (p, e) -> pat p; expr e) d.fn_table;
    List.iter param d.fn_forall;
    List.iter (fun (_, c) -> expr c) d.fn_contracts;
    block d.fn_body
  | IStruct s ->
    sp s.st_span;
    bounds s.st_bounds;
    List.iter
      (fun ((f, fsp, t), own) ->
        sp fsp;
        ty t;
        (match own with Some (_, ksp, asp) -> sp ksp; sp asp | None -> ());
        (match List.assoc_opt f s.st_nums with Some (_, asp) -> sp asp | None -> ());
        (match List.assoc_opt f s.st_tags with Some (_, tsp) -> sp tsp | None -> ());
        match List.assoc_opt f s.st_field_deprecated with Some (_, dsp) -> sp dsp | None -> ())
      (field_keys s)
  | IEnum e ->
    sp e.en_span;
    bounds e.en_bounds;
    List.iter
      (fun (v, vsp, ts) ->
        sp vsp;
        List.iter ty ts;
        (match List.assoc_opt v e.en_nums with Some (_, asp) -> sp asp | None -> ());
        match List.assoc_opt v e.en_var_deprecated with Some (_, dsp) -> sp dsp | None -> ())
      e.en_variants
  | IIface i ->
    sp i.if_span;
    List.iter (fun (m, msp, ps, r) -> sp msp; List.iter param ps; opt ty r; List.iter (fun (_, c) -> expr c) (Option.value ~default:[] (List.assoc_opt m i.if_contracts)); opt block (List.assoc_opt m i.if_bodies)) i.if_methods
  | IType a -> sp a.ty_span; ty a.ty_body; Option.iter (fun (r : refine) -> sp r.rf_span) a.ty_where

let item it = item_parts it; deprecated_sp it; derive_sp it

let line f =
  Buffer.clear out;
  f ();
  print_endline ("  " ^ String.trim (Buffer.contents out))

let () =
  let file = Sys.argv.(1) in
  let src = In_channel.with_open_bin file In_channel.input_all in
  match Parser.parse_file file src with
  | f ->
    print_endline (Astdump.file f);
    print_endline "spans";
    List.iter (fun (u : Limen.Ast.use_decl) -> line (fun () -> sp u.u_span)) f.uses;
    List.iter (fun i -> line (fun () -> item i)) f.items
  | exception Diag.Fatal d ->
    Printf.printf "ERROR %s %d %d\n" d.code d.span.lo d.span.hi;
    print_endline d.message;
    List.iter (fun n -> print_endline ("note: " ^ n)) d.notes;
    Option.iter (fun (f : Diag.fix) -> List.iter (fun (e : Diag.edit) -> Printf.printf "fix: %d %d %s\n" e.at.lo e.at.hi e.replacement) f.edits) d.fix
