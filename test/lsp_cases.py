#!/usr/bin/env python3
"""What `limen lsp` answers, question by question: hover, definitions,
completion, quick fixes, symbols, semantic tokens, private fields of
another module, publishes to the files that use a changed module, and lints.
Usage: python3 test/lsp_cases.py LIMEN_EXE"""
import os, sys, tempfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from lsp_client import Server as Client  # noqa: E402

exe = sys.argv[1]
failed = []
count = 0


def ok(name, cond, detail=""):
    global count
    count += 1
    if not cond:
        failed.append(name)
        print("FAIL %s: %s" % (name, detail))


def Server(env=None):
    return Client(exe, env)


def at(text, needle, k, nth=1):
    i = -1
    for _ in range(nth):
        i = text.index(needle, i + 1)
    off = i + k
    line = text.count("\n", 0, off)
    col = off - (text.rfind("\n", 0, off) + 1)
    return line, col


def pos(text, needle, k, nth=1):
    l, c = at(text, needle, k, nth)
    return {"line": l, "character": c}


def tdp(uri, text, needle, k, nth=1):
    return {"textDocument": {"uri": uri}, "position": pos(text, needle, k, nth)}


def codes(msgs, uri=None):
    """For each publish (to uri, if given): its diagnostics' codes."""
    return [[d["code"] for d in m["params"]["diagnostics"]] for m in msgs
            if m.get("method") == "textDocument/publishDiagnostics" and (uri is None or m["params"]["uri"] == uri)]


def last_codes(msgs, uri):
    cs = codes(msgs, uri)
    return cs[-1] if cs else None


def hover_text(r):
    return (r or {}).get("contents", {}).get("value", "")


tmp = tempfile.mkdtemp(prefix="limen-lsp-cases-")
st = Server()
init = st.result("initialize", {})
ok("lsp-initialize", init["capabilities"].get("hoverProvider") is True, init)
ok("lsp-lint-sync", init["capabilities"]["textDocumentSync"].get("save") is True, "the editor is asked to say when a file is saved")
st.send({"jsonrpc": "2.0", "method": "initialized", "params": {}})

uri = "file:///tmp/lsp-test.lmn"
doc = """struct Point { x: Int, y: Int }

fn dist(p: Point) -> Int {
    p.x + p.y
}

fn main(root: Root) {
    let out = root.stdout
    let pt = Point { x: 1, y: 2 }
    let total = dist(pt)
    let n = 3
    n = 4
    print("hi")
    out.print("{total}")
}
"""
ok("lsp-diagnostics", last_codes(st.open(uri, doc), uri) == ["E0205", "E0302"], st)


def hover(needle, k, nth=1, u=uri, text=None):
    return hover_text(st.result("textDocument/hover", tdp(u, text or doc, needle, k, nth)))


for name, needle, want in [("lsp-hover-let", "total = ", "let total: Int"), ("lsp-hover-call", "dist(pt)", "fn dist(p: Point) -> Int"),
                           ("lsp-hover-method", 'print("{', "print(Str) -> ()"), ("lsp-hover-fn", "dist(p", "fn dist(p: Point) -> Int")]:
    h = hover(needle, 0)
    ok(name, h == "```limen\n%s\n```" % want, h)


def definition(needle, k, nth=1):
    r = st.result("textDocument/definition", tdp(uri, doc, needle, k, nth))
    if not r:
        return None
    if isinstance(r, list):
        r = r[0]
    s = r["range"]["start"]
    return s["line"], s["character"]


ok("lsp-def-fn", definition("dist(pt)", 1) == at(doc, "dist(p", 0), "dist")
ok("lsp-def-local", definition("(pt)", 1) == at(doc, "pt = ", 0), "pt")
ok("lsp-def-field", definition("p.x", 2) == at(doc, "x: Int", 0), "field x")
ok("lsp-def-struct", definition("Point {", 1, nth=2) == at(doc, "Point", 0), "Point")
ok("lsp-def-param", definition("p.y", 0) == at(doc, "p: Point", 0), "param p")


def complete(text, needle, k):
    st.change(uri, text)
    r = st.result("textDocument/completion", tdp(uri, text, needle, k))
    items = r["items"] if isinstance(r, dict) else (r or [])
    return [i["label"] for i in items]


def with_line(l):
    return doc.replace('    out.print("{total}")', '    out.print("{total}")\n' + l)


c = complete(with_line("    out.pr"), "    out.pr\n", 10)
ok("lsp-complete-stdout", "print" in c and "write" in c, c)
c = complete(with_line("    pt."), "    pt.", 7)
ok("lsp-complete-fields", "x" in c and "y" in c, c)
c = complete(with_line("    root."), "    root.", 9)
ok("lsp-complete-root", all(x in c for x in ["net", "fs", "stdout"]), c)
c = complete(with_line("    let ys = [1, 2]\n    ys."), "    ys.", 7)
ok("lsp-complete-list", all(x in c for x in ["len", "group_by", "tally"]), c)
c = complete(with_line("    let op = Some(pt)\n    op?."), "    op?.", 8)
ok("lsp-complete-safe", "x" in c and "y" in c and "is_some" not in c, c)
# a distinct type: its own methods and `value`, and its declaration, not
# the functions written for it
distinct = "type Id = distinct Int\n\nfn guest(self: Id) -> Bool {\n    self == 0\n}\n\n" + with_line("    let id: Id = 3\n    id.")
c = complete(distinct, "    id.", 7)
ok("lsp-complete-distinct", sorted(c) == ["guest", "value"], c)
st.change(uri, distinct.replace("    id.\n", "    id.value()\n"))
h = hover("id: Id", 4, text=distinct)
ok("lsp-hover-distinct", h == "```limen\ntype Id = distinct Int\n```", h)
c = complete(with_line("    let q = dist(pt."), "dist(pt.", 8)
ok("lsp-complete-in-a-call", "x" in c and "y" in c, c)
c = complete(doc, "    let n", 4)
ok("lsp-complete-general", all(x in c for x in ["total", "dist", "while"]), c)
c = complete(with_line("    let q = dist("), "    let q = dist(", 17)
ok("lsp-complete-labels", "p:" in c, c)
complete(doc, "    let n", 4)


def code_actions(u, text, needle, k, nth=1):
    p = pos(text, needle, k, nth)
    end = {"line": p["line"], "character": p["character"] + 1}
    return st.result("textDocument/codeAction", {"textDocument": {"uri": u}, "range": {"start": p, "end": end}, "context": {"diagnostics": []}})


def only_edit(actions, u):
    if isinstance(actions, list) and len(actions) == 1:
        es = actions[0].get("edit", {}).get("changes", {}).get(u, [])
        if len(es) == 1:
            return es[0]["newText"]
    return None


acts = code_actions(uri, doc, "n = 4", 0)
ok("lsp-quickfix", only_edit(acts, uri) == "mut ", acts)
syms = st.result("textDocument/documentSymbol", {"textDocument": {"uri": uri}})
ok("lsp-symbols", isinstance(syms, list) and len(syms) == 3, syms)

# ---------- semantic tokens: modules, values, and what holds authority ----------
sem_uri = "file:///tmp/lsp-sem.lmn"
sem_doc = """use text

struct Client {
    net: Net,
    name: Str,
}

enum Shape {
    Dot,
    Box(Int),
}

fn fetch(c: Client, n: Int) -> Str {
    let mut count = n
    count = count + 1
    let label = text.repeat(c.name, count)
    "{text.pad_left(label, 3, " ")}"
}

fn main(root: Root) {
    let out = root.stdout
    let s = Box(2)
    let parts = [1, 2].map(|x| x + 1)
    out.print(fetch(Client { net: root.net, name: "x" }, parts.len()))
}

fn bump(mut m: Int) {
    m = m + 1
}
"""
st.open(sem_uri, sem_doc)
legend = init["capabilities"]["semanticTokensProvider"]["legend"]
sem_types, sem_mods = legend["tokenTypes"], legend["tokenModifiers"]
ok("lsp-semantic-legend", "namespace" in sem_types and "capability" in sem_types and "capability" in sem_mods, sem_types)


def decode(text, data):
    lines = text.split("\n")
    out, line, col = [], 0, 0
    for i in range(0, len(data) - 4, 5):
        dl, dc, n, ty, bits = data[i:i + 5]
        line += dl
        col = col + dc if dl == 0 else dc
        out.append((lines[line][col:col + n], sem_types[ty], [m for j, m in enumerate(sem_mods) if bits & (1 << j)]))
    return out


def tokens(u, text, extra=None):
    r = st.result("textDocument/semanticTokens/" + ("range" if extra else "full"), dict({"textDocument": {"uri": u}}, **(extra or {})))
    return decode(text, (r or {}).get("data", []))


def show(t):
    return t[0] + ":" + t[1] + "".join("." + m for m in t[2])


def sem_cases(prefix, toks, cases):
    for c in cases:
        word, want, nth = (c + (1,))[:3]
        hits = [t for t in toks if t[0] == word]
        got = show(hits[nth - 1]) if len(hits) >= nth else "none"
        ok("%s-%s-%d" % (prefix, word, nth), got == want, "got %s, want %s" % (got, want))


full = tokens(sem_uri, sem_doc)
sem_cases("lsp-semantic", full, [
    ("text", "text:namespace"), ("Client", "Client:struct.declaration.capability"), ("net", "net:property.declaration.capability"),
    ("Net", "Net:capability"), ("name", "name:property.declaration"), ("Shape", "Shape:enum.declaration"), ("Dot", "Dot:enumMember.declaration"),
    ("fetch", "fetch:function.declaration"), ("c", "c:parameter.declaration.readonly.capability"), ("n", "n:parameter.declaration.readonly"),
    ("count", "count:variable.declaration.mutable"), ("count", "count:variable.mutable", 2), ("text", "text:namespace", 2),
    ("repeat", "repeat:function"), ("c", "c:parameter.readonly.capability", 2), ("name", "name:property", 2), ("text", "text:namespace", 3),
    ("pad_left", "pad_left:function"), ("Root", "Root:capability"), ("root", "root:parameter.declaration.readonly.capability"),
    ("out", "out:variable.declaration.readonly.capability"), ("stdout", "stdout:property.capability"), ("s", "s:variable.declaration.readonly"),
    ("Box", "Box:enumMember", 2), ("x", "x:parameter.declaration.readonly"), ("map", "map:method"), ("print", "print:method"),
    ("net", "net:property.capability", 2), ("net", "net:property.capability", 3), ("m", "m:parameter.declaration.mutable"),
    ("m", "m:parameter.mutable", 2)])
rng = tokens(sem_uri, sem_doc, {"range": {"start": {"line": 20, "character": 0}, "end": {"line": 21, "character": 0}}})
ok("lsp-semantic-range", [t[0] for t in rng] == ["out", "root", "stdout"], " ".join(map(show, rng)))

# ---------- bits types ----------
bits_uri = "file:///tmp/lsp-bits.lmn"
bits_doc = """// The flags of a segment.
bits Flags: UInt8 {
    // asks to connect
    syn: Bool at 1,
    ack: Bool at 4,
}

fn main(root: Root) {
    let mut f = Flags.syn | Flags.ack
    f.syn = false
    root.stdout.print("{f.contains(Flags.ack)} {f.to_bits()} {Flags.from_bits(2)}")
}
"""
ok("lsp-bits-clean", codes(st.open(bits_uri, bits_doc), bits_uri) == [[]], "no diagnostics")
h = hover("Flags.syn", 7, u=bits_uri, text=bits_doc)
ok("lsp-hover-flag", h == "```limen\nsyn: Bool at 1\n```\n\nasks to connect", h)
h = hover("f.syn", 3, u=bits_uri, text=bits_doc)
ok("lsp-hover-bits-field", "Bool" in h, h)
h = hover("Flags.from_bits", 8, u=bits_uri, text=bits_doc)
ok("lsp-hover-from-bits", h == "```limen\nfn(UInt8) -> Flags\n```", h)
h = hover("to_bits", 1, u=bits_uri, text=bits_doc)
ok("lsp-hover-to-bits", h == "```limen\nUInt8\n```", h)
r = st.result("textDocument/rename", dict(tdp(bits_uri, bits_doc, "syn: Bool", 0), newName="start"))
ok("lsp-rename-flag", len((r or {}).get("changes", {}).get(bits_uri, [])) == 3, r)

# a name a byte pattern binds, used in a size of the same pattern
frame_doc = "fn f(b: Bytes) -> Int {\n    match b {\n        bytes[len: u8, x: bytes(len - 1), ..] => x.len() + len.to_int(),\n        _ => 0,\n    }\n}\n"
frame_uri = bits_uri.rsplit("/", 1)[0] + "/byte_pattern.lmn"
ok("lsp-byte-pattern", not [d for m in st.open(frame_uri, frame_doc) if m.get("method") == "textDocument/publishDiagnostics" and m["params"]["uri"] == frame_uri for d in m["params"]["diagnostics"]])
r = st.result("textDocument/rename", dict(tdp(frame_uri, frame_doc, "len: u8", 0), newName="size"))
ok("lsp-rename-size", len((r or {}).get("changes", {}).get(frame_uri, [])) == 3, r)
r = st.result("textDocument/documentSymbol", {"textDocument": {"uri": bits_uri}})
ok("lsp-bits-symbols", [x["name"] for x in r] == ["Flags", "main"], r)
bits_toks = tokens(bits_uri, bits_doc)
sem_cases("lsp-semantic-bits", bits_toks, [("Flags", "Flags:struct.declaration"), ("syn", "syn:property.declaration"), ("syn", "syn:property", 3)])

# ---------- structs made from another ----------
made_uri = "file:///tmp/lsp-made.lmn"
made_doc = """// A thing to do.
pub struct Todo {
    pub id: Int,
    // what to do
    pub title: Str,
}

// one to add
pub type NewTodo = Todo without id
type Patch = optional Todo only title

fn add(new: NewTodo, p: Patch) -> Todo {
    let t = Todo { id: 1, ..new }
    let u = NewTodo { title: new.title }
    { t with title: u.title, ..p }
}
"""
ok("lsp-made-clean", codes(st.open(made_uri, made_doc), made_uri) == [[]], "no diagnostics")
h = hover("NewTodo =", 2, u=made_uri, text=made_doc)
ok("lsp-hover-made", "type NewTodo = Todo without id" in h and "one to add" in h, h)
h = hover("new.title", 5, u=made_uri, text=made_doc)
ok("lsp-hover-made-field", "Str" in h, h)
r = st.result("textDocument/rename", dict(tdp(made_uri, made_doc, "title: Str", 0), newName="name"))
ok("lsp-rename-made-field", len((r or {}).get("changes", {}).get(made_uri, [])) == 6, r)
r = st.result("textDocument/rename", dict(tdp(made_uri, made_doc, "Todo without", 0), newName="Task"))
ok("lsp-rename-made-source", len((r or {}).get("changes", {}).get(made_uri, [])) == 5, r)
r = st.result("textDocument/definition", tdp(made_uri, made_doc, "title: new", 0))
ok("lsp-definition-made-field", "4" in str(r), r)
made_toks = tokens(made_uri, made_doc)
sem_cases("lsp-semantic-made", made_toks, [("NewTodo", "NewTodo:struct.declaration"), ("title", "title:property", 2)])
c = complete(made_doc.replace("    let u", "    new.\n    let u"), "    new.", 8)
ok("lsp-complete-made", "title" in c and "id" not in c, c)

# ---------- devices ----------
dev_uri = "file:///tmp/lsp-devices.lmn"
dev_doc = """// Sends bytes.
device Uart {
    // the next byte
    data: UInt32 at 0x00,
    state: read UInt32 at 0x04,
}

chip Demo {
    uart0: Uart at 0x4007_0000,
}

fn put(u: Uart, b: UInt32) {
    while u.state.read() == 1 {}
    u.data.write(b)
}

fn main(root: Root) {
    if platform.os == Bare {
        put(root.chip.uart0, 65)
    }
}

test "puts" (u: virtual Uart) {
    put(u, 1)
}
"""
ok("lsp-devices-clean", codes(st.open(dev_uri, dev_doc), dev_uri) == [[]], "no diagnostics")
h = hover("u.data", 3, u=dev_uri, text=dev_doc)
ok("lsp-hover-register", "mmio.Reg[UInt32]" in h or "data: UInt32 at 0x00" in h, h)
r = st.result("textDocument/rename", dict(tdp(dev_uri, dev_doc, "data: UInt32", 0), newName="byte"))
ok("lsp-rename-register", len((r or {}).get("changes", {}).get(dev_uri, [])) == 2, r)
r = st.result("textDocument/documentSymbol", {"textDocument": {"uri": dev_uri}})
ok("lsp-devices-symbols", [x["name"] for x in r] == ["Uart", "Demo", "put", "main", "test \"puts\""], r)
r = st.result("textDocument/completion", tdp(dev_uri, dev_doc, "u.data.write", 7))
ok("lsp-complete-register", {"read", "write", "update"} <= {x["label"] for x in (r if isinstance(r, list) else (r or {}).get("items", []))}, r)
r = st.result("textDocument/completion", tdp(bits_uri, bits_doc, "f.contains", 2))
c = [i["label"] for i in (r["items"] if isinstance(r, dict) else (r or []))]
ok("lsp-complete-bits", all(x in c for x in ["syn", "ack", "to_bits", "contains"]) and not any("$" in x for x in c), c)

# ---------- mut parameters ----------
mut_uri = "file:///tmp/lsp-mut.lmn"
mut_doc = 'fn bump(mut n: Int) {\n    n = n + 1\n}\n\nfn main(root: Root) {\n    let mut k = 0\n    bump(k)\n    root.stdout.print("{k}")\n}\n'
st.open(mut_uri, mut_doc)
h = hover("bump(k)", 0, u=mut_uri, text=mut_doc)
ok("lsp-hover-mut", h == "```limen\nfn bump(mut n: Int)\n```", h)
h = hover("n: Int", 0, u=mut_uri, text=mut_doc)
ok("lsp-hover-mut-param", h == "```limen\nmut n: Int\n```", h)
acts = code_actions(mut_uri, mut_doc, "k)", 0)
ok("lsp-quickfix-mut", only_edit(acts, mut_uri) == "mut ", acts)

every_uri = "file:///tmp/lsp-mut-every.lmn"
every_doc = """interface Sink {
    fn write(mut self, s: Str)
    fn count(self, mut n: Int) -> Int
}

foreign "c" {
    fn frexp(x: Float, mut exp: Int32) -> Float
}

fn apply(f: fn(mut Int), mut k: Int) {
    f(mut k)
}

fn main(root: Root) {
    let mut k = 0
    apply(|mut a: Int| {
        a = a + 1
    }, mut k)
    let mut e: Int32 = 0
    let m = frexp(root.foreign, 8.0, mut e)
}
"""
st.open(every_uri, every_doc)
for name, sub, want in [("mut-self", "write(mut", "fn write(mut self, s: Str)"), ("iface-param", "count(self", "fn count(self, mut n: Int) -> Int"),
                        ("iface-param-name", "n: Int) ->", "mut n: Int"), ("fn-type", "apply(|", "fn apply(f: fn(mut Int), mut k: Int)"),
                        ("fn-value", "f(mut k)", "fn(mut Int) -> ()"), ("closure-param", "a: Int|", "mut a: Int"),
                        ("foreign", "frexp(root", "fn frexp(x: Float, mut exp: Int32) -> Float")]:
    h = hover(sub, 0, u=every_uri, text=every_doc)
    ok("lsp-hover-every-" + name, h == "```limen\n%s\n```" % want, h)
sem_cases("lsp-semantic-every", tokens(every_uri, every_doc), [
    ("s", "s:parameter.declaration.readonly"), ("n", "n:parameter.declaration.mutable"), ("a", "a:parameter.declaration.mutable"),
    ("a", "a:parameter.mutable", 2)])

# ---------- field attributes in hovers ----------
key_uri = "file:///tmp/lsp-field-key.lmn"
key_doc = 'struct Config {\n    @key("current-context") current_context: Str,\n}\n\nfn main(root: Root) {\n    let c = Config { current_context: "a" }\n    root.stdout.print(c.current_context)\n}\n'
st.open(key_uri, key_doc)
h = hover("current_context: Str", 0, u=key_uri, text=key_doc)
ok("lsp-hover-field-key", h == '```limen\ncurrent_context: Str @key("current-context")\n```', h)
attr_uri = "file:///tmp/lsp-field-attr.lmn"
attr_doc = 'struct Config {\n    @key("current-context") @deprecated("use ctx") current_context: Str,\n}\n\n@deprecated("use g")\nfn f() {}\n\nfn main(root: Root) {\n    let c = Config { current_context: "a" }\n    root.stdout.print(c.current_context)\n}\n'
st.open(attr_uri, attr_doc)
h = hover("current_context: Str", 0, u=attr_uri, text=attr_doc)
ok("lsp-hover-field-attr", h == '```limen\ncurrent_context: Str @key("current-context") @deprecated("use ctx")\n```', h)
h = hover("f() {}", 0, u=attr_uri, text=attr_doc)
ok("lsp-hover-fn-deprecated", '@deprecated("use g")\nfn f' in h, h)
# ---------- positions count UTF-16 code units, as LSP has it ----------
wide_uri = "file:///tmp/lsp-wide.lmn"
wide_doc = 'fn main(root: Root) {\n    let s = "é😀" + "x"\n    let total = s.len()\n    root.stdout.print("é😀{total}")\n}\n'
st.open(wide_uri, wide_doc)
# `total` after "é😀{: é is 1 unit, 😀 is 2
line = wide_doc.split("\n")[3]
ch = len(line[:line.index("{total}") + 1].encode("utf-16-le")) // 2
h = hover_text(st.result("textDocument/hover", {"textDocument": {"uri": wide_uri}, "position": {"line": 3, "character": ch}}))
ok("lsp-utf16-hover", h == "```limen\nInt\n```", h)
toks = st.result("textDocument/semanticTokens/full", {"textDocument": {"uri": wide_uri}})["data"]
# the last token on line 3 is `total`, at that column, 5 units long
starts, line_no, col = [], 0, 0
for i in range(0, len(toks) - 4, 5):
    line_no += toks[i]
    col = col + toks[i + 1] if toks[i] == 0 else toks[i + 1]
    starts.append((line_no, col, toks[i + 2]))
ok("lsp-utf16-tokens", (3, ch, 5) in starts, starts)
ok("lsp-unknown-method", "error" in st.ask("workspace/symbol", {})[0], "error")
st.close()

# ---------- embedded structs: the server sees through promotion ----------
embed_base = 'struct Person {\n    name: Str,\n}\n\nfn greet(self: Person) -> Str {\n    "hi, {self.name}"\n}\n\nfn hello(self: Person, to: Str) -> Str {\n    "{self.name} says hello to {to}"\n}\n\n// calls greet on a Person: there is no overriding, so an outer struct\'s\n// greet is never picked here\nfn intro(self: Person) -> Str {\n    "intro: " + self.greet()\n}\n\nstruct User {\n    Person,\n    email: Str,\n}\n\nstruct Admin {\n    User,\n    level: Int,\n}\n\nfn greet(self: Admin) -> Str {\n    "admin {self.name} (level {self.level})"\n}\n'
euri = "file:///tmp/lsp-embed.lmn"
edoc = embed_base + """
fn main(root: Root) {
    let a = Admin { User: User { Person: Person { name: "ana" }, email: "a@x" }, level: 3 }
    root.stdout.print(a.hello(a.name))
}
"""
st = Server()
st.result("initialize", {})
st.open(euri, edoc)


def edef(needle, k):
    r = st.result("textDocument/definition", tdp(euri, edoc, needle, k))
    r = r[0] if isinstance(r, list) and r else r
    return (r["range"]["start"]["line"], r["range"]["start"]["character"]) if r else None


ok("embed-lsp-def-method", edef("a.hello(", 3) == at(edoc, "hello(self", 0), "hello")
ok("embed-lsp-def-field", edef("a.name)", 3) == at(edoc, "name: Str", 0), "name")
h = hover_text(st.result("textDocument/hover", tdp(euri, edoc, "a.hello(", 3)))
ok("embed-lsp-hover-method", "fn hello(self: Person, to: Str) -> Str" in h, h)
etext = edoc.replace("    root.stdout.print(a.hello(a.name))", "    root.stdout.print(a.hello(a.name))\n    a.")
st.change(euri, etext)
r = st.result("textDocument/completion", tdp(euri, etext, "    a.\n", 6))
ec = [i["label"] for i in (r["items"] if isinstance(r, dict) else r or [])]
ok("embed-lsp-complete", all(x in ec for x in ["User", "level", "email", "name", "greet", "hello", "intro"]), ec)
st.close()


def write(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        f.write(text)


# ---------- private fields of another module ----------
d = os.path.join(tmp, "private")
main_src = "use bank\n\nstruct Own {\n    note: Str,\n    bank.Account,\n}\n\nfn f(a: bank.Account, o: Own) {\n    let x = a.cents\n    let y = o.note\n}\n\nfn main(root: Root) {}\n"
bank_src = "pub struct Person {\n    pub age: Int,\n}\n\npub fn birthday(self: Person) -> Int {\n    self.age + 1\n}\n\npub struct Account {\n    pub owner: Str,\n    cents: Int,\n    Person,\n    ..\n}\n"
write(d + "/main.lmn", main_src)
write(d + "/bank.lmn", bank_src)
st = Server()
st.result("initialize", {})
muri, buri = "file://" + d + "/main.lmn", "file://" + d + "/bank.lmn"
st.open(muri, main_src)
st.open(buri, bank_src)


def labels(sub, k):
    r = st.result("textDocument/completion", tdp(muri, main_src, sub, k))
    items = r["items"] if isinstance(r, dict) else (r or [])
    return sorted(set(i["label"] for i in items))


l = labels("a.cents", 2)
ok("lsp-private-complete", "owner" in l and not any(x in l for x in ["cents", "Person", "age", "birthday"]), l)
l = labels("o.note", 2)
ok("lsp-private-complete-own", "note" in l and "owner" in l and "cents" not in l, l)
h = hover_text(st.result("textDocument/hover", tdp(muri, main_src, "bank.Account, o", 6)))
ok("lsp-private-hover", h == "```limen\npub struct Account {\n    pub owner: Str,\n    // private fields\n    ..\n}\n```", h)
p = pos(main_src, "cents", 1)
a = st.result("textDocument/codeAction", {"textDocument": {"uri": muri}, "range": {"start": p, "end": p}, "context": {"diagnostics": []}})
fix = isinstance(a, list) and len(a) == 1 and a[0]["title"] == "mark `cents` `pub`" and list(a[0]["edit"]["changes"].keys()) == [buri]
if fix:
    e = a[0]["edit"]["changes"][buri]
    fix = len(e) == 1 and e[0]["range"]["start"]["line"] == 10 and e[0]["newText"] == "pub "
ok("lsp-private-fix", fix, a)
st.close()

# ---------- a route's path, and a handler in another module ----------
d = os.path.join(tmp, "routes")
pages_src = 'use http\n\npub fn show(r: http.Request, p: http.Params) -> http.Response {\n    http.text(200, p.get("ide") ?? "")\n}\n'
main_src = 'use http\nuse pages\n\nfn main(root: Root) {\n    let rs = [http.on("GET /a/:id", |r, p| http.text(200, p.get("idd") ?? "")), http.on("GET /b/:id", pages.show)]\n    root.stdout.print("{rs.len()}")\n}\n'
write(d + "/main.lmn", main_src)
write(d + "/pages.lmn", pages_src)
st = Server()
st.result("initialize", {})
muri = "file://" + d + "/main.lmn"
got = last_codes(st.open(muri, main_src), muri)
ok("lsp-route-names", got == ["E0185"], got)
a = st.result("textDocument/codeAction", {"textDocument": {"uri": muri}, "range": {"start": pos(main_src, '"idd"', 1), "end": pos(main_src, '"idd"', 1)}, "context": {"diagnostics": []}})
ok("lsp-route-names-fix", isinstance(a, list) and [x["title"] for x in a] == ["read `id`"], a)
st.close()

# ---------- a change to a module: the open files that use it hear of it ----------
d = os.path.join(tmp, "dependents")
main_src = 'use util\n\nfn main(root: Root) {\n    root.stdout.print("{util.twice(2)}")\n}\n'
util_src = "pub fn twice(n: Int) -> Int {\n    n * 2\n}\n"
write(d + "/main.lmn", main_src)
write(d + "/util.lmn", util_src)
st = Server()
st.result("initialize", {})
muri, uuri = "file://" + d + "/main.lmn", "file://" + d + "/util.lmn"
st.open(muri, main_src)
st.change(muri, main_src + "\n")
p1 = st.open(uuri, "pub fn twice(n: Int) -> Int {\n    n * true\n}\n")
ok("lsp-cache-stale", last_codes(p1, uuri) not in (None, []) and last_codes(p1, muri) is not None, p1)
p2 = st.change(uuri, "pub fn twice(n: Int, m: Int) -> Int {\n    n * m\n}\n")
p3 = st.change(uuri, util_src)
ok("lsp-publish-dependents", last_codes(p2, uuri) == [] and last_codes(p2, muri) not in (None, []) and last_codes(p3, muri) == [], (p2, p3))
st.change(muri, main_src)
p4 = st.change(muri, main_src.replace("util.twice(2)", "util.twice(3)"))
ok("lsp-incremental-body", last_codes(p4, muri) == [], p4)
p5 = st.change(muri, main_src.replace("util.twice(2)", "util.twice(true)"))
p6 = st.change(muri, main_src)
ok("lsp-incremental-error", last_codes(p5, muri) not in (None, []) and last_codes(p6, muri) == [], (p5, p6))
p7 = st.change(uuri, 'pub fn twice(n: Int) -> Str {\n    "{n * 2}"\n}\n')
ok("lsp-incremental-declaration", last_codes(p7, uuri) == [], p7)
st.close()

# ---------- lints: of a saved file, after the checker's diagnostics, withdrawn by an edit ----------
d = os.path.join(tmp, "lint")
lint_path = d + "/main.lmn"
lint_uri = "file://" + lint_path
lint_doc = 'fn main(root: Root) {\n    let spare = 1\n    root.stdout.print("x")\n}\n'
write(lint_path, lint_doc)
st = Server()
st.result("initialize", {})
said = st.open(lint_uri, lint_doc, settle=True)
cs = codes(said, lint_uri)
ok("lsp-lint-open", cs[:1] == [[]], "the checker's diagnostics come first, without lints: %s" % cs)
ok("lsp-lint-published", cs[1:] == [["L0001"]], said)
lint_pub = [m for m in said if m.get("method") == "textDocument/publishDiagnostics"][-1]["params"]["diagnostics"]
ok("lsp-lint-severity", len(lint_pub) == 1 and lint_pub[0]["severity"] == 2 and lint_pub[0]["range"]["start"] == {"line": 1, "character": 8}, lint_pub)
st.tell("textDocument/didSave", {"textDocument": {"uri": lint_uri}})
again = st.tell("limen/nothing", {}, settle=True)
ok("lsp-lint-same", codes(again, lint_uri) == [], "the same lints are not published twice: %s" % again)
acts = st.result("textDocument/codeAction", {"textDocument": {"uri": lint_uri}, "range": {"start": {"line": 1, "character": 8}, "end": {"line": 1, "character": 9}}, "context": {"diagnostics": []}})
ok("lsp-lint-quickfix", isinstance(acts, list) and len(acts) == 1 and acts[0]["title"] == "name it `_spare`, or remove it" and only_edit(acts, lint_uri) == "_spare", acts)
edited = lint_doc + "// more\n"
said = st.change(lint_uri, edited, settle=True)
ok("lsp-lint-edit", codes(said, lint_uri) == [[]], "withdrawn, and what is not saved is not linted: %s" % said)
write(lint_path, edited)
said = st.tell("textDocument/didSave", {"textDocument": {"uri": lint_uri}}, settle=True)
ok("lsp-lint-saved", codes(said, lint_uri) == [["L0001"]], "saved: linted again: %s" % said)
broken = 'fn main(root: Root) {\n    let spare: Int = "no"\n}\n'
write(lint_path, broken)
said = st.change(lint_uri, broken, settle=True)
ok("lsp-lint-broken", codes(said, lint_uri) == [["E0201"]], "a program that does not check is not linted: %s" % said)
st.close()


def foreign(dirpath, env=None):
    p = os.path.join(dirpath, "lint_test_%d.lmn" % os.getpid())
    write(p, lint_doc)
    s = Server(env)
    s.result("initialize", {})
    said = s.open("file://" + p, lint_doc, settle=True)
    s.close()
    os.remove(p)
    return codes(said) == [[]], said


tmpdir = os.environ.get("TMPDIR") or "/tmp"
quiet, said = foreign(os.path.join(tmpdir, "limen-std"))
ok("lsp-lint-std", quiet, "a standard library file is not linted: %s" % said)
cache = os.path.join(d, "cache")
quiet, said = foreign(cache, dict(os.environ, LIMEN_CACHE=cache))
ok("lsp-lint-dependency", quiet, "a dependency's file is not linted: %s" % said)

# a unit of measure: found and renamed in types, literals and conversions
units_path = os.path.join(d, "units.lmn")
units_src = """// one core
unit core

fn main(root: Root) {
    let a: Int[core] = 3core
    root.stdout.print("{a.to(core)} {4.with_unit(core)}")
}
"""
write(units_path, units_src)
units_uri = "file://" + units_path
st = Server()
st.result("initialize", {})
st.open(units_uri, units_src)
at_core = {"textDocument": {"uri": units_uri}, "position": {"line": 1, "character": 6}}
r = st.result("textDocument/hover", at_core)
ok("lsp-unit-hover", "unit core" in str(r) and "one core" in str(r), r)
r = st.result("textDocument/rename", dict(at_core, newName="cpu"))
places = sorted((e["range"]["start"]["line"], e["range"]["start"]["character"]) for e in r["changes"][units_uri])
ok("lsp-unit-rename", places == [(1, 5), (4, 15), (4, 24), (5, 29), (5, 49)], places)
st.close()

# error sets: a name that takes the rest of one has the errors left, and a
# type's name in a pattern is a use of the type
sets_src = """struct ParseError { line: Int }

fn message(self: ParseError) -> Str { "bad" }

type LoadError = IoError | ParseError

fn load(n: Int) -> Result[Int, LoadError] {
    if n == 0 { Err(ParseError { line: 1 }) } else { Ok(n) }
}

fn less(n: Int) -> Result[Int, IoError | Str] {
    match load(n) {
        Ok(k) => Ok(k),
        Err(ParseError(p)) => Err(p.message()),
        Err(other) => Err(other),
    }
}

fn main(root: Root) {
    let r = load(2)
    root.stdout.print("{less(1)} {r}")
}
"""
sets_uri = "file:///tmp/error-sets.lmn"
st = Server()
st.result("initialize", {})
ok("lsp-error-set-checks", last_codes(st.open(sets_uri, sets_src), sets_uri) == [], st)


def sets_ask(what, needle, k, **more):
    return st.result("textDocument/" + what, dict(tdp(sets_uri, sets_src, needle, k), **more))


for name, needle, want in [("rest", "other)", "let other: IoError"), ("result", "r = load", "let r: Result[Int, IoError | ParseError]"),
                           ("alias", "LoadError]", "type LoadError = IoError | ParseError")]:
    h = hover_text(sets_ask("hover", needle, 0))
    ok("lsp-error-set-hover-" + name, h == "```limen\n%s\n```" % want, h)
r = sets_ask("rename", "ParseError(p)", 1, newName="Bad")
places = sorted((e["range"]["start"]["line"], e["range"]["start"]["character"]) for e in r["changes"][sets_uri])
ok("lsp-error-set-rename", places == [(0, 7), (2, 17), (4, 27), (7, 20), (13, 12)], places)
# parameter hints: the signature of the call the cursor is in, and which
# parameter it is at (| marks the cursor)
help_doc = """use http
use json

struct Shape {
    w: Int,
}

fn area(self: Shape, scale: Int, unit: Str = ", (") -> Int {
    self.w * scale
}

fn join[T](xs: List[T], f: fn(T, T) -> T, start: T) -> T {
    xs.fold(start, f)
}

fn main(root: Root) {
    let s = Shape { w: 2 }
    let double = |n: Int| n * 2
    LINE
    root.stdout.print("end")
}
"""
hdir = tempfile.mkdtemp(dir=tmp)
huri = "file://" + hdir + "/help.lmn"
st.open(huri, help_doc.replace("LINE", "let z = 1"))


def signature(line):
    """(the signature, the parameter the cursor is at)"""
    text = help_doc.replace("LINE", line)
    off = text.index("|", text.index("let double") + 25) if line.count("|") == 1 else text.index("^")
    text = text[:off] + text[off + 1:]
    st.change(huri, text)
    before = text[:off]
    r = st.result("textDocument/signatureHelp", {"textDocument": {"uri": huri}, "position": {"line": before.count("\n"), "character": off - before.rfind("\n") - 1}})
    if not r:
        return None
    sig = r["signatures"][0]
    ps = [sig["label"][a:b] for a, b in (p["label"] for p in sig["parameters"])]
    k = r["activeParameter"]
    return sig["label"], ps[k] if k < len(ps) else None


AREA = 'fn area(self: Shape, scale: Int, unit: Str = ", (") -> Int'
JOIN = "fn join[T](xs: List[T], f: fn(T, T) -> T, start: T) -> T"
for name, line, want in [
    ("method", "s.area(|)", (AREA, "scale: Int")),
    ("method-open", "s.area(|", (AREA, "scale: Int")),
    ("method-second", "s.area(3, |", (AREA, 'unit: Str = ", ("')),
    ("in-a-string", 's.area(3, "a, (|', (AREA, 'unit: Str = ", ("')),
    ("in-a-call", "let y = double(s.area(|", (AREA, "scale: Int")),
    ("in-an-if", "if s.area(|", (AREA, "scale: Int")),
    ("named", 's.area(unit: "m|", scale: 1)', (AREA, 'unit: Str = ", ("')),
    ("past-the-last", "s.area(1, \"m\", |", (AREA, None)),
    ("fn", "join(|)", (JOIN, "xs: List[T]")),
    ("fn-open", "let j = join([1, 2], |", (JOIN, "f: fn(T, T) -> T")),
    ("fn-in-a-list", "join([1, |2], |a, b| a, 0)".replace("|2", "^2"), (JOIN, "xs: List[T]")),
    ("fn-after-a-closure", "join([1, 2], |a, b| a + b, ^", (JOIN, "start: T")),
    ("lines", "join(\n        [1, 2],\n        |", (JOIN, "f: fn(T, T) -> T")),
    ("lines-closed", "join(\n        [1, 2],\n        |\n    )", (JOIN, "f: fn(T, T) -> T")),
    ("method-lines", "s.area(\n        3,\n        |", (AREA, 'unit: Str = ", ("')),
    ("method-lines-closed", "s.area(\n        3 +,\n        |\n    )", (AREA, 'unit: Str = ", ("')),
    ("closure", "double(|", ("double(Int) -> Int", "Int")),
    ("builtin", 'root.stdout.print(|', ("print(Str) -> ()", "Str")),
    ("not-a-call", "let q = (1, |", None),
    ("in-a-block", "join([1, 2], |a, b| { ^ }, 0)", None),
]:
    got = signature(line)
    ok("lsp-help-" + name, got == want, got)
got = signature("http.text(200, |")
ok("lsp-help-module", got is not None and got[0].startswith("pub fn text(") and got[1] == "body: Str", got)

st.close()

st = Server()
st.result("initialize", {})
r, _ = st.ask("shutdown", None)
ok("lsp-shutdown", "result" in r and "error" not in r, r)
st.send({"jsonrpc": "2.0", "method": "exit"})
ok("lsp-exit", st.p.wait(10) == 0, "exit after shutdown is 0")

print("lsp cases: %d checks, %d failed" % (count, len(failed)))
sys.exit(1 if failed else 0)
