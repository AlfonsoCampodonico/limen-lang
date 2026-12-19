#!/usr/bin/env python3
"""End-to-end check of `limen lsp` over stdio: framing, diagnostics, hover,
completion, definitions, references and rename across modules, shutdown and
exit; then lints, with a stand-in for the `limen` that has `lint`.
Usage: python3 test/lsp_stdio.py LIMEN_EXE [--limen]
(--limen: the server is the one written in Limen, whose lints are its own)"""
import json, os, subprocess, sys, tempfile

exe = sys.argv[1]
# the server written in Limen lints in process: `limen lsp` of the compiler
# written in Limen, unless LIMEN_LSP=ocaml hands it to limen-lsp
inprocess = sys.argv[2:] == ["--limen"]
# no compiler written in Limen to lint with: the server reports no lints, and says nothing about it
quiet = dict(os.environ, LIMEN_COMPILER="ocaml")
quiet.pop("LIMEN_BIN", None)
p = subprocess.Popen([exe, "lsp"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, env=quiet)


def send(msg):
    body = json.dumps(msg).encode()
    p.stdin.write(b"Content-Length: %d\r\n\r\n" % len(body) + body)
    p.stdin.flush()


def recv():
    length = None
    while True:
        line = p.stdout.readline().decode().strip()
        if not line:
            break
        k, v = line.split(":", 1)
        if k.lower() == "content-length":
            length = int(v)
    return json.loads(p.stdout.read(length))


uri = "file:///tmp/e2e.lmn"
text = 'fn main(root: Root) {\n    let n = 41 + 1\n    print("x")\n    root.stdout.print("{n}")\n}\n'
send({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {}})
init = recv()
assert init["result"]["capabilities"]["completionProvider"]["triggerCharacters"] == ["."], init
send({"jsonrpc": "2.0", "method": "initialized", "params": {}})
send({"jsonrpc": "2.0", "method": "textDocument/didOpen", "params": {"textDocument": {"uri": uri, "languageId": "limen", "version": 1, "text": text}}})
diags = recv()
assert diags["method"] == "textDocument/publishDiagnostics", diags
assert [d["code"] for d in diags["params"]["diagnostics"]] == ["E0302"], diags
assert diags["params"]["diagnostics"][0]["range"]["start"] == {"line": 2, "character": 4}, diags
send({"jsonrpc": "2.0", "id": 2, "method": "textDocument/hover", "params": {"textDocument": {"uri": uri}, "position": {"line": 1, "character": 8}}})
hover = recv()
assert hover["id"] == 2 and "let n: Int" in hover["result"]["contents"]["value"], hover
def complete(line, ch, rid):
    send({"jsonrpc": "2.0", "id": rid, "method": "textDocument/completion", "params": {"textDocument": {"uri": uri}, "position": {"line": line, "character": ch}}})
    return [i["label"] for i in recv()["result"]]


labels = complete(3, 9, 3)   # root.|stdout
assert "stdout" in labels and "net" in labels, labels
labels = complete(3, 16, 5)  # root.stdout.|print
assert labels == ["print", "write"], labels

# changes sent faster than the server checks: of those already waiting,
# only the newest is checked, so one publish, for the last text
burst = b""
for i in range(10):
    t = text.replace('print("x")', 'print("x")\n' + "    let k = %d + true" % i if i < 9 else "")
    body = json.dumps({"jsonrpc": "2.0", "method": "textDocument/didChange", "params": {"textDocument": {"uri": uri, "version": 2 + i}, "contentChanges": [{"text": t}]}}).encode()
    burst += b"Content-Length: %d\r\n\r\n" % len(body) + body
body = json.dumps({"jsonrpc": "2.0", "id": 6, "method": "textDocument/hover", "params": {"textDocument": {"uri": uri}, "position": {"line": 1, "character": 8}}}).encode()
p.stdin.write(burst + b"Content-Length: %d\r\n\r\n" % len(body) + body)
p.stdin.flush()
got = []
while not got or got[-1].get("id") != 6:
    got.append(recv())
pubs = [m for m in got if m.get("method") == "textDocument/publishDiagnostics"]
assert len(pubs) == 1 and pubs[0]["params"]["diagnostics"] == [], got

# ---------- two modules on disk: definitions, hover, references, rename ----------
d = tempfile.mkdtemp(prefix="limen-lsp-")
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
    let y = 3
    let s = geom.Point { x: helper(1), y }
    root.stdout.print("{t} {s.x} {helper(2)}")
}
"""
with open(os.path.join(d, "geom.lmn"), "w") as f:
    f.write(geom)
main_path = os.path.join(d, "main.lmn")
with open(main_path, "w") as f:
    f.write(main)
muri = "file://" + main_path
guri = "file://" + os.path.join(d, "geom.lmn")
send({"jsonrpc": "2.0", "method": "textDocument/didOpen", "params": {"textDocument": {"uri": muri, "languageId": "limen", "version": 1, "text": main}}})
assert recv()["params"]["diagnostics"] == []
rid = [100]


def req(method, line, ch, **extra):
    rid[0] += 1
    params = {"textDocument": {"uri": muri}, "position": {"line": line, "character": ch}}
    params.update(extra)
    send({"jsonrpc": "2.0", "id": rid[0], "method": method, "params": params})
    r = recv()
    assert r["id"] == rid[0], r
    return r


def at(loc):
    return (loc["uri"], loc["range"]["start"]["line"], loc["range"]["start"]["character"])


# go to definition in another module, for a function and a method
assert at(req("textDocument/definition", 9, 18)["result"]) == (guri, 13, 7), "origin"
assert at(req("textDocument/definition", 10, 15)["result"]) == (guri, 9, 7), "total"
assert at(req("textDocument/definition", 12, 19)["result"]) == (guri, 3, 11), "Point"
assert at(req("textDocument/definition", 13, 30)["result"]) == (guri, 4, 8), "field x"
# hover shows the declaration and its doc comment
h = req("textDocument/hover", 10, 15)["result"]["contents"]["value"]
assert "fn total(self: Point) -> Int" in h and "Sum of the coordinates." in h, h
# references: definition and both calls
refs = req("textDocument/references", 3, 4, context={"includeDeclaration": True})["result"]
assert sorted(at(l)[1:] for l in refs) == [(3, 3), (12, 28), (13, 34)], refs
refs = req("textDocument/references", 3, 4, context={"includeDeclaration": False})["result"]
assert len(refs) == 2, refs


def rename(line, ch, name):
    r = req("textDocument/rename", line, ch, newName=name)
    if "error" in r:
        return r["error"]["message"]
    return {u: sorted((e["range"]["start"]["line"], e["range"]["start"]["character"], e["newText"]) for e in es)
            for u, es in r["result"]["changes"].items()}


assert rename(3, 4, "assist") == {muri: [(3, 3, "assist"), (12, 28, "assist"), (13, 34, "assist")]}
# a method renamed in both files
assert rename(10, 15, "sum") == {guri: [(9, 7, "sum")], muri: [(10, 14, "sum")]}, rename(10, 15, "sum")
# the shorthand `{ ..., y }` keeps its field
assert rename(11, 8, "yy") == {muri: [(11, 8, "yy"), (12, 39, "y: yy")]}, rename(11, 8, "yy")
# unsafe renames are refused, with a reason
assert "refer to" in rename(10, 8, "y"), rename(10, 8, "y")        # `t` -> `y`: the later `let y` would capture "{t}"
assert rename(4, 8, "n") == {muri: [(4, 8, "n"), (5, 4, "n")]}     # `let n = n + 1` shadows, which is fine
assert "E0" in rename(3, 4, "main"), rename(3, 4, "main")          # a second `main`
assert "uppercase" in rename(3, 10, "N"), rename(3, 10, "N")
assert "no name" in rename(13, 16, "say"), rename(13, 16, "say")  # print is built in
assert "standard library" not in rename(9, 18, "start") and isinstance(rename(9, 18, "start"), dict)
# members of a module after `json.`
send({"jsonrpc": "2.0", "method": "textDocument/didChange", "params": {"textDocument": {"uri": muri, "version": 2},
      "contentChanges": [{"text": main.replace("    let t = p.total()", "    let v = json.\n    let t = p.total()")}]}})
recv()
send({"jsonrpc": "2.0", "id": 300, "method": "textDocument/completion", "params": {"textDocument": {"uri": muri}, "position": {"line": 10, "character": 17}}})
labels = [i["label"] for i in recv()["result"]]
assert "parse" in labels and "Value" in labels and "Num" in labels and "get" not in labels, labels
# definition and rename of a standard library function
send({"jsonrpc": "2.0", "method": "textDocument/didChange", "params": {"textDocument": {"uri": muri, "version": 3},
      "contentChanges": [{"text": main.replace("    let t = p.total()", "    let v = json.parse(\"1\")\n    let t = p.total()")}]}})
assert recv()["params"]["diagnostics"] == []
loc = req("textDocument/definition", 10, 18)["result"]
assert loc["uri"].endswith("/limen-std/json.lmn") and os.path.exists(loc["uri"][7:]), loc
assert "standard library" in rename(10, 18, "parse2")
send({"jsonrpc": "2.0", "id": 4, "method": "shutdown"})
assert recv()["id"] == 4
send({"jsonrpc": "2.0", "method": "exit"})
assert p.wait(timeout=5) == 0

if inprocess:
    # ---------- lints: the server written in Limen lints in process ----------
    # When the editor's text is the saved file's and the program checks,
    # they are published after the checker's diagnostics.
    p = subprocess.Popen([exe, "lsp"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, env=quiet)
    send({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {}})
    assert recv()["result"]["capabilities"]["textDocumentSync"] == {"openClose": True, "change": 1, "save": True}

    def codes(msg, uri):
        assert msg.get("method") == "textDocument/publishDiagnostics" and msg["params"]["uri"] == uri, msg
        return [x["code"] for x in msg["params"]["diagnostics"]]

    def answered(uri, rid):
        send({"jsonrpc": "2.0", "id": rid, "method": "textDocument/documentSymbol", "params": {"textDocument": {"uri": uri}}})
        r = recv()
        assert r.get("id") == rid, r

    def did_open(uri, text):
        send({"jsonrpc": "2.0", "method": "textDocument/didOpen", "params": {"textDocument": {"uri": uri, "languageId": "limen", "version": 1, "text": text}}})

    lint_path = os.path.join(d, "lint.lmn")
    luri = "file://" + lint_path
    lint = 'fn main(root: Root) {\n    let spare = 1\n    root.stdout.print("x")\n}\n'
    with open(lint_path, "w") as f:
        f.write(lint)
    did_open(luri, lint)
    assert codes(recv(), luri) == []
    linted = recv()
    assert codes(linted, luri) == ["L0001"], linted
    warning = linted["params"]["diagnostics"][0]
    assert warning["severity"] == 2 and warning["range"] == {"start": {"line": 1, "character": 8}, "end": {"line": 1, "character": 13}}, warning
    send({"jsonrpc": "2.0", "id": 2, "method": "textDocument/codeAction", "params": {"textDocument": {"uri": luri}, "range": warning["range"], "context": {"diagnostics": [warning]}}})
    actions = recv()["result"]
    assert len(actions) == 1 and actions[0]["edit"]["changes"][luri][0]["range"]["start"] == warning["range"]["start"], actions
    # an edit withdraws the lints, and the text the editor alone holds is not linted
    edited = lint + "// more\n"
    send({"jsonrpc": "2.0", "method": "textDocument/didChange", "params": {"textDocument": {"uri": luri, "version": 2}, "contentChanges": [{"text": edited}]}})
    assert codes(recv(), luri) == []
    answered(luri, 3)
    # saved: linted again
    with open(lint_path, "w") as f:
        f.write(edited)
    send({"jsonrpc": "2.0", "method": "textDocument/didSave", "params": {"textDocument": {"uri": luri}}})
    assert codes(recv(), luri) == ["L0001"]
    answered(luri, 4)
    # saved again with nothing new to say: nothing is published
    send({"jsonrpc": "2.0", "method": "textDocument/didSave", "params": {"textDocument": {"uri": luri}}})
    answered(luri, 5)
    unsaved_path = os.path.join(d, "unsaved.lmn")
    with open(unsaved_path, "w") as f:
        f.write(lint)
    did_open("file://" + unsaved_path, lint + "// not saved\n")
    assert codes(recv(), "file://" + unsaved_path) == []
    # a program that does not check is not linted
    broken_path = os.path.join(d, "broken.lmn")
    broken = 'fn main(root: Root) {\n    let spare: Int = "no"\n}\n'
    with open(broken_path, "w") as f:
        f.write(broken)
    did_open("file://" + broken_path, broken)
    assert codes(recv(), "file://" + broken_path) == ["E0201"]
    send({"jsonrpc": "2.0", "id": 6, "method": "shutdown"})
    assert recv()["id"] == 6
    send({"jsonrpc": "2.0", "method": "exit"})
    assert p.wait(timeout=5) == 0
    print("lsp stdio: ok")
    sys.exit(0)

# ---------- lints: `limen lint --json FILE`, run on the saved file ----------
# The stand-in reports each `let spare` of the file as L0001 with its fix,
# with a checker warning and another file's lint the server must leave out,
# and writes down what it was asked.
asked = os.path.join(d, "asked")
fake = os.path.join(d, "limen")
with open(fake, "w") as f:
    f.write("""#!/usr/bin/env python3
import json, sys
assert sys.argv[1:3] == ["lint", "--json"], sys.argv
path = sys.argv[3]
with open(%r, "a") as log:
    log.write(path + "\\n")
text = open(path).read()


def span(file, lo, hi):
    return {"file": file, "start": {"line": 0, "col": 0, "offset": lo}, "end": {"line": 0, "col": 0, "offset": hi}}


out = []
at = text.find("let spare")
while at >= 0:
    s = span(path, at + 4, at + 9)
    out.append({"code": "L0001", "severity": "warning", "message": "`spare` is never used", "span": s, "notes": [],
                "fix": {"message": "name it `_spare`, or remove it", "edits": [{"span": s, "replacement": "_spare"}]}})
    at = text.find("let spare", at + 1)
out.append({"code": "W0001", "severity": "warning", "message": "the checker's", "span": span(path, 0, 2), "notes": [], "fix": None})
out.append({"code": "L0001", "severity": "warning", "message": "another file's", "span": span("./other.lmn", 0, 2), "notes": [], "fix": None})
print(json.dumps({"diagnostics": out}))
sys.exit(1)
""" % asked)
os.chmod(fake, 0o755)
p = subprocess.Popen([exe, "lsp"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, env=dict(quiet, LIMEN_BIN=fake))
send({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {}})
assert recv()["result"]["capabilities"]["textDocumentSync"] == {"openClose": True, "change": 1, "save": True}
send({"jsonrpc": "2.0", "method": "initialized", "params": {}})


def codes(msg, uri):
    assert msg.get("method") == "textDocument/publishDiagnostics" and msg["params"]["uri"] == uri, msg
    return [x["code"] for x in msg["params"]["diagnostics"]]


def answered(uri, rid):
    """A request is answered next: nothing else was published."""
    send({"jsonrpc": "2.0", "id": rid, "method": "textDocument/documentSymbol", "params": {"textDocument": {"uri": uri}}})
    r = recv()
    assert r.get("id") == rid, r


def did_open(uri, text):
    send({"jsonrpc": "2.0", "method": "textDocument/didOpen", "params": {"textDocument": {"uri": uri, "languageId": "limen", "version": 1, "text": text}}})


lint_path = os.path.join(d, "lint.lmn")
luri = "file://" + lint_path
lint = 'fn main(root: Root) {\n    let spare = 1\n    root.stdout.print("x")\n}\n'
with open(lint_path, "w") as f:
    f.write(lint)
# the checker's diagnostics first, then the lints with them
did_open(luri, lint)
assert codes(recv(), luri) == []
linted = recv()
assert codes(linted, luri) == ["L0001"], linted
warning = linted["params"]["diagnostics"][0]
assert warning["severity"] == 2 and warning["range"] == {"start": {"line": 1, "character": 8}, "end": {"line": 1, "character": 13}}, warning
# the lint's fix is a quick fix
send({"jsonrpc": "2.0", "id": 2, "method": "textDocument/codeAction", "params": {"textDocument": {"uri": luri}, "range": warning["range"], "context": {"diagnostics": [warning]}}})
actions = recv()["result"]
assert [a["title"] for a in actions] == ["name it `_spare`, or remove it"], actions
assert actions[0]["edit"]["changes"][luri] == [{"range": warning["range"], "newText": "_spare"}], actions
# an edit withdraws the lints, and the text the editor alone holds is not linted
edited = lint + "// more\n"
send({"jsonrpc": "2.0", "method": "textDocument/didChange", "params": {"textDocument": {"uri": luri, "version": 2}, "contentChanges": [{"text": edited}]}})
assert codes(recv(), luri) == []
answered(luri, 3)
# saved: linted again
with open(lint_path, "w") as f:
    f.write(edited)
send({"jsonrpc": "2.0", "method": "textDocument/didSave", "params": {"textDocument": {"uri": luri}}})
assert codes(recv(), luri) == ["L0001"]
# a file opened with text that is not the saved one is not linted
unsaved_path = os.path.join(d, "unsaved.lmn")
with open(unsaved_path, "w") as f:
    f.write(lint)
did_open("file://" + unsaved_path, lint + "// not saved\n")
assert codes(recv(), "file://" + unsaved_path) == []
answered("file://" + unsaved_path, 4)
# a program that does not check is not linted
broken_path = os.path.join(d, "broken.lmn")
broken = 'fn main(root: Root) {\n    let spare: Int = "no"\n}\n'
with open(broken_path, "w") as f:
    f.write(broken)
did_open("file://" + broken_path, broken)
assert codes(recv(), "file://" + broken_path) == ["E0201"]
answered("file://" + broken_path, 5)
assert open(asked).read().split() == [lint_path, lint_path], open(asked).read()
send({"jsonrpc": "2.0", "id": 6, "method": "shutdown"})
assert recv()["id"] == 6
send({"jsonrpc": "2.0", "method": "exit"})
assert p.wait(timeout=5) == 0
print("lsp stdio: ok")
