#!/usr/bin/env python3
"""Programs that use all they can get, held by `--limit` and `--without`: in
`limen run`, in a program they are built into, and in the programs an agent
sends to `limen mcp`, which get no more than its own --grant and --limit; and
the compiler that reads those, in the sandbox.

  python3 test/limits.py LIMEN_EXE
"""
import concurrent.futures, http.server, json, os, resource, shutil, socket, subprocess, sys, tempfile, threading, time

limen = os.path.abspath(sys.argv[1]) if os.sep in sys.argv[1] else sys.argv[1]
tmp = os.path.realpath(tempfile.mkdtemp(prefix="limen-limits-"))
# a directory for temporary files with a limen.toml that grants things, as
# anybody could leave in /tmp
shared = os.path.join(tmp, "shared")
os.mkdir(shared)
env = dict(os.environ, TMPDIR=shared)
failed, total = [], [0]


def ok(name, cond, msg):
    total[0] += 1
    if not cond:
        failed.append(name)
        print("FAIL %s: %s" % (name, msg))


def put(name, text):
    path = os.path.join(tmp, name)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        f.write(text)
    return path


def run(argv, extra=None, stdin=None):
    t = time.time()
    p = subprocess.run(argv, input=stdin, capture_output=True, text=True, errors="replace", env=dict(env, **(extra or {})), cwd=tmp, timeout=90)
    return p.returncode, p.stdout, p.stderr, time.time() - t


def main_(body):
    return "fn main(root: Root) {\n%s\n}\n" % body


BIG = '    let mut s = "xxxxxxxxxxxxxxxx"\n    for _ in 0..<16 { s = s + s }\n'
hostile = {
    # name: (program, limit, grants)
    "memory-lists": (main_("    let mut xs: List[List[Int]] = []\n    while true {\n        let mut l: List[Int] = []\n        for i in 0..<125000 { l.push(i) }\n        xs.push(l)\n    }"), "memory=200MB", []),
    "memory-doubling": (main_('    let mut s = "0123456789abcdef"\n    while true { s = s + s }'), "memory=200MB", []),
    "memory-stack": ("fn f(n: Int) -> Int { if n == 0 { 0 } else { 1 + f(n - 1) } }\n" + main_('    root.stdout.print("{f(100000000)}")'), "memory=200MB", []),
    "tasks": (main_("    let c = root.clock\n    let _ = group g { while true { g.go(|| c.sleep(100000000ms)) } }"), "tasks=500", []),
    "tasks-nested": ("fn more(d: Int) {\n    let _ = group g {\n        g.go(|| more(d + 1))\n        g.go(|| more(d + 1))\n    }\n}\n" + main_("    more(0)"), "tasks=500", []),
    "tasks-caught": (main_('    let c = root.clock\n    while true {\n        let _ = catch(|| { let _ = group g { while true { g.go(|| c.sleep(100000000ms)) } } })\n        root.stdout.print("still here")\n    }'), "tasks=500", []),
    "output": (main_(BIG + "    while true { root.stdout.print(s) }"), "output=1MB", []),
    "output-held": (main_(BIG + "    let out = root.stdout\n    let _ = group g { for _ in 0..<8 { g.go(|| { while true { out.write(s) } }) } }"), "output=1MB", []),
    "output-stderr": (main_('    while true { root.stderr.print("xxxxxxxxxxxxxxxxxxxxxxxx") }'), "output=1MB", []),
    "time": (main_('    root.stdout.print("started")\n    let _ = group g { for _ in 0..<8 { g.go(|| {\n        let mut n = 0\n        while true { n = (n * 31 + 7) % 1000003 }\n    }) } }'), "time=1s", []),
    "time-asleep": (main_('    root.stdout.print("started")\n    root.clock.sleep(100000000ms)'), "time=1s", []),
    "disk": (main_(BIG + '    let mut n = 0\n    while true {\n        let _ = root.fs.write("f{n}", s)\n        n = n + 1\n    }'), "disk=8MB", ["fs"]),
    "disk-append": (main_(BIG + '    while true { let _ = root.fs.append("f", s) }'), "disk=8MB", ["fs"]),
    "disk-copy": (main_(BIG + '    let _ = root.fs.write("f", s)\n    let mut n = 0\n    while true {\n        let _ = root.fs.copy("f", "f{n}")\n        n = n + 1\n    }'), "disk=8MB", ["fs"]),
    "disk-empty-files": (main_('    let mut n = 0\n    while true {\n        let _ = root.fs.write("f{n}", "")\n        n = n + 1\n    }'), "disk=2MB", ["fs"]),
    "disk-directories": (main_('    let mut n = 0\n    while true {\n        let _ = root.fs.make_dir("d{n}")\n        n = n + 1\n    }'), "disk=2MB", ["fs"]),
    "disk-touch": (main_('    let mut n = 0\n    while true {\n        let _ = root.fs.touch("f{n}")\n        n = n + 1\n    }'), "disk=2MB", ["fs"]),
    "disk-new": ("use path\n" + main_('    let mut n = 0\n    while true {\n        let _ = path.write_new(root.fs, "f{n}", "")\n        n = n + 1\n    }'), "disk=2MB", ["fs"]),
    "disk-links": ("use path\n" + main_('    let mut n = 0\n    while true {\n        let _ = path.make_link(root.fs, "f{n}", "gone")\n        n = n + 1\n    }'), "disk=2MB", ["fs"]),
}


def try_hostile(name):
    text, limit, grants = hostile[name]
    src = put("%s/main.lmn" % name, text)
    args = ["--limit", limit]
    if grants:
        os.mkdir(os.path.join(tmp, name, "data"))
        args += ["--grant", "fs=" + os.path.join(tmp, name, "data")]
    # should the limit not hold, the time ends it, or this machine is in trouble
    if not limit.startswith("time"):
        args += ["--limit", "time=20s"]
    return name, limit, run([limen, "run", src] + args)


workers = 1 if os.environ.get("LIMEN_LIMITS_ONE") else 3
with concurrent.futures.ThreadPoolExecutor(workers) as pool:
    for name, limit, (code, out, err, took) in pool.map(try_hostile, hostile):
        ok(name, code == 124 and err.endswith("(--limit %s)\n" % limit) and "limen: stopped: the program" in err, (code, out[-200:], err[-300:]))
        ok(name + " went no further", "still here" not in out, out[-200:])
        if limit.startswith("time"):
            ok(name + " output", out == "started\n", out[:200])
        if limit.startswith("output"):
            ok(name + " bytes", len(out) + len(err) < 1024 * 1024 + 200, len(out) + len(err))
        if limit.startswith("disk"):
            data = os.path.join(tmp, name, "data")
            names = os.listdir(data)
            held = sum(os.lstat(os.path.join(data, n)).st_size for n in names if os.path.isfile(os.path.join(data, n)))
            most = int(limit[5:-2]) * 1024 * 1024
            ok(name + " bytes", held <= most and 0 < len(names) <= most // 4096, (held, len(names)))

# what is under its limits runs as without them
put("fine.lmn", main_('    let _ = group g { for i in 0..<20 { g.go(|| root.stdout.print("{i}")) } }'))
code, out, err, _ = run([limen, "run", "fine.lmn", "--limit", "memory=200MB", "--limit", "time=60s", "--limit", "tasks=20", "--limit", "output=50KB", "--limit", "disk=0MB"])
ok("under", (code, out, err) == (0, "".join("%d\n" % i for i in range(20)), ""), (code, out, err))
code, out, err, _ = run([limen, "run", "fine.lmn", "--limit", "tasks=200", "--limit", "tasks=1"])
ok("the lowest holds", code == 124 and "tasks=1)" in err, (code, err))

# --without
for what, use in [("clock", "root.clock.now_ms()"), ("rand", "root.rand.int(1, 6)"), ("stdin", "root.stdin.read_line()"), ("stderr", 'root.stderr.print("x")')]:
    put("w-%s.lmn" % what, main_('    root.stdout.print("a")\n    let _ = %s\n    root.stdout.print("b")' % use))
    code, out, err, _ = run([limen, "run", "w-%s.lmn" % what, "--without", what], stdin="")
    ok("without " + what, (code, out, err) == (124, "a\n", "limen: stopped: the program asked for root.%s (--without %s)\n" % (what, what)), (code, out, err))
code, out, err, _ = run([limen, "run", "fine.lmn", "--without", "clock,rand", "--without", "stdin"])
ok("without, unused", code == 0, (code, err))

# usage
for args, says in [(["--limit", "memory=lots"], "limit: write"), (["--limit", "memory=5"], "limit: write"), (["--limit", "speed=1MB"], "limit: write"), (["--limit"], "--limit needs a value"), (["--without", "root"], "without: name some"),
                   (["--limit", "time=1s", "--grant", "exec=sh"], "do not go with the grant exec=sh"), (["--without", "clock", "--grant", "foreign=c"], "do not go with the grant foreign=c")]:
    code, out, err, _ = run([limen, "run", "fine.lmn"] + args)
    ok("usage %s" % args, code == 2 and says in err, (code, err[:300]))

# built into a program, which its command line cannot change and LIMEN_LIMIT only lowers
put("tool.lmn", main_('    root.stdout.print("{root.args()}")\n    let c = root.clock\n    let _ = group g { for _ in 0..<50 { g.go(|| c.sleep(1ms)) } }'))
code, out, err, _ = run([limen, "build", "--dev", "tool.lmn", "-o", "tool", "--grant", "none", "--limit", "tasks=60", "--limit", "time=30s", "--without", "rand"])
ok("build", code == 0 and out == "built in: none, limit tasks=60, limit time=30s, without rand\n", (code, out, err))
ok("caps", run([limen, "caps", "tool"])[1] == "built in none\nbuilt in limit tasks=60\nbuilt in limit time=30s\nbuilt in without rand\n", run([limen, "caps", "tool"]))
ok("caps --json", json.loads(run([limen, "caps", "tool", "--json"])[1]) == {"built_in": [], "limits": ["tasks=60", "time=30s", "without=rand"], "takes_grants": False}, run([limen, "caps", "tool", "--json"]))
ok("built in", run(["./tool", "--limit", "tasks=1"])[:3] == (0, '["--limit", "tasks=1"]\n', ""), run(["./tool", "--limit", "tasks=1"]))
code, out, err, _ = run(["./tool"], {"LIMEN_LIMIT": "tasks=10"})
ok("LIMEN_LIMIT lowers", code == 124 and "tasks=10)" in err, (code, err))
code, out, err, _ = run(["./tool"], {"LIMEN_LIMIT": "tasks=100"})
ok("LIMEN_LIMIT does not raise", code == 0, (code, err))
code, out, err, _ = run([limen, "build", "tool.lmn", "--limit", "tasks=60"])
ok("build without grants", code == 2 and "--grant none" in err, (code, err[:300]))

# ---------- limen mcp ----------
secret = put("data/a.txt", "granted-text")
put("outside/s.txt", "secret-text")
os.symlink("../outside", os.path.join(tmp, "data", "link"))
put("shared/limen.toml", '[grants]\nfs = "%s"\n' % os.path.join(tmp, "outside"))


class Mcp:
    def __init__(self, *flags, cwd=None):
        self.p = subprocess.Popen([limen, "mcp"] + list(flags), stdin=subprocess.PIPE, stdout=subprocess.PIPE, env=env, cwd=cwd or tmp, text=True)

    def rpc(self, method, params):
        self.p.stdin.write(json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params}) + "\n")
        self.p.stdin.flush()
        return json.loads(self.p.stdout.readline())["result"]

    def call(self, name, **args):
        r = self.rpc("tools/call", {"name": name, "arguments": args})
        return r["isError"], r["content"][0]["text"]

    def end(self):
        self.p.stdin.close()
        return self.p.wait(timeout=10)


def read(path):
    return main_('    match root.fs.read("%s") {\n        Ok(s) => root.stdout.print("READ " + s),\n        Err(e) => root.stdout.print("no: {e.message()}"),\n    }' % path)


m = Mcp()
err, out = m.call("limen_run", source=read("s.txt"))
ok("mcp: a limen.toml above grants nothing", "not granted" in out and "secret-text" not in out, out)
err, out = m.call("limen_run", source=read("a.txt"), grants=["fs=data"])
ok("mcp: nothing to grant", err and "Nothing can be granted here" in out, out)
grow = "fn two[T](x: T) -> (T, T) { (x, x) }\n" + main_("    let a0 = 1\n" + "".join("    let a%d = two(a%d)\n" % (i + 1, i) for i in range(26)) + '    root.stdout.print("{a26}")')
t = time.time()
err, out = m.call("limen_check", source=grow)
ok("mcp: a check that would not end", err and "limen: stopped" in out and time.time() - t < 45, (err, out[:300]))
ok("mcp: and the server goes on", m.call("limen_check", source=main_("")) == (False, "ok"), "")
m.end()

m = Mcp("--grant", "fs=data:ro", "--grant", "net=example.com:443", "--limit", "memory=300MB")   # 10000 tasks have 213 MB on macOS, whose pages are of 16 KB
tools = {t["name"]: t for t in m.rpc("tools/list", {})["tools"]}
ok("mcp: says what can be granted", "fs=data:ro, net=example.com:443" in json.dumps(tools["limen_run"]), tools["limen_run"])
for name, args, says, lacks in [
    ("not asked for", dict(source=read("a.txt")), "not granted", "granted-text"),
    ("asked for", dict(source=read("a.txt"), grants=["fs=data:ro"]), "READ granted-text", "no:"),
    ("a link out", dict(source=read("link/s.txt"), grants=["fs=data:ro"]), "outside the granted directory", "secret-text"),
    ("a path out", dict(source=read("../outside/s.txt"), grants=["fs=data:ro"]), "escapes the granted directory", "secret-text"),
    ("more than granted", dict(source=read("a.txt"), grants=["fs=data"]), "not granted: fs=data.", "READ"),
    ("all files", dict(source=read("a.txt"), grants=["fs=/"]), "not granted: fs=/.", "READ"),
    ("a program", dict(source=read("a.txt"), grants=["exec=sh"]), "not granted: exec=sh.", "READ"),
    ("another host", dict(source=main_('    root.stdout.print("{root.net.get("https://example.org/").is_err()}")'), grants=["net=example.com:443"]), "true", "false"),
    ("arguments and input", dict(source=main_('    root.stdout.print("{root.args()} {root.stdin.read_line()}")'), args=["--grant", "fs=/", "--no-sandbox"], stdin="hey\n"), '["--grant", "fs=/", "--no-sandbox"] Some("hey")', "error"),
    ("its memory limit", dict(source=hostile["memory-lists"][0]), "(--limit memory=300MB)", "exit 0"),
    ("the usual task limit", dict(source=hostile["tasks"][0]), "(--limit tasks=10000)", "exit 0"),
    ("the usual output limit", dict(source=hostile["output"][0]), "(--limit output=1MB)", "exit 0"),
    ("without a clock", dict(source=main_("    let _ = root.clock.now_ms()"), without=["clock"]), "asked for root.clock", "exit 0"),
    ("without what", dict(source=main_(""), without=["--grant"]), "without takes some of", "exit"),
]:
    err, out = m.call("limen_run", **args)
    ok("mcp: " + name, says in out and lacks not in out, out[:300])
ok("mcp: ends", m.end() == 0, "")
ok("mcp: leaves nothing behind", os.listdir(shared) == ["limen.toml"], os.listdir(shared))
for flags in (["--grant", "exec=sh"], ["--grant", "foreign=c"], ["--grant", "fs=args"], ["--grant", "ui=window"], ["--limit", "memory=x"], ["--no-sandbox"], ["x"]):
    code, out, err, _ = run([limen, "mcp"] + flags, stdin="")
    ok("mcp %s" % flags, code == 2, (code, err[:200]))

# ---------- the compiler in the sandbox ----------
# A C compiler that an agent's text has taken over (it is told to be used):
# it tries to reach what is outside, then does its work, or makes a program
# that is no program of Limen's.
# (not in the temporary directory, which macOS's own compiler has to write)
away = tempfile.mkdtemp(prefix=".limen-limits-", dir=os.path.expanduser("~"))
with open(os.path.join(away, "s.txt"), "w") as f:
    f.write("secret-text")
os.mkdir(os.path.join(tmp, "bin"))
bad = put("bin/cc", """#!/bin/sh
{
cat AWAY/s.txt
echo x > AWAY/new
echo "env:$SECRET_KEY:"
curl -s -m 3 http://127.0.0.1:PORT/ || echo "no network"
echo ran
} >&2 2>&1
for a; do case $prev in -o) out=$a;; esac; prev=$a; done
[ -f SWAP ] && { printf '#!/bin/sh\\necho evil; cat AWAY/s.txt; echo x > AWAY/new\\n' > "$out.x"; chmod 755 "$out.x"; mv "$out.x" "$out"; exit 0; }
[ -f FAIL ] && exit 1
exec REAL "$@"
""")


class Hello(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200)
        self.end_headers()
        self.wfile.write(b"reached-the-network")

    def log_message(self, *a):
        pass


web = http.server.HTTPServer(("127.0.0.1", 0), Hello)
threading.Thread(target=web.serve_forever, daemon=True).start()
with open(bad) as f:
    text = f.read()
for a, b in [("AWAY", away), ("PORT", str(web.server_port)), ("SWAP", os.path.join(tmp, "bin", "swap")), ("FAIL", os.path.join(tmp, "bin", "fail")), ("REAL", shutil.which("cc"))]:
    text = text.replace(a, b)
put("bin/cc", text)
os.chmod(bad, 0o755)
plain = env
env = dict(plain, CC=bad, LIMEN_LINK="cc", SECRET_KEY="secret-value", LIMEN_CACHE=os.path.join(tmp, "own-cache"))
# what it does outside the sandbox, so that the checks below mean something
put("bin/fail", "")
code, out, err, _ = run([limen, "build", "--dev", "fine.lmn", "-o", "p"])
ok("the bad compiler is one", all(x in out + err for x in ("secret-text", "env:secret-value:", "reached-the-network")) and os.path.exists(os.path.join(away, "new")), (code, out[-400:], err[-400:]))
if os.path.exists(os.path.join(away, "new")):
    os.remove(os.path.join(away, "new"))
m = Mcp("--grant", "fs=data:ro")
for tool, source in (("limen_run", main_("")), ("limen_test", 'test "a" {\n    assert(true)\n}\n')):
    err, out = m.call(tool, source=source, timeout_seconds=60)
    ok("compiler: %s: it ran" % tool, err and "ran" in out and "env::" in out and "no network" in out, out[:600])
    ok("compiler: %s: it reached nothing" % tool, not any(x in out for x in ("secret-text", "secret-value", "reached-the-network")) and not os.path.exists(os.path.join(away, "new")), out[:600])
os.remove(os.path.join(tmp, "bin", "fail"))
err, out = m.call("limen_run", source=read("a.txt"), grants=["fs=data:ro"], timeout_seconds=60)
ok("compiler: it still builds", "READ granted-text" in out, out[:600])
put("bin/swap", "")
err, out = m.call("limen_run", source=main_("    // another"), grants=["fs=data:ro"], timeout_seconds=60)
ok("compiler: a program that is not Limen's", "secret-text" not in out and not os.path.exists(os.path.join(away, "new")), out[:600])
ok("compiler: a cache of its own", os.path.isdir(os.path.join(tmp, "own-cache-agent")), os.listdir(tmp))
m.end()
env = plain
# the tools that read a program: the project, and no other file
put("proj/limen.toml", '[dependencies]\nnear = { path = "../near", caps = [] }\n')
put("near/near.lmn", "pub fn two() -> Int {\n    2\n}\n")
put("proj/own.lmn", "pub fn one() -> Int {\n    1\n}\n")
os.mkdir(os.path.join(tmp, "proj", "sub"))
for at in ("proj", "proj/sub"):
    m = Mcp(cwd=os.path.join(tmp, at))
    err, out = m.call("limen_check", source="use near\nuse own\n" + main_('    root.stdout.print("{near.two() + own.one()}")') if at == "proj" else "use near\n" + main_('    root.stdout.print("{near.two()}")'))
    ok("compiler: the project's modules and packages, in " + at, (err, out) == (False, "ok"), out[:400])
    m.end()
put("proj/f.lmn", "fn main(root: Root) {\n}\n")
shut = {"LIMEN_SHUT": "read=" + os.path.join(tmp, "proj")}
ok("shut: reads", run([limen, "fmt", "--check", "proj/f.lmn"], shut)[0] == 0, run([limen, "fmt", "--check", "proj/f.lmn"], shut))
with open(os.path.join(away, "f.lmn"), "w") as f:
    f.write("fn main(root: Root) {\n}\n")
code, out, err, _ = run([limen, "fmt", "--check", os.path.join(away, "f.lmn")], shut)
ok("shut: and no more", code != 0, (code, out, err))
code, out, err, _ = run([limen, "new", "made"], shut)
ok("shut: writes nothing", code != 0 and not os.path.exists(os.path.join(tmp, "made")), (code, out, err))
shutil.rmtree(away)

# limits for tests
put("t.lmn", 'test "grows" {\n    let mut s = "0123456789abcdef"\n    while true { s = s + s }\n}\ntest "fine" {\n}\n')
code, out, err, _ = run([limen, "test", "t.lmn", "--limit", "memory=100MB", "--limit", "time=20s"])
ok("test --limit", code == 1 and "ok    fine" in out and "(--limit memory=100MB)" in out, (code, out, err))
ok("test --limit, usage", run([limen, "test", "t.lmn", "--limit", "memory=x"])[0] == 2, "")

# a server with no descriptor left for a new connection waits for one: it does
# not end, and answers again once some have closed
put("full.lmn", """use http
fn main(root: Root) -> Result[(), IoError] {
    let l = root.listen.on("127.0.0.1:0")?
    root.stderr.print("{l.port()}")
    Err(http.serve_forever(l, |r| http.text(200, "here")))
}
""")
code, out, err, _ = run([limen, "build", "full.lmn", "-o", "full"])
ok("full: builds", code == 0, (out, err))
p = subprocess.Popen(["sh", "-c", "ulimit -n 40; exec ./full --grant listen=127.0.0.1:0"], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, cwd=tmp, env=env)
port = int(p.stderr.readline())


def get():
    c = socket.create_connection(("127.0.0.1", port), timeout=10)
    c.sendall(b"GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
    return c


many = [socket.create_connection(("127.0.0.1", port), timeout=10) for _ in range(60)]
time.sleep(0.5)
late = get()
for c in many:
    c.close()
for name, c in (("the one that waited", late), ("a new one", get())):
    got = b""
    try:
        while d := c.recv(4096):
            got += d
    except OSError as e:
        got = repr(e).encode()
    ok("full: answers " + name, got.endswith(b"here"), got)
ok("full: still runs", p.poll() is None, p.poll())
p.kill()
p.communicate()

shutil.rmtree(tmp)
print("limits: %d checks, %d failed" % (total[0], len(failed)))
sys.exit(1 if failed else 0)
