#!/usr/bin/env python3
"""Compare two language servers over stdio: the OCaml one (`limen-lsp lsp`)
and the one written in Limen (`limen lsp` of the compiler written in Limen). Each opens
the same documents and is asked the same things: hover, definition,
references and prepareRename at every identifier, completion after every
dot and in every call, symbols, semantic tokens and quick fixes. Every
answer must be the same, but for completion, where the labels are
compared as sets (the OCaml server lists a type's methods in hash order).
Usage: python3 test/lsp_diff.py OCAML_EXE LIMEN_EXE [-v]"""
import json, os, re, subprocess, sys, tempfile

ocaml_exe, limen_exe = sys.argv[1], sys.argv[2]
verbose = "-v" in sys.argv


class Server:
    def __init__(self, exe, env):
        self.p = subprocess.Popen([exe, "lsp"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, env=env)
        self.id = 0

    def send(self, msg):
        body = json.dumps(msg).encode()
        self.p.stdin.write(b"Content-Length: %d\r\n\r\n" % len(body) + body)
        self.p.stdin.flush()

    def recv(self):
        length = None
        while True:
            line = self.p.stdout.readline().decode().strip()
            if not line:
                break
            k, v = line.split(":", 1)
            if k.lower() == "content-length":
                length = int(v)
        return json.loads(self.p.stdout.read(length))

    def note(self, method, params):
        """Send a notification; take what it publishes, up to a request's answer."""
        self.send({"jsonrpc": "2.0", "method": method, "params": params})
        return self.request("$/sync", {})[:-1]

    def request(self, method, params):
        """Every message up to and including the answer to this request."""
        self.id += 1
        self.send({"jsonrpc": "2.0", "id": self.id, "method": method, "params": params})
        out = []
        while True:
            m = self.recv()
            out.append(m)
            if m.get("id") == self.id:
                return out

    def close(self):
        self.request("shutdown", None)
        self.send({"jsonrpc": "2.0", "method": "exit"})
        return self.p.wait(timeout=10)


base = dict(os.environ)
base.pop("LIMEN_BIN", None)
ocaml = Server(ocaml_exe, dict(base, LIMEN_COMPILER="ocaml"))
limen = Server(limen_exe, base)
failures = []
checked = [0]
shown_ocaml, shown_limen = {}, {}


def strip_ids(msgs):
    for m in msgs:
        m.pop("id", None)
        # the OCaml server cannot answer $/sync, the other one says so too
        if "error" in m and "$/sync" in m["error"].get("message", ""):
            m["error"]["message"] = "$/sync"
    return msgs


def normal(method, msgs, shown):
    # lints: the OCaml server has them from a `limen lint` it runs, which
    # it is not given here
    # (the server written in Limen publishes them after the diagnostics,
    # when no message is waiting, so with the next answer: a publish that
    # says nothing new about its file once they are left out is dropped)
    kept = []
    for m in msgs:
        if m.get("method") == "textDocument/publishDiagnostics":
            ds = [x for x in m["params"]["diagnostics"] if not x["code"].startswith("L")]
            m["params"]["diagnostics"] = ds
            if shown.get(m["params"]["uri"]) == ds:
                continue
            shown[m["params"]["uri"]] = ds
        kept.append(m)
    msgs[:] = kept
    if method == "textDocument/codeAction":
        for m in msgs:
            if isinstance(m.get("result"), list):
                m["result"] = [a for a in m["result"] if not any(x["code"].startswith("L") for x in a.get("diagnostics", []))]
    if method == "textDocument/completion":
        for m in msgs:
            if isinstance(m.get("result"), list):
                m["result"] = sorted({i["label"] for i in m["result"]})
    return msgs


def both(what, method, params, note=False):
    checked[0] += 1
    try:
        if note:
            a, b = ocaml.note(method, params), limen.note(method, params)
        else:
            a, b = ocaml.request(method, params), limen.request(method, params)
    except Exception as e:
        print(f"lsp diff: a server stopped answering at {what}: {e}")
        sys.exit(1)
    a, b = normal(method, strip_ids(a), shown_ocaml), normal(method, strip_ids(b), shown_limen)
    if a != b:
        failures.append((what, a, b))
        if verbose:
            print("DIFF", what, "\n  ocaml:", json.dumps(a)[:1500], "\n  limen:", json.dumps(b)[:1500])
    return a


def tdp(uri, line, ch):
    return {"textDocument": {"uri": uri}, "position": {"line": line, "character": ch}}


def positions(text):
    """(line, character, offset) of the start and the middle of each word."""
    out = []
    for m in re.finditer(r"[A-Za-z_][A-Za-z0-9_]*", text):
        for off in sorted({m.start(), (m.start() + m.end()) // 2}):
            line = text.count("\n", 0, off)
            col = off - (text.rfind("\n", 0, off) + 1)
            out.append((line, col, off))
    return out


def pos_of(text, off):
    return text.count("\n", 0, off), off - (text.rfind("\n", 0, off) + 1)


def survey(uri, text, name, hovers=True):
    for (l, c, off) in positions(text):
        word = re.match(r"[A-Za-z0-9_]*", text[off:]).group(0)
        for m in (["hover"] if hovers else []) + ["definition", "references", "prepareRename"]:
            both(f"{name} {m} {l}:{c} {word}", "textDocument/" + m, tdp(uri, l, c))
    both(f"{name} symbols", "textDocument/documentSymbol", {"textDocument": {"uri": uri}})
    both(f"{name} tokens", "textDocument/semanticTokens/full", {"textDocument": {"uri": uri}})
    n = text.count("\n")
    both(f"{name} actions", "textDocument/codeAction", {"textDocument": {"uri": uri}, "range": {"start": {"line": 0, "character": 0}, "end": {"line": n, "character": 0}}, "context": {"diagnostics": []}})
    both(f"{name} tokens range", "textDocument/semanticTokens/range", {"textDocument": {"uri": uri}, "range": {"start": {"line": 1, "character": 0}, "end": {"line": max(1, n // 2), "character": 0}}})


def open_doc(uri, text, name):
    both(f"{name} open", "textDocument/didOpen", {"textDocument": {"uri": uri, "languageId": "limen", "version": 1, "text": text}}, note=True)


def change(uri, text, name):
    both(f"{name} change", "textDocument/didChange", {"textDocument": {"uri": uri}, "contentChanges": [{"text": text}]}, note=True)


def completions(uri, text, name):
    """After each dot and each `(`, and at the start of each line of a body."""
    for m in re.finditer(r"[.(]", text):
        l, c = pos_of(text, m.end())
        both(f"{name} completion {l}:{c}", "textDocument/completion", tdp(uri, l, c))


def renames(uri, text, name, new="renamed"):
    seen = set()
    for (l, c, off) in positions(text):
        word = re.match(r"[A-Za-z0-9_]*", text[off:]).group(0)
        if word in seen:
            continue
        seen.add(word)
        both(f"{name} rename {l}:{c} {word}", "textDocument/rename", dict(tdp(uri, l, c), newName=new if word[0].islower() else "Renamed"))


both("initialize", "initialize", {})
both("initialized", "initialized", {}, note=True)

d = tempfile.mkdtemp(prefix="limen-lsp-diff-")


def put(name, text):
    path = os.path.join(d, name)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        f.write(text)
    return "file://" + path


# ---------- one file, with errors and a quick fix ----------
doc1 = """struct Point { x: Int, y: Int }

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
u1 = put("one.lmn", doc1)
open_doc(u1, doc1, "one")
survey(u1, doc1, "one")
completions(u1, doc1, "one")
for extra in ["    out.pr", "    pt.", "    root.", "    let ys = [1, 2]\n    ys.", "    let op = Some(pt)\n    op?.", "    let q = dist("]:
    t = doc1.replace('    out.print("{total}")', '    out.print("{total}")\n' + extra)
    change(u1, t, "one+")
    l, c = pos_of(t, t.index(extra) + len(extra))
    both(f"one completion after {extra.strip()!r}", "textDocument/completion", tdp(u1, l, c))
change(u1, doc1, "one")

# ---------- semantic tokens: modules, values, authority ----------
sem = """use text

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

interface Sink {
    fn put(mut self, line: Str) -> Int
}

type Port = Int where 1..=65535

// Doubles it.
fn twice(n: Int) -> Int {
    n * 2
}

test "twice" {
    assert_eq(twice(2), 4)
}
"""
u2 = put("sem.lmn", sem)
open_doc(u2, sem, "sem")
survey(u2, sem, "sem")
completions(u2, sem, "sem")
renames(u2, sem, "sem")

# (no hovers in programs of several modules: the OCaml server's hover reads
# every module's spans from the open file's text, and stops when one is
# past its end)

# ---------- two modules: definitions, references and rename across them ----------
geom = """// Geometry.

// A point.
pub struct Point {
    pub x: Int,
    pub y: Int,
}

// Sum of the coordinates.
pub fn total(self: Point) -> Int {
    self.x + self.y
}

pub fn origin() -> Point {
    Point { x: 0, y: 0 }
}

pub enum Dir {
    North,
    South(Int),
}
"""
main = """use geom
use json

fn helper(n: Int) -> Int {
    let x = n + 1
    x * 2
}

fn main(root: Root) {
    let p = geom.origin()
    let t = p.total()
    let d = geom.South(2)
    let v = json.parse("1")
    match d {
        geom.North => root.stdout.print("n"),
        geom.South(k) => root.stdout.print("{k + t + helper(p.x)}"),
    }
}
"""
ug = put("proj/geom.lmn", geom)
um = put("proj/main.lmn", main)
open_doc(um, main, "main")
survey(um, main, "main", hovers=False)
completions(um, main, "main")
renames(um, main, "main")
open_doc(ug, geom, "geom")
survey(ug, geom, "geom", hovers=False)
renames(ug, geom, "geom")
# an edit to geom that main sees before it is saved
g2 = geom.replace("pub fn origin() -> Point {", "pub fn origin(z: Int) -> Point {")
change(ug, g2, "geom edited")
survey(um, main, "main after geom edit", hovers=False)
change(ug, geom, "geom back")

# ---------- private fields across modules, and the fix that makes one pub ----------
bank = "pub struct Person {\n    pub age: Int,\n}\n\npub fn birthday(self: Person) -> Int {\n    self.age + 1\n}\n\npub struct Account {\n    pub owner: Str,\n    cents: Int,\n    Person,\n    ..\n}\n"
own = "use bank\n\nstruct Own {\n    note: Str,\n    bank.Account,\n}\n\nfn f(a: bank.Account, o: Own) {\n    let x = a.cents\n    let y = o.note\n}\n\nfn main(root: Root) {}\n"
ub = put("priv/bank.lmn", bank)
uo = put("priv/main.lmn", own)
open_doc(uo, own, "own")
open_doc(ub, bank, "bank")
survey(uo, own, "own", hovers=False)
completions(uo, own, "own")

for s in [ocaml, limen]:
    s.close()
print(f"lsp diff: {checked[0]} questions, {len(failures)} different")
for what, a, b in failures[:40]:
    print("  " + what)
sys.exit(1 if failures else 0)
