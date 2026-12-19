#!/usr/bin/env python3
"""Rename every name an example declares (functions, types, fields,
variants) through `limen lsp`, and check that the
program, with the edits applied to every file they touch, still has no
errors. Usage: python3 test/lsp_rename.py LIMEN_EXE [EXAMPLES_DIR]"""
import os, sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from lsp_client import Server  # noqa: E402

exe = sys.argv[1]
here = os.path.dirname(os.path.abspath(__file__))
examples = os.path.abspath(sys.argv[2] if len(sys.argv) > 2 else os.path.join(here, "..", "examples"))
# what the program declares at the top (functions, types, variants, fields), not locals
RENAMED = {"function", "struct", "enum", "enumMember", "interface", "type", "property"}


def offset(text, line, col):
    lines = text.split("\n")
    return sum(len(l) + 1 for l in lines[:line]) + col


def apply(text, edits):
    for e in sorted(edits, key=lambda e: offset(text, e["range"]["start"]["line"], e["range"]["start"]["character"]), reverse=True):
        a = offset(text, e["range"]["start"]["line"], e["range"]["start"]["character"])
        b = offset(text, e["range"]["end"]["line"], e["range"]["end"]["character"])
        text = text[:a] + e["newText"] + text[b:]
    return text


def errors(msgs, uri):
    pubs = [m for m in msgs if m.get("method") == "textDocument/publishDiagnostics" and m["params"]["uri"] == uri]
    if not pubs:
        return None
    return [d for d in pubs[-1]["params"]["diagnostics"] if d.get("severity") == 1]


failures, renamed = [], 0
for f in sorted(os.listdir(examples)):
    if not f.endswith(".lmn"):
        continue
    path = os.path.join(examples, f)
    uri = "file://" + path
    src = open(path).read()
    st = Server(exe)
    init = st.result("initialize", {})
    legend = init["capabilities"]["semanticTokensProvider"]["legend"]
    first = errors(st.open(uri, src), uri)
    if first:
        st.close()
        continue  # a program with errors of its own (or one that is not a program) is left alone
    data = st.result("textDocument/semanticTokens/full", {"textDocument": {"uri": uri}})["data"]
    lines, line, col, decls = src.split("\n"), 0, 0, []
    for i in range(0, len(data) - 4, 5):
        dl, dc, n, ty, bits = data[i:i + 5]
        line += dl
        col = col + dc if dl == 0 else dc
        mods = [m for j, m in enumerate(legend["tokenModifiers"]) if bits & (1 << j)]
        name = lines[line][col:col + n]
        if "declaration" in mods and legend["tokenTypes"][ty] in RENAMED and name != "main":
            decls.append((line, col, name))
    for line, col, name in decls:
        new = name + ("Renamed" if name[:1].isupper() else "_renamed")
        r, _ = st.ask("textDocument/rename", {"textDocument": {"uri": uri}, "position": {"line": line, "character": col}, "newName": new})
        if "error" in r or not r.get("result"):
            msg = r.get("error", {}).get("message", "no edits")
            if "interface" not in msg:
                failures.append("%s %s: %s" % (f, name, msg))
            continue
        renamed += 1
        changes = r["result"].get("changes", {})
        others = [u for u in changes if u != uri]
        for u in others:
            st.open(u, apply(open(u[len("file://"):]).read(), changes[u]))
        errs = errors(st.change(uri, apply(src, changes.get(uri, []))), uri)
        if errs:
            failures.append("%s %s: %s" % (f, name, errs[0]["message"]))
        for u in others:
            st.tell("textDocument/didClose", {"textDocument": {"uri": u}})
        st.change(uri, src)
    st.close()
    print("%s: %d names" % (f, len(decls)), flush=True)

for m in failures:
    print("FAIL " + m)
print("lsp rename: %d names renamed, %d failed" % (renamed, len(failures)))
sys.exit(1 if failures or renamed <= 50 else 0)
