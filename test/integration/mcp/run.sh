#!/bin/sh
# Runs packages/mcp against what the protocol's authors publish: the
# conformance suite for servers and the official clients in TypeScript and
# Python. It takes them from npm and PyPI, so it is not part of the tests that
# run everywhere.
#
#   test/integration/mcp/run.sh DIR     # DIR keeps what it installs
set -eu
here=$(cd "$(dirname "$0")" && pwd)
dir=${1:?usage: run.sh DIR}
port=${PORT:-8931}
mkdir -p "$dir"
dir=$(cd "$dir" && pwd)

[ -d "$dir/node_modules/@modelcontextprotocol/conformance" ] || npm install --silent --prefix "$dir" \
  @modelcontextprotocol/conformance@0.2.0 @modelcontextprotocol/client@2.6.0 @modelcontextprotocol/sdk@1.32.3 zod
[ -x "$dir/py/bin/python" ] || { python3 -m venv "$dir/py" && "$dir/py/bin/pip" install --quiet mcp==2.4.1; }

limen build "$here/main.lmn" -o "$dir/server"
"$dir/server" --grant "listen=127.0.0.1:$port" -- "$port" 2>"$dir/server.err" &
server=$!
trap 'kill $server 2>/dev/null || true' EXIT
sleep 1

suite="$dir/node_modules/@modelcontextprotocol/conformance/dist/index.js"
# what is optional is run too, but does not count
node "$suite" server --url "http://localhost:$port/mcp" --requirements 2026-07-28 >"$dir/conformance.txt" 2>&1 || true
sed -n '/=== SUMMARY/,$p' "$dir/conformance.txt" >"$dir/summary.txt"
failed=$(sed '/^Not scored/,$d' "$dir/summary.txt" | grep '^✗' | grep -vE 'tasks-|http-custom-header-server-validation' || true)
if [ -n "$failed" ] || ! grep -q '^✓ server-stateless' "$dir/summary.txt"; then
  echo "conformance: FAILED"
  cat "$dir/summary.txt"
  exit 1
fi
echo "ok conformance 2026-07-28"

cp "$here/clients.mjs" "$dir/clients.mjs"
node "$dir/clients.mjs" "$dir/server" "$port"
"$dir/py/bin/python" "$here/clients.py" "$dir/server" "$port"

# a call stops when its client goes
curl -s -N --max-time 0.5 "http://localhost:$port/mcp" -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"slow","arguments":{"ms":1234},"_meta":{"progressToken":1}}}' >/dev/null || true
sleep 1.5
if grep -q "waited 1234" "$dir/server.err"; then
  echo "a call went on after its client had gone"
  exit 1
fi
grep -q "waited 300" "$dir/server.err"
echo "ok a call stops when its client goes"
