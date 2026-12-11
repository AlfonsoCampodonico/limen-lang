# The requests selfhost/check.sh sends the MCP server of the compiler
# written in Limen for `limen_lint`, one JSON-RPC message per line: each
# FILE's text, then a program that does not check and a call without one.
#
#   python3 selfhost/tests/lint/requests.py FILE...
import json
import sys

n = 0


def call(**args):
    global n
    n += 1
    print(json.dumps({"jsonrpc": "2.0", "id": n, "method": "tools/call", "params": {"name": "limen_lint", "arguments": args}}))


for path in sys.argv[1:]:
    call(source=open(path).read())
call(source='fn main() {\n    let x: Int = "no"\n}\n')
call()
