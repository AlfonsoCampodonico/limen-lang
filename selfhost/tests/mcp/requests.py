# The requests selfhost/check.sh sends both MCP servers (src/mcp.ml and
# selfhost/mcp.lmn), one JSON-RPC message per line on stdout.
#
#   python3 selfhost/tests/mcp/requests.py N FILE...
#     for each FILE: limen_check, limen_caps and limen_format of it, then
#     limen_type_at and limen_references at N names spread over it (every
#     name with N = 0), and limen_rename at a few of them, to a new name of
#     each case
#   python3 selfhost/tests/mcp/requests.py --protocol
#     every method, every tool with good and bad arguments, programs run
#     and tested, every error code explained, and lines that are not JSON
import json
import re
import sys

ident = re.compile(rb"[A-Za-z_][A-Za-z0-9_]*")
ids = 0


def send(method, params=None, notify=False):
    global ids
    m = {"jsonrpc": "2.0", "method": method}
    if not notify:
        ids += 1
        m["id"] = ids
    if params is not None:
        m["params"] = params
    print(json.dumps(m))


def call(name, **args):
    send("tools/call", {"name": name, "arguments": args})


def files(n, paths):
    for path in paths:
        raw = open(path, "rb").read()
        try:
            src = raw.decode("utf-8")
        except UnicodeDecodeError:
            continue
        call("limen_check", source=src)
        call("limen_caps", source=src)
        call("limen_format", source=src)
        # (line, character, length) of each name, in bytes as the servers count them
        names = []
        for no, line in enumerate(raw.split(b"\n")):
            for m in ident.finditer(line):
                names.append((no, m.start(), m.end() - m.start()))
        if not names:
            continue
        picked = names if n == 0 else names[:: max(1, len(names) // n)][:n]
        for line, ch, width in picked:
            # the middle of the name, and its start
            call("limen_type_at", source=src, line=line, character=ch + width // 2)
            call("limen_references", source=src, line=line, character=ch)
        for k, (line, ch, _) in enumerate(picked[:: max(1, len(picked) // 3)][:3]):
            call("limen_rename", source=src, line=line, character=ch, new_name="renamed_x" if k % 2 == 0 else "Renamed")


PROG = """struct Point {
    x: Int,
    y: Int,
}

fn sum(self: Point) -> Int {
    self.x + self.y
}

enum Shape {
    Circle(Float),
    Square(Float),
}

fn area(s: Shape) -> Float {
    match s {
        Circle(r) => 3.14 * r * r,
        Square(a) => a * a,
    }
}

fn main(root: Root) {
    let p = Point { x: 1, y: 2 }
    let q = { p with x: 3 }
    let xs = [1, 2, 3].map(|n| n * 2)
    for x in xs {
        root.stdout.print("{x}")
    }
    root.stdout.print("{p.sum() + q.y} {area(Shape.Circle(1.0))}")
}
"""

BAD = 'fn main() {\n    let x: Int = "no"\n}\n'
TESTS = 'test "one" {\n    assert_eq(1, 1)\n}\ntest "two" {\n    assert_eq(1, 2)\n}\n'


def protocol():
    send("initialize", {"protocolVersion": "2024-11-05"})
    send("initialize", {})
    send("initialize")
    send("notifications/initialized", notify=True)
    send("ping")
    send("tools/list")
    send("resources/list")
    send("resources/read", {"uri": "limen://spec"})
    send("resources/read", {"uri": "limen://nope"})
    send("nope/method")
    send("nope/method", notify=True)
    send("tools/call", {"name": "limen_check"})
    send("tools/call")
    call("limen_spec")
    call("limen_nope")
    call("limen_check", source=PROG)
    call("limen_check", source=BAD)
    call("limen_check", source="fn main( {")
    call("limen_check")
    call("limen_check", source='use json\nfn main() {\n    let s = json.stringify(json.Value.Null)\n}\n')
    call("limen_format", source=PROG.replace("    ", "  "))
    call("limen_format", source="fn main( {")
    call("limen_caps", source=PROG)
    call("limen_caps", source=BAD)
    for line in range(0, 32):
        for ch in (0, 4, 8, 12, 20, 30):
            call("limen_type_at", source=PROG, line=line, character=ch)
    call("limen_type_at", source=PROG, line=1.5, character="4")
    call("limen_type_at", source=BAD, line=1, character=8)
    call("limen_type_at", source="fn main( {", line=0, character=1)
    call("limen_type_at", source="use json\nfn main() {\n    let x = 1\n}\n", line=2, character=8)
    for line in range(0, 32):
        for ch in (0, 4, 8, 13, 23, 30):
            call("limen_references", source=PROG, line=line, character=ch)
    call("limen_references", source='use json\nfn main() {\n    let v = json.parse("1")\n}\n', line=2, character=18)
    for line, ch, name in [(22, 8, "pt"), (0, 7, "Pt"), (0, 7, "pt"), (15, 3, "size"), (14, 3, "Size"), (14, 3, "measure"),
                           (5, 13, "total"), (1, 4, "ex"), (11, 4, "Round"), (11, 4, "round"), (22, 8, "q"), (22, 8, "fn"),
                           (22, 8, "p"), (22, 8, "9p"), (22, 8, ""), (21, 3, "start"), (24, 30, "m"), (26, 30, "z"), (0, 0, "z")]:
        call("limen_rename", source=PROG, line=line, character=ch, new_name=name)
    call("limen_rename", source='use json\nfn main() {\n    let v = json.parse("1")\n}\n', line=2, character=18, new_name="read")
    call("limen_rename", source="interface Named {\n    fn name(self) -> Str\n}\n\nstruct Dog {\n    n: Str,\n}\n\nfn name(self: Dog) -> Str {\n    self.n\n}\n\nfn main() {\n    let d = Dog { n: \"rex\" }\n    let _ = d.name()\n}\n", line=8, character=3, new_name="title")
    call("limen_rename", source="interface Named {\n    fn name(self) -> Str\n}\n\nfn main() {\n}\n", line=1, character=7, new_name="title")
    codes = re.findall(r'^  "([EWL][0-9]+)", "', open("src/diag.ml").read(), re.M)
    for code in codes:
        call("limen_explain", code=code)
    call("limen_explain", code="e0201")
    call("limen_explain", code="E9999")
    call("limen_explain")
    call("limen_run", source='fn main(root: Root) {\n    root.stdout.print("hi")\n    root.stderr.print("err")\n}\n')
    call("limen_run", source="fn main() -> Int {\n    3\n}\n", timeout_seconds=5)
    call("limen_run", source=BAD)
    call("limen_run", source='fn main(root: Root) {\n    match root.fs.read("/etc/passwd") {\n        Ok(_) => root.stdout.print("read"),\n        Err(e) => root.stdout.print("{e}"),\n    }\n}\n')
    call("limen_run", source="fn main() {\n    while true {\n    }\n}\n", timeout_seconds=1)
    call("limen_run", source="fn main() {\n    while true {\n    }\n}\n", timeout_seconds=0, native=False)
    call("limen_test", source=TESTS)
    call("limen_test", source=TESTS, run="one", json=True)
    call("limen_test", source=TESTS, run="nothing like this")
    print("")
    print("   ")
    print("{not json")
    print('{"jsonrpc":"2.0","id":"str-id","method":"ping"}')
    print('{"jsonrpc":"2.0","id":7.0,"method":"ping"}')
    print('{"jsonrpc":"2.0","id":null,"method":"ping"}')
    print('{"jsonrpc":"2.0","id":[1,{"a":true}],"method":"ping","params":{"s":"\\u00e9\\n\\t\\"\\\\\\/x"}}')
    print("[1, 2")
    print("tru")


if sys.argv[1] == "--protocol":
    protocol()
else:
    files(int(sys.argv[1]), sys.argv[2:])
