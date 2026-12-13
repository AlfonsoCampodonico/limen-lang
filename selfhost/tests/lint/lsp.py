# What selfhost/check.sh asks the language server (the OCaml compiler's
# `limen lsp`) about lints, which it gets from the compiler written in
# Limen: every FILE is opened as saved, and what the server publishes for
# each is written down, the checker's diagnostics first and the lints when
# they come; then the quick fixes of the last FILE, and what is left when
# it is edited. The last FILE must have lints: its lints are the last thing
# published, which is how this knows the others were linted too.
#
#   python3 selfhost/tests/lint/lsp.py LIMEN FILE...
import json
import os
import signal
import subprocess
import sys

signal.alarm(300)
files = [os.path.abspath(f) for f in sys.argv[2:]]
p = subprocess.Popen([sys.argv[1], "lsp"], stdin=subprocess.PIPE, stdout=subprocess.PIPE)


def send(method, params, rid=None):
    msg = {"jsonrpc": "2.0", "method": method, "params": params}
    if rid is not None:
        msg["id"] = rid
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


def place(r):
    return "%d:%d-%d:%d" % (r["start"]["line"] + 1, r["start"]["character"] + 1, r["end"]["line"] + 1, r["end"]["character"] + 1)


def name(uri):
    return os.path.basename(uri)


def published():
    m = recv()
    assert m.get("method") == "textDocument/publishDiagnostics", m
    ds = m["params"]["diagnostics"]
    print("%s:%s" % (name(m["params"]["uri"]), " nothing" if not ds else ""))
    for d in ds:
        print("  %s %s %s %s" % (["", "error", "warning"][d["severity"]], d["code"], place(d["range"]), d["message"].replace("\n", " | ")))
    return m


send("initialize", {}, 1)
recv()
send("initialized", {})
for f in files:
    send("textDocument/didOpen", {"textDocument": {"uri": "file://" + f, "languageId": "limen", "version": 1, "text": open(f).read()}})
print("# opened: the checker's diagnostics")
for f in files:
    published()
print("# then the lints, with them")
last = "file://" + files[-1]
while published()["params"]["uri"] != last:
    pass
print("# the quick fixes of %s" % name(last))
text = open(files[-1]).read()
whole = {"start": {"line": 0, "character": 0}, "end": {"line": text.count("\n") + 1, "character": 0}}
send("textDocument/codeAction", {"textDocument": {"uri": last}, "range": whole, "context": {"diagnostics": []}}, 2)
for a in recv()["result"]:
    edits = ", ".join("%s -> %s" % (place(e["range"]), json.dumps(e["newText"])) for e in a["edit"]["changes"][last])
    print("  %s %s: %s" % (a["diagnostics"][0]["code"], a["title"], edits))
print("# edited and not saved: the lints are withdrawn")
send("textDocument/didChange", {"textDocument": {"uri": last, "version": 2}, "contentChanges": [{"text": text + "// more\n"}]})
published()
send("shutdown", None, 3)
assert recv()["id"] == 3
send("exit", None)
assert p.wait(timeout=10) == 0
