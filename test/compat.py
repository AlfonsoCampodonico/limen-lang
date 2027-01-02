#!/usr/bin/env python3
"""`limen compat`: each case is a package, a change to it, and a program that
uses it. The program checks with the package as it was. Where compat says that
the change breaks programs, this one must not check after it, and where it
says nothing, it must: so the rules are held to what the compiler does.

  python3 test/compat.py LIMEN_EXE [PREFIX...]
"""
import json, os, subprocess, sys, tempfile
from concurrent.futures import ThreadPoolExecutor

limen = os.path.abspath(sys.argv[1]) if os.sep in sys.argv[1] else sys.argv[1]
tmp = os.path.realpath(tempfile.mkdtemp(prefix="limen-compat-test-"))
env = dict(os.environ, LIMEN_STAMP="off", LIMEN_INDEX="", LIMEN_CACHE=os.path.join(tmp, "cache"), GIT_CONFIG_GLOBAL="/dev/null")

# name: (kind, what compat says, the package before, after, the program).
# kind: "breaks" (the program fails after), "some" (it uses the thing in the
# way named, and fails after), "runs" (named, but it still checks: what
# changes is what it does), "ok" (compat says nothing).
# A program is the body of `main`, or whole when it has a `fn main`.
C = {}


def case(name, kind, says, old, new, use, **more):
    C[name] = (kind, says, old, new, use, more)


F = "pub fn get(url: Str) -> Int { url.len() }\n"
case("fn-same", "ok", "", F, F.replace("url.len()", "url.len() + 1"), 'let n = p.get("a")')
case("fn-gone", "breaks", "`p.get` is gone", F, "pub fn fetch(url: Str) -> Int { url.len() }\n", 'let n = p.get("a")')
case("fn-private", "breaks", "`p.get` is no longer `pub`", F, F.replace("pub ", ""), 'let n = p.get("a")')
case("fn-new", "ok", "", F, F + "pub fn put(url: Str) -> Int { 1 }\n", 'let n = p.get("a")')
case("fn-param-new", "breaks", "takes a new parameter, `tries: Int`, which has no default", F, F.replace("url: Str", "url: Str, tries: Int"), 'let n = p.get("a")')
case("fn-param-default", "some", "`p.get` takes a new parameter, `tries: Int`, which changes its type where it is used as a value", F, F.replace("url: Str", "url: Str, tries: Int = 3"), 'let f: fn(Str) -> Int = p.get')
case("fn-param-default-call", "runs", "takes a new parameter", F, F.replace("url: Str", "url: Str, tries: Int = 3"), 'let n = p.get("a")')
case("fn-param-default-first", "breaks", "before others it had", F, F.replace("url: Str", "tries: Int = 3, url: Str"), 'let n = p.get("a")')
case("fn-param-after-closure", "some", "after the function that a call can write last", "pub fn each(n: Int, f: fn(Int) -> Int) -> Int { f(n) }\n", "pub fn each(n: Int, f: fn(Int) -> Int, k: Int = 1) -> Int { f(n) }\n", "let n = p.each(n: 1, |x| x + 1)")
case("fn-param-gone", "breaks", "`p.get` no longer takes `tries`", F.replace("url: Str", "url: Str, tries: Int"), F, 'let n = p.get("a", 1)')
case("fn-param-named", "breaks", "has its parameter `url` named `address` now", F, F.replace("url", "address"), 'let n = p.get(url: "a")')
case("fn-param-type", "breaks", "`p.get` takes `Int` as `url` now, was `Str`", F, "pub fn get(url: Int) -> Int { url }\n", 'let n = p.get("a")')
case("fn-param-other", "breaks", "takes `n: Int` now, in the place of `url: Str`", F, "pub fn get(n: Int) -> Int { n }\n", 'let n = p.get("a")')
case("fn-param-order", "breaks", "in another order", "pub fn at(a: Int, b: Str) -> Int { a }\n", "pub fn at(b: Str, a: Int) -> Int { a }\n", 'let n = p.at(1, "a")')
case("fn-param-mut", "breaks", "takes `n` as `mut` now", "pub fn up(n: Int) -> Int { n }\n", "pub fn up(mut n: Int) -> Int { n = n + 1\n n }\n", "let n = p.up(1)")
case("fn-default-gone", "breaks", "has no default for `tries` any more", F.replace("url: Str", "url: Str, tries: Int = 3"), F.replace("url: Str", "url: Str, tries: Int"), 'let n = p.get("a")')
case("fn-ret", "breaks", "returns `Str` now, was `Int`", F, "pub fn get(url: Str) -> Str { url }\n", 'let n: Int = p.get("a")')
case("fn-generic", "ok", "", "pub fn one(xs: List[Int]) -> Option[Int] { xs.first() }\n", "pub fn one[T](xs: List[T]) -> Option[T] { xs.first() }\n", "let n: Option[Int] = p.one([1])")
case("fn-generic-names", "ok", "", "pub fn one[T](xs: List[T]) -> Option[T] { xs.first() }\n", "pub fn one[A](xs: List[A]) -> Option[A] { xs.first() }\n", "let n: Option[Int] = p.one([1])")
case("fn-generic-less", "breaks", "takes `List[Int]` as `xs` now, was `List[T]`", "pub fn one[T](xs: List[T]) -> Option[T] { xs.first() }\n", "pub fn one(xs: List[Int]) -> Option[Int] { xs.first() }\n", 'let n = p.one(["a"])')
case("fn-generic-apart", "ok", "", "pub fn two[T](a: T, b: T) -> Int { 1 }\n", "pub fn two[A, B](a: A, b: B) -> Int { 1 }\n", 'let n = p.two(1, 2)')
case("fn-generic-together", "breaks", "takes `A` as `b` now", "pub fn two[A, B](a: A, b: B) -> Int { 1 }\n", "pub fn two[A](a: A, b: A) -> Int { 1 }\n", 'let n = p.two(1, "a")')
case("fn-bound", "breaks", "needs `T: Ordered` now", "pub fn one[T](xs: List[T]) -> Option[T] { xs.first() }\n", "pub fn one[T: Ordered](xs: List[T]) -> Option[T] { xs.min() }\n", "let n = p.one([|x: Int| x])")
case("fn-bound-less", "ok", "", "pub fn one[T: Key](xs: List[T]) -> Option[T] { xs.first() }\n", "pub fn one[T: Ordered](xs: List[T]) -> Option[T] { xs.min() }\n", "let n = p.one([1])")
case("fn-bound-met", "ok", "", "pub fn one(xs: List[Int]) -> Option[Int] { xs.first() }\n", "pub fn one[T: Ordered](xs: List[T]) -> Option[T] { xs.min() }\n", "let n = p.one([1])")
case("fn-bound-iface", "runs", "takes any `T: p.Named` now, was `Int`", "pub interface Named { fn to_str(self) -> Str }\npub fn one(x: Int) -> Int { 1 }\n", "pub interface Named { fn to_str(self) -> Str }\npub fn one[T: Named](x: T) -> Int { 1 }\n", "let n = p.one(1)")
case("fn-requires", "runs", "has a `requires` now", "pub fn half(n: Int) -> Int { n / 2 }\n", "pub fn half(n: Int) -> Int requires n > 0 { n / 2 }\n", "let n = p.half(4)")
case("fn-platform", "breaks", "`p.get` is for fewer platforms now", F, '@os("linux")\n' + F, 'let n = p.get("a")')
case("fn-platforms-each", "ok", "", '@os("linux")\n' + F, '@os("linux")\n' + F + '@os("macos")\n' + F, 'if platform.os == Linux { let n = p.get("a") }')
case("fn-to-type", "breaks", "`p.get` is a struct now, was a function", F, "pub struct get { pub a: Int }\n", 'let n = p.get("a")')
case("fn-cap", "breaks", "the package takes net now", F, "pub fn get(url: Str) -> Int { url.len() }\npub fn load(net: Net, url: Str) -> Int { 1 }\n", 'let n = p.get("a")')
case("fn-cap-deeper", "breaks", "the package takes fs now", F, F + "fn deep(fs: Fs) -> Int { 1 }\n", 'let n = p.get("a")')
case("fn-ret-errors", "breaks", "returns `Result[Int, Str | p.Bad]` now", "pub struct Bad { pub n: Int }\npub fn message(self: Bad) -> Str { \"bad\" }\npub fn get(n: Int) -> Result[Int, Bad] { Ok(n) }\n", "pub struct Bad { pub n: Int }\npub fn message(self: Bad) -> Str { \"bad\" }\npub fn get(n: Int) -> Result[Int, Bad | Str] { Ok(n) }\n", "let n = match p.get(1) { Ok(n) => n, Err(p.Bad { n }) => n }")

S = "pub struct Opts {\n    pub tries: Int,\n    pub name: Str,\n}\npub fn make() -> Opts { Opts { tries: 1, name: \"a\" } }\n"
M = "pub struct T { pub a: Int, pub b: Int }\npub type N = T without a\n"
case("made-field-gone", "breaks", "`p.N.b`", M, M.replace("pub b: Int", "pub c: Int"), "let n = p.N { b: 1 }")
case("made-same", "ok", "", M, M.replace("T without a", "T only b"), "let n = p.N { b: 1 }")
case("struct-field-new", "breaks", "`p.Opts` has a new field, `wait`", S, S.replace("    pub name: Str,\n", "    pub name: Str,\n    pub wait: Int,\n").replace('"a" }', '"a", wait: 1 }'), 'let o = p.Opts { tries: 1, name: "b" }')
G = S.replace("    pub name: Str,\n", "    pub name: Str,\n    ..\n")
case("struct-grows-field", "ok", "", G, G.replace("    ..\n", "    pub wait: Int,\n    ..\n").replace('"a" }', '"a", wait: 1 }'), "let p.Opts { tries, .. } = p.make()")
case("struct-grows-now", "breaks", "ends with `..` now", S, G, 'let o = p.Opts { tries: 1, name: "b" }')
case("struct-grows-no-more", "ok", "", G, S, "let p.Opts { tries, .. } = p.make()")
case("struct-field-gone", "breaks", "`p.Opts.name` is gone", S, S.replace("    pub name: Str,\n", "").replace(', name: "a"', ""), "let n = p.make().name")
case("struct-field-private", "breaks", "`p.Opts.name` is no longer `pub`", S, S.replace("pub name", "name"), "let n = p.make().name")
case("struct-field-type", "breaks", "`p.Opts.name` is `Int` now, was `Str`", S, S.replace("name: Str", "name: Int").replace('"a"', "2"), "let n: Str = p.make().name")
H = "pub struct Box {\n    pub n: Int,\n    k: Int,\n}\npub fn make() -> Box { Box { n: 1, k: 2 } }\n"
case("struct-private-type", "ok", "", H, H.replace("    k: Int,\n", "    j: Str,\n").replace("k: 2", 'j: "a"'), "let n = p.make() == p.make()")
case("struct-private-float", "breaks", "cannot be a map's key any more", H, H.replace("    k: Int,\n", "    k: Float,\n").replace("k: 2", "k: 2.0"), "let m: Map[p.Box, Int] = map()")
case("struct-private-map", "breaks", "has no order any more", H, H.replace("    k: Int,\n", "    k: Map[Str, Int],\n").replace("k: 2", "k: map()"), "let m = [p.make()].sort()")
case("struct-private-fn", "breaks", "has no `==` any more", H, H.replace("    k: Int,\n", "    k: fn(Int) -> Int,\n").replace("k: 2", "k: |x| x"), "let m = p.make() == p.make()")
case("struct-made-private", "breaks", "has a private field now, so other modules cannot convert it", "pub struct Row {\n    pub n: Int,\n    ..\n}\npub fn make() -> Row { Row { n: 1 } }\n", "pub struct Row {\n    pub n: Int,\n    k: Int,\n    ..\n}\npub fn make() -> Row { Row { n: 1, k: 2 } }\n", "let t = json.encode(p.make())")
case("struct-order", "runs", "has its fields in another order", S, S.replace("    pub tries: Int,\n    pub name: Str,\n", "    pub name: Str,\n    pub tries: Int,\n"), 'let o = p.Opts { tries: 1, name: "b" }')
case("struct-key", "runs", "`p.Opts.name` has another key", S, S.replace("name: Str", 'name: Str @key("n")'), "let n = p.make().name")
case("struct-generic", "breaks", "`p.B` takes 1 type argument now, was 0", "pub struct B { pub n: Int }\n", "pub struct B[T] { pub n: T }\n", "let f = |b: p.B| b.n")
case("struct-must-finish", "breaks", "`p.Opts` must be finished now", S, "@must_finish\n" + S, "let o = p.make()")
case("struct-derive", "breaks", "no longer derives `default`", "@derive(default)\n" + S, S, "let o: p.Opts = default()")
case("struct-to-str", "breaks", "`p.Opts.to_str` is gone", "@derive(show)\n" + S, S, "let o = p.make().to_str()")
case("struct-to-enum", "breaks", "`p.B` is an enum now, was a struct", "pub struct B { pub n: Int }\n", "pub enum B { N(Int) }\n", "let b = p.B { n: 1 }")
case("struct-inner", "breaks", "`p.Inner.n` is gone", "struct Inner { pub n: Int }\npub fn make() -> Inner { Inner { n: 1 } }\n", "struct Inner { pub m: Int }\npub fn make() -> Inner { Inner { m: 1 } }\n", "let n = p.make().n")
case("struct-unseen", "ok", "", F + "struct Inner { n: Int }\nfn make() -> Inner { Inner { n: 1 } }\n", F, 'let n = p.get("a")')
case("struct-bound", "breaks", "`p.B` needs `T: Ordered` now", "pub struct B[T] { pub n: T }\n", "pub struct B[T: Ordered] { pub n: T }\n", "let b = p.B { n: |x: Int| x }")
case("bits-moved", "runs", "has its fields at other bits", "pub bits B: UInt8 { on: Bool at 0 }\n", "pub bits B: UInt8 { on: Bool at 1 }\n", "let b = p.B.from_bits(1).on")
case("bits-wider", "breaks", "is a number of 16 bits now, was 8", "pub bits B: UInt8 { on: Bool at 0 }\n", "pub bits B: UInt16 { on: Bool at 0 }\n", "let b: UInt8 = p.B.from_bits(1).to_bits()")
case("bits-field-new", "breaks", "has a new field, `off`", "pub bits B: UInt8 { on: Bool at 0 }\n", "pub bits B: UInt8 { on: Bool at 0, off: Bool at 1 }\n", "let b = p.B { on: true }")

M = S + "pub fn bump(self: Opts, by: Int) -> Opts { { self with tries: self.tries + by } }\n"
case("method-gone", "breaks", "`p.Opts.bump` is gone", M, S, "let o = p.make().bump(1)")
case("method-private", "breaks", "`p.Opts.bump` is no longer `pub`", M, M.replace("pub fn bump", "fn bump"), "let o = p.make().bump(1)")
case("method-param", "breaks", "`p.Opts.bump` takes `Str` as `by` now", M, M.replace("by: Int", "by: Str").replace("+ by", "+ by.len()"), "let o = p.make().bump(1)")
case("method-mut", "breaks", "`p.Opts.bump` changes the value it is called on now", M, M.replace("self: Opts", "mut self: Opts"), "let o = p.make().bump(1)")
case("method-new", "ok", "", S, M, "let o = p.make()")

E = "pub enum Level {\n    Low,\n    High,\n}\npub fn level() -> Level { Low }\n"
case("enum-must-finish", "breaks", "`p.Level` must be finished now", E, "@must_finish\n" + E, "let n = [p.level()]")
case("enum-variant-new", "breaks", "`p.Level` has a new variant, `Mid`", E, E.replace("    High,\n", "    High,\n    Mid,\n"), "let n = match p.level() { Low => 1, High => 2 }")
EG = E.replace("    High,\n", "    High,\n    ..\n")
case("enum-grows-variant", "ok", "", EG, EG.replace("    ..\n", "    Mid,\n    ..\n"), "let n = match p.level() { Low => 1, High => 2, _ => 3 }")
case("enum-grows-now", "breaks", "needs an arm for the others", E, EG, "let n = match p.level() { Low => 1, High => 2 }")
case("enum-variant-gone", "breaks", "`p.Level.High` is gone", E, E.replace("    High,\n", ""), "let n = p.Level.High")
case("enum-payload", "breaks", "`p.Level.High` holds `Int` now, was nothing", E, E.replace("High,", "High(Int),"), "let n: p.Level = p.Level.High")
case("enum-variant-key", "runs", "`p.Level.High` has another key now", E, E.replace("High,", 'High @key("high"),'), "let n = p.Level.High")
case("enum-tagged", "runs", "is `@tagged(\"type\")` now, was not `@tagged`", E, '@tagged("type")\n' + E, "let n = p.Level.High")
case("enum-tagged-gone", "runs", "is not `@tagged` now, was `@tagged(\"type\")`", '@tagged("type")\n' + E, E, "let n = p.Level.High")
case("enum-tagged-same", "ok", "", '@tagged("type")\n' + E, '@tagged("type")\n' + E, "let n = p.Level.High")
case("enum-order", "runs", "has its variants in another order", E, E.replace("    Low,\n    High,\n", "    High,\n    Low,\n"), "let n = p.Level.High")

I = "pub interface Shape {\n    fn area(self, scale: Int) -> Int\n}\npub fn twice[T: Shape](x: T) -> Int { x.area(1) * 2 }\n"
SQ = "use p\nstruct Sq { n: Int }\nfn area(self: Sq, scale: Int) -> Int { self.n * scale }\nfn name(self: Sq) -> Int { 1 }\nfn show[T: p.Shape](x: T) -> Int { x.area(scale: 1) }\nfn main(root: Root) {\n    let n = p.twice(Sq { n: 1 }) + show(Sq { n: 2 })\n}\n"
case("iface-method-new", "breaks", "has a new method, `name`, which the types that satisfied it do not have", I, I.replace("-> Int\n}", "-> Int\n    fn name(self) -> Str\n}"), SQ)
case("iface-method-default", "some", "has a new method with a default, `name`", I, I.replace("-> Int\n}", "-> Int\n    fn name(self) -> Str { \"a\" }\n}"), SQ)
case("iface-method-default-ok", "runs", "has a new method with a default, `label`", I, I.replace("-> Int\n}", "-> Int\n    fn label(self) -> Str { \"a\" }\n}"), SQ)
case("iface-method-sig", "breaks", "`p.Shape.area` is another signature now", I, I.replace("scale: Int", "scale: Str").replace("area(1)", 'area("a")'), SQ)
case("iface-method-names", "breaks", "names its parameters differently", I, I.replace("scale", "by"), SQ)
case("iface-method-gone", "breaks", "`p.Shape.area` is gone", I, "pub interface Shape {\n    fn name(self) -> Int\n}\npub fn twice[T: Shape](x: T) -> Int { x.name() * 2 }\n", SQ)
D = "pub interface Shape {\n    fn area(self) -> Int\n    fn name(self) -> Str { \"a\" }\n}\npub fn twice[T: Shape](x: T) -> Int { x.area() * 2 }\n"
case("iface-default-gone", "breaks", "has no default any more", D, D.replace(' { "a" }', ""), "use p\nstruct Sq { n: Int }\nfn area(self: Sq) -> Int { self.n }\nfn main(root: Root) {\n    let n = p.twice(Sq { n: 1 })\n}\n")

A = "pub type Id = Int\npub fn id() -> Id { 1 }\n"
case("alias-same", "ok", "", A, "pub fn id() -> Int { 1 }\npub type Id = Int\n", "let n: p.Id = p.id()")
case("alias-other", "breaks", "`p.Id` is `Str` now, was `Int`", A, 'pub type Id = Str\npub fn id() -> Int { 1 }\n', "let n: p.Id = 1")
case("alias-gone", "breaks", "`p.Id` is gone", A, "pub fn id() -> Int { 1 }\n", "let n: p.Id = 1")
case("alias-generic", "ok", "", "pub type Two[T] = (T, T)\n", "pub type Two[A] = (A, A)\n", "let n: p.Two[Int] = (1, 2)")
case("alias-to-struct", "breaks", "`p.Id` is a struct now", A, "pub struct Id { pub n: Int }\npub fn id() -> Int { 1 }\n", "let n: p.Id = 1")
MOVED = "use inner\npub type Opts = inner.Opts\npub fn make() -> Opts { inner.make() }\npub fn show(o: Opts) -> List[Opts] { [o] }\n"
SHOW = "pub fn show(o: Opts) -> List[Opts] { [o] }\n"
case("alias-moved", "runs", "cannot be written in a pattern", G + SHOW, MOVED, "let o: List[p.Opts] = p.show(p.make())", new_files={"inner.lmn": G})
case("alias-moved-pattern", "some", "cannot be written in a pattern", G + SHOW, MOVED, "let p.Opts { tries, .. } = p.make()", new_files={"inner.lmn": G})
case("alias-moved-literal", "breaks", "cannot be written to build one", S + SHOW, MOVED, 'let o = p.Opts { tries: 1, name: "b" }', new_files={"inner.lmn": S})
case("alias-moved-enum", "breaks", "cannot be written before a variant", E, "use inner\npub type Level = inner.Level\npub fn level() -> Level { inner.level() }\n", "let n = p.Level.Low", new_files={"inner.lmn": E})
case("alias-moved-iface", "ok", "", I, "use inner\npub type Shape = inner.Shape\npub fn twice[T: Shape](x: T) -> Int { x.area(1) * 2 }\n", SQ, new_files={"inner.lmn": I})
case("alias-back", "ok", "", MOVED, S + SHOW, "let o: List[p.Opts] = p.show(p.make())", files={"inner.lmn": S})
case("alias-moved-changed", "breaks", "`p.Opts.name` is gone", S, "use inner\npub type Opts = inner.Opts\npub fn make() -> Opts { inner.make() }\n", "let o = p.make().name", new_files={"inner.lmn": S.replace("name", "label")})
P = "pub type Port = Int where 1..=65535\npub fn web() -> Port { 80 }\npub fn open(n: Port) -> Int { n }\n"
case("refined-narrow", "breaks", "`p.Port` takes a narrower range now", P, P.replace("65535", "1000"), "let n = p.open(8080)")
case("refined-wide", "ok", "", P, P.replace("1..=65535", "0..=70000"), "let n = p.open(8080)")
case("refined-param-less", "ok", "", P, P.replace("n: Port", "n: Int"), "let n = p.open(p.web())")
case("refined-param-more", "breaks", "takes `p.Port` as `n` now, was `Int`", P.replace("n: Port", "n: Int"), P, "let k = 1 + 2\n let n = p.open(k)")
case("refined-ret", "some", "which a `let mut` of it notices", P.replace("web() -> Port", "web() -> Int"), P, "let mut n = p.web()\n let k = 1 + 2\n n = k")
D = "pub type Id = distinct Int\npub fn make() -> Id { 1 }\npub fn find(id: Id) -> Int { id.value() }\n"
case("distinct-same", "ok", "", D, D.replace("{ 1 }", "{ 2 }"), "let n = p.find(p.make())")
case("distinct-from-alias", "breaks", "`p.Id` is a distinct type now, was another name for a type", "pub type Id = Int\npub fn find(id: Id) -> Int { id }\n", "pub type Id = distinct Int\npub fn find(id: Id) -> Int { id.value() }\n", "let k = 1 + 2\n let n = p.find(k)")
case("distinct-param", "breaks", "takes `p.Id` as `id` now, was `Int`", D.replace("find(id: Id) -> Int { id.value() }", "find(id: Int) -> Int { id }"), D, "let k = 1 + 2\n let n = p.find(k)")
case("distinct-param-less", "breaks", "takes `Int` as `id` now, was `p.Id`", D, D.replace("find(id: Id) -> Int { id.value() }", "find(id: Int) -> Int { id }"), "let n = p.find(p.make())")
case("distinct-base", "breaks", "`p.Id` is made of `Str` now, was `Int`", D, 'pub type Id = distinct Str\npub fn make() -> Id { "a" }\npub fn find(id: Id) -> Int { 1 }\n', "let n: Int = p.make().value()")
case("distinct-where", "breaks", "`p.Id.from` gives a `Result`", D, D.replace("distinct Int", "distinct Int where 0..=9"), "let n = p.find(p.Id.from(1))")
case("distinct-no-where", "breaks", "`p.Id.from` gives the value itself", D.replace("distinct Int", "distinct Int where 0..=9"), D, "let n = match p.Id.from(1) { Ok(i) => p.find(i), Err(_) => 0 }")
case("distinct-narrow", "breaks", "takes a narrower range now", D.replace("distinct Int", "distinct Int where 0..=9"), D.replace("distinct Int", "distinct Int where 0..=5"), "let n = p.find(7)")
case("refined-to-distinct", "breaks", "`p.Port` is a distinct type now, was a refined type", "pub type Port = Int where 0..=9\npub fn web() -> Port { 1 }\n", "pub type Port = distinct Int where 0..=9\npub fn web() -> Port { 1 }\n", "let n: Int = p.web()")
case("refined-from-alias", "breaks", "`p.Port` is a refined type now, was another name for a type", "pub type Port = Int\npub fn web() -> Int { 1 }\n", "pub type Port = Int where 0..=9\npub fn web() -> Int { 1 }\n", "let k = 1 + 2\n let n: p.Port = k")
case("refined-pattern", "breaks", "must match another pattern now", 'pub type Tag = Str where matches "v[0-9]+"\n', 'pub type Tag = Str where matches "r[0-9]+"\n', 'let t: p.Tag = "v1"')
U = "pub unit jiffy = 10 ms\npub fn wait() -> Int[jiffy] { 1jiffy }\n"
case("unit-size", "runs", "the unit `p.jiffy` is another amount now", U, U.replace("10 ms", "20 ms"), "let n = p.wait()")

TWO = '[package]\nname = "p"\nmodules = ["extra"]\n'
case("module-gone", "breaks", "module `p/extra` is gone", F, F, "use p/extra\nfn main(root: Root) {\n    let n = extra.one()\n}\n", files={"extra.lmn": "pub fn one() -> Int { 1 }\n"}, old_files={"limen.toml": TWO}, new_files={"limen.toml": '[package]\nname = "p"\n'})
case("module-fn", "breaks", "`p/extra.one` returns `Str` now", F, F, "use p/extra\nfn main(root: Root) {\n    let n: Int = extra.one()\n}\n", files={"limen.toml": TWO}, old_files={"extra.lmn": "pub fn one() -> Int { 1 }\n"}, new_files={"extra.lmn": "pub fn one() -> Str { \"a\" }\n"})
case("module-private", "ok", "", F, F, 'let n = p.get("a")', files={"limen.toml": TWO, "extra.lmn": "use hidden\npub fn one() -> Int { hidden.two().len() }\n"}, old_files={"hidden.lmn": "pub fn two() -> Str { \"a\" }\n"}, new_files={"hidden.lmn": "pub fn two() -> List[Int] { [1] }\n"})

case("iface-generic", "ok", "", "pub interface Box[T] {\n    fn get(self) -> T\n}\npub fn open[B: Box[T], T](b: B) -> T { b.get() }\n", "pub interface Box[A] {\n    fn get(self) -> A\n}\npub fn open[C: Box[A], A](b: C) -> A { b.get() }\n", "use p\nstruct Sq { n: Int }\nfn get(self: Sq) -> Int { self.n }\nfn main(root: Root) {\n    let n: Int = p.open(Sq { n: 1 })\n}\n")
case("iface-generic-arg", "breaks", "needs `B: p.Box[Str]` now", "pub interface Box[T] {\n    fn get(self) -> T\n}\npub fn open[B: Box[Int]](b: B) -> Int { 1 }\n", "pub interface Box[T] {\n    fn get(self) -> T\n}\npub fn open[B: Box[Str]](b: B) -> Int { 1 }\n", "use p\nstruct Sq { n: Int }\nfn get(self: Sq) -> Int { self.n }\nfn main(root: Root) {\n    let n: Int = p.open(Sq { n: 1 })\n}\n")
case("struct-recursive", "ok", "", "pub struct Tree {\n    pub kids: List[Tree],\n    pub up: Option[Node],\n}\npub enum Node {\n    Leaf,\n    Of(Tree),\n}\n", "pub enum Node {\n    Leaf,\n    Of(Tree),\n}\npub struct Tree {\n    pub kids: List[Tree],\n    pub up: Option[Node],\n}\n", "let t = p.Tree { kids: [], up: None }")
case("struct-embeds", "breaks", "`p.Admin.hello` is gone", "pub struct User { pub n: Int }\npub fn hello(self: User) -> Int { self.n }\npub struct Admin {\n    pub User,\n    pub level: Int,\n}\n", "pub struct User { pub n: Int }\npub struct Admin {\n    pub User,\n    pub level: Int,\n}\n", "let n = p.Admin { User: p.User { n: 1 }, level: 2 }.hello()")
case("struct-holds-cap", "breaks", "`p.Api` holds `Net` now", "pub struct Api {\n    pub n: Int,\n    k: Int,\n}\npub fn make(net: Net) -> Api { Api { n: 1, k: 2 } }\n", "pub struct Api {\n    pub n: Int,\n    k: Net,\n}\npub fn make(net: Net) -> Api { Api { n: 1, k: net } }\n", "let a = p.make(root.net) == p.make(root.net)", caps='["net"]')
case("fn-fn-param", "breaks", "takes `fn(Int, Int) -> Int` as `f` now", "pub fn each(f: fn(Int) -> Int) -> Int { f(1) }\n", "pub fn each(f: fn(Int, Int) -> Int) -> Int { f(1, 2) }\n", "let n = p.each(|x| x)")
case("fn-dyn", "ok", "", "pub interface N { fn n(self) -> Int }\npub fn all(xs: List[dyn N]) -> Int { 1 }\n", "pub interface N { fn n(self) -> Int }\npub fn all(xs: List[dyn N]) -> Int { 2 }\n", "let n = p.all([])")
case("fn-array-size", "breaks", "takes `Array[Int, 4]` as `xs` now", "pub fn sum(xs: Array[Int, 3]) -> Int { xs[0] }\n", "pub fn sum(xs: Array[Int, 4]) -> Int { xs[0] }\n", "let a: Array[Int, 3] = [1, 2, 3]\n let n = p.sum(a)")
case("fn-array-any", "ok", "", "pub fn sum(xs: Array[Int, 3]) -> Int { xs[0] }\n", "pub fn sum[N](xs: Array[Int, N]) -> Int { xs[0] }\n", "let a: Array[Int, 3] = [1, 2, 3]\n let n = p.sum(a)")
case("fn-deprecated", "ok", "", F, '@deprecated("use put")\n' + F, 'let n = p.get("a")')
case("fn-units", "breaks", "takes `Int[s]` as `t` now, was `Int[ms]`", "pub fn w(t: Int[ms]) -> Int { 1 }\n", "pub fn w(t: Int[s]) -> Int { 1 }\n", "let k = 3ms\n let n = p.w(k)")


def put(d, files):
    for f, text in files.items():
        full = os.path.join(d, f)
        os.makedirs(os.path.dirname(full), exist_ok=True)
        with open(full, "w") as h:
            h.write(text)


def sh(d, *args):
    r = subprocess.run(list(args), cwd=d, env=env, capture_output=True, text=True, timeout=300)
    return r.returncode, r.stdout, r.stderr


def git(d, *args):
    code, out, err = sh(d, "git", "-c", "user.name=t", "-c", "user.email=t@example.com", *args)
    assert code == 0, err
    return out


def run(name):
    kind, says, old, new, use, more = C[name]
    d = os.path.join(tmp, name)
    app, p = os.path.join(d, "app"), os.path.join(d, "p")
    os.makedirs(app)
    body = use if "fn main(" in use else "use p\n%sfn main(root: Root) {\n    %s\n}\n" % ("use json\n" if "json." in use else "", use)
    put(app, {"main.lmn": body, "limen.toml": '[dependencies]\np = { path = "../p"%s }\n' % (", caps = " + more["caps"] if "caps" in more else "")})
    both = more.get("files", {})
    put(p, dict({"p.lmn": old}, **both, **more.get("old_files", {})))
    git(p, "init", "-q", "-b", "main")
    git(p, "add", "-A")
    git(p, "commit", "-q", "-m", "one")
    git(p, "tag", "v1.2.0")
    bad = []
    code, out, err = sh(app, limen, "check", "main.lmn")
    if code != 0:
        bad.append("the program does not check with the old package: " + err)
    git(p, "rm", "-q", "-r", ".")
    put(p, dict({"p.lmn": new}, **both, **more.get("new_files", {})))
    code, out, err = sh(app, limen, "check", "main.lmn")
    if (code != 0) != (kind in ("breaks", "some")):
        bad.append("the program %s with the new package: %s" % ("checks" if code == 0 else "does not check", err))
    code, out, err = sh(p, limen, "compat", "--json")
    if code not in (0, 1):
        return bad + ["compat: " + err]
    got = json.loads(out)
    breaks, some = [c["what"] for c in got["breaks"]], [c["what"] for c in got["some_uses"]]
    if code != (1 if breaks else 0) or got["ok"] != (code == 0):
        bad.append("status %d with %r" % (code, breaks))
    if kind == "ok":
        if breaks or some:
            bad.append("said %r %r" % (breaks, some))
    else:
        where, other = (breaks, []) if kind == "breaks" else (some, breaks)
        if not any(says in w for w in where) or other:
            bad.append("wanted %r, said %r %r" % (says, breaks, some))
    return bad


# Which version it compares with, and what it answers then.
def versions(d):
    bad = []

    def compat(status, says, *args):
        code, out, err = sh(p, limen, "compat", *args)
        if code != status or says not in out + err:
            bad.append("compat %s: status %d, wanted %d and %r in: %s" % (" ".join(args), code, status, says, out + err))

    p = os.path.join(d, "fetch")
    put(p, {"fetch.lmn": F})
    compat(2, "not in a git repository")
    git(p, "init", "-q", "-b", "main")
    git(p, "remote", "add", "origin", "https://example.com/fetch.git")
    git(p, "add", "-A")
    git(p, "commit", "-q", "-m", "one")
    compat(0, "has no version yet")
    git(p, "tag", "v1.2.0")
    compat(0, "v1.2.0 is its first version")
    git(p, "tag", "other")
    put(p, {"fetch.lmn": F.replace("url: Str", "url: Str, tries: Int") + "pub fn put() -> Int { 1 }\n"})
    compat(1, "has to be v2.0.0 or later")
    compat(1, "New: `fetch.put`")
    compat(0, "it is not compatible with v1.2.0", "--to", "v2.0.0")
    compat(1, "v1.3.0 has to be", "--to", "v1.3.0")
    compat(2, "v1.1.0", "--to", "v1.1.0")
    compat(2, "9", "--from", "9")
    compat(2, "--from takes a version", "--from")
    compat(2, "unknown compat option", "--what")
    for tag, warns in (("v1.2.1", True), ("v2.0.0", False)):
        git(p, "commit", "-q", "-a", "--allow-empty", "-m", tag)
        git(p, "tag", tag)
        code, out, err = sh(p, limen, "index", "entry")
        if code != 0 or 'tag = "%s"' % tag not in out or ("`fetch.get` takes a new parameter" in err) != warns:
            bad.append("index entry at %s: %d %s%s" % (tag, code, out, err))
        if warns:
            git(p, "tag", "-d", tag)
    compat(0, "it is not compatible with v1.2.0")
    put(p, {"fetch.lmn": "oops"})
    compat(2, "fetch.lmn")
    return bad


names = [n for n in C if not sys.argv[2:] or any(n.startswith(x) for x in sys.argv[2:])]
failed = 0
with ThreadPoolExecutor(os.cpu_count() or 4) as pool:
    for n, bad in zip(names, pool.map(run, names)):
        for b in bad:
            print("FAIL %s: %s" % (n, b))
        failed += bool(bad)
if not sys.argv[2:]:
    for b in versions(tmp):
        print("FAIL versions: " + b)
        failed += 1
subprocess.run(["rm", "-rf", tmp])
print("%d failures in %d cases" % (failed, len(names)))
sys.exit(1 if failed else 0)
