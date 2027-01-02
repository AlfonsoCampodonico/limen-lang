#!/usr/bin/env python3
"""Packages from git: dependencies fetched from file:// repositories made
here into a cache of the test's own, limen.lock, versions that agree or
conflict, capabilities and trust of packages nobody listed, `limen add`,
`limen index entry` and `limen search` against an index made here, and the
standard library's own manifest.

  python3 test/packages.py LIMEN_EXE
"""
import json, os, re, shutil, subprocess, sys, tempfile

limen = os.path.abspath(sys.argv[1]) if os.sep in sys.argv[1] else sys.argv[1]
here = os.path.dirname(os.path.abspath(__file__))
failed = []
total = [0]
tmp = os.path.realpath(tempfile.mkdtemp(prefix="limen-packages-"))
base_env = dict(os.environ, LIMEN_STAMP="off", LIMEN_INDEX="", GIT_CONFIG_COUNT="0")
base_env.pop("LIMEN_CACHE", None)
DEFAULT_INDEX = "https://github.com/AlfonsoCampodonico/limen-index.git"


def ok(name, cond, msg=""):
    total[0] += 1
    if not cond:
        failed.append(name)
        print("FAIL %s: %s" % (name, msg))


def put(path, text):
    full = path if os.path.isabs(path) else os.path.join(tmp, path)
    os.makedirs(os.path.dirname(full), exist_ok=True)
    with open(full, "w") as f:
        f.write(text)


def read(path):
    full = path if os.path.isabs(path) else os.path.join(tmp, path)
    try:
        with open(full) as f:
            return f.read()
    except OSError:
        return ""


def at(p):
    return os.path.join(tmp, p)


def cli(dir, args, **env):
    e = dict(base_env, **env)
    p = subprocess.run([limen] + args, cwd=at(dir), env=e, capture_output=True, timeout=600)
    return p.returncode, p.stdout.decode(errors="replace"), p.stderr.decode(errors="replace")


def show(r):
    return "code %d, out %r, err %r" % r


def git(repo, *args):
    return subprocess.run(["git", "-C", at(repo), "-c", "user.name=t", "-c", "user.email=t@t"] + list(args), capture_output=True).returncode == 0


def rev(repo, r):
    return subprocess.run(["git", "-C", at(repo), "rev-parse", r], capture_output=True, text=True).stdout.strip()


def url(repo):
    return "file://" + at(repo)


def lsp_codes(dir, file, **env):
    """The codes the language server publishes for the file: it never fetches."""
    e = dict(base_env, **env)
    p = subprocess.Popen([limen, "lsp"], cwd=at(dir), env=e, stdin=subprocess.PIPE, stdout=subprocess.PIPE)

    def send(m):
        b = json.dumps(m).encode()
        p.stdin.write(b"Content-Length: %d\r\n\r\n" % len(b) + b)
        p.stdin.flush()

    def recv():
        n = None
        while True:
            line = p.stdout.readline().decode().strip()
            if not line:
                break
            k, v = line.split(":", 1)
            if k.lower() == "content-length":
                n = int(v)
        return json.loads(p.stdout.read(n))

    path = at(os.path.join(dir, file))
    send({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {}})
    recv()
    send({"jsonrpc": "2.0", "method": "textDocument/didOpen", "params": {"textDocument": {"uri": "file://" + path, "languageId": "limen", "version": 1, "text": read(path)}}})
    while True:
        m = recv()
        if m.get("method") == "textDocument/publishDiagnostics":
            break
    send({"jsonrpc": "2.0", "id": 2, "method": "shutdown"})
    send({"jsonrpc": "2.0", "method": "exit"})
    p.stdin.close()
    p.wait(timeout=60)
    return [d["code"] for d in m["params"]["diagnostics"] if not d["code"].startswith("L")]


def codes_of(dir, file, **env):
    c, o, e = cli(dir, ["check", "--json", file], **env)
    try:
        return [d["code"] for d in json.loads(o)["diagnostics"]]
    except ValueError:
        return ["no JSON: " + o + e]


# ---------- one git dependency ----------
cache = at("git/cache")
G = dict(LIMEN_CACHE=cache)
os.makedirs(at("git/repo"))


def version(v, extra=""):
    put("git/repo/greet.lmn", 'pub fn hi() -> Str {\n    "%s"\n}\n%s' % (v, extra))


version("v1")
ok("git-setup", git("git/repo", "init", "-q") and git("git/repo", "add", ".") and git("git/repo", "commit", "-qm", "one") and git("git/repo", "tag", "v1")
   and (version("v2") or True) and git("git/repo", "commit", "-qam", "two") and git("git/repo", "tag", "v2"), "could not create the test repository")
v1, v2 = rev("git/repo", "v1"), rev("git/repo", "v2")
gurl = url("git/repo")
put("git/app/main.lmn", "use greet\n\nfn main(root: Root) {\n    root.stdout.print(greet.hi())\n}\n")
lock = at("git/app/limen.lock")


def gtoml(dep):
    put("git/app/limen.toml", '[package]\nname = "app"\n\n[dependencies]\ngreet = { %s }\n' % dep)


def grun(name, want):
    r = cli("git/app", ["run", "main.lmn"], **G)
    ok(name, r[0] == 0 and r[1] == want + "\n", show(r))


def lock_has(s):
    return s in read(lock)


gtoml('git = "%s", tag = "v1"' % gurl)
# `limen check` fetches what it needs but leaves limen.lock alone
r = cli("git/app", ["check", "main.lmn"], **G)
ok("git-check-no-lock", r[0] == 0 and not os.path.exists(lock), show(r))
grun("git-tag", "v1")
ok("git-lock-written", lock_has("greet %s tag:v1 %s blake2b:" % (gurl, v1)), read(lock))
r = cli("git/app", ["run", "--native", "main.lmn"], **G)
ok("git-tag/native", r[0] == 0 and r[1] == "v1\n", show(r))
# the tag moves upstream: the lock still pins the old commit
ok("git-move-tag", git("git/repo", "tag", "-f", "v1", "v2"), "git tag -f")
grun("git-locked", "v1")
# the editor and agent servers do not fetch, but use what is cached
ok("git-offline-cached", lsp_codes("git/app", "main.lmn", **G) == [], "")
# a changed cached copy no longer matches the lock
cached = [os.path.join(d, "greet.lmn") for d, _, fs in os.walk(cache) if "greet.lmn" in fs and v1 in d]
ok("git-cached-copy", len(cached) == 1, repr(cached))
if cached:
    orig = read(cached[0])
    os.chmod(cached[0], 0o644)
    put(cached[0], orig + "// changed\n")
    ok("git-hash-mismatch", codes_of("git/app", "main.lmn", **G) == ["E0323"], repr(codes_of("git/app", "main.lmn", **G)))
    put(cached[0], orig)
grun("git-hash-restored", "v1")
# a changed tag in limen.toml is fetched, except offline
gtoml('git = "%s", tag = "v2"' % gurl)
ok("git-offline-unfetched", lsp_codes("git/app", "main.lmn", **G) == ["E0322"], repr(lsp_codes("git/app", "main.lmn", **G)))
grun("git-retag", "v2")
ok("git-lock-updated", lock_has("tag:v2 " + v2) and not lock_has("tag:v1"), read(lock))
# a commit, abbreviated
gtoml('git = "%s", commit = "%s"' % (gurl, v1[:10]))
grun("git-commit", "v1")
ok("git-lock-commit", lock_has("commit:%s %s" % (v1[:10], v1)), read(lock))
# a deleted cache is fetched again at the locked commit
subprocess.run(["chmod", "-R", "u+w", cache])
shutil.rmtree(cache)
grun("git-refetch", "v1")
# errors
for name, dep, want in [("git-no-tag", 'git = "%s", tag = "v9"' % gurl, "E0322"),
                        ("git-no-commit", 'git = "%s", commit = "%s"' % (gurl, "a" * 40), "E0322"),
                        ("git-bad-url-dash", 'git = "-uhttps://x", tag = "v1"', "E0321"),
                        ("git-bad-url-ext", 'git = "ext::sh -c touch% /tmp/x", tag = "v1"', "E0321"),
                        ("git-bad-url-scheme", 'git = "ftp://x/y", tag = "v1"', "E0321"),
                        ("git-no-rev", 'git = "%s"' % gurl, "E0321"),
                        ("git-tag-and-commit", 'git = "%s", tag = "v1", commit = "%s"' % (gurl, v1), "E0321"),
                        ("git-short-commit", 'git = "%s", commit = "abc"' % gurl, "E0321"),
                        ("git-and-path", 'git = "%s", path = "x", tag = "v1"' % gurl, "E0321")]:
    gtoml(dep)
    got = codes_of("git/app", "main.lmn", **G)
    ok(name, got == [want], repr(got))
# an scp-like URL is a git URL (refused only for not being reachable)
gtoml('git = "git@github.com:user/repo.git", tag = "v1"')
got = codes_of("git/app", "main.lmn", **G, GIT_SSH_COMMAND="false")
ok("git-url-scp", got == ["E0322"], repr(got))
gtoml('git = "%s", tag = "v2"' % gurl)
put(lock, "greet only-two-fields\n")
got = codes_of("git/app", "main.lmn", **G)
ok("git-bad-lock", got == ["E0323"], repr(got))
os.remove(lock)
grun("git-relock", "v2")
# capabilities of a git dependency are checked like any other
version("v3", "\npub fn peek(fs: Fs) -> Bool {\n    fs.exists(\"x\")\n}\n")
ok("git-v3", git("git/repo", "commit", "-qam", "three") and git("git/repo", "tag", "v3"), "v3")
gtoml('git = "%s", tag = "v3"' % gurl)
got = codes_of("git/app", "main.lmn", **G)
ok("git-caps-denied", got == ["E0320"], repr(got))
gtoml('git = "%s", tag = "v3", caps = ["fs"]' % gurl)
grun("git-caps-granted", "v3")

# ---------- packages with dependencies of their own ----------
P = dict(LIMEN_CACHE=at("pkgs/cache"))


def pat(p):
    return "pkgs/" + p


def release(r, tag, files):
    if not os.path.exists(at(pat(r + "/.git"))):
        os.makedirs(at(pat(r)), exist_ok=True)
        git(pat(r), "init", "-q")
    for f, s in files:
        put(pat(r + "/" + f), s)
    ok("pkgs-setup/%s-%s" % (r, tag), git(pat(r), "add", "-A") and git(pat(r), "commit", "--allow-empty", "-qm", tag) and git(pat(r), "tag", tag), "could not commit")


def purl(r):
    return url(pat(r))


def dep(n, tag, more=""):
    return '%s = { git = "%s", tag = "%s"%s }\n' % (n, purl(n), tag, more)


def toml(ds):
    return "[dependencies]\n" + "".join(ds)


def says(v, uses=()):
    return "".join("use %s\n" % u for u in uses) + '\npub fn v() -> Str {\n    "%s"%s\n}\n' % (v, "".join(' + " " + %s.v()' % u for u in uses))


def app(uses, ds, rest="", name="app"):
    put(pat(name + "/limen.toml"), toml(ds) + rest)
    put(pat(name + "/main.lmn"), "".join("use %s\n" % u for u in uses) + "\nfn main(root: Root) {\n" + "".join("    root.stdout.print(%s.v())\n" % u for u in uses) + "}\n")


def pcli(args, dir="app", **env):
    return cli(pat(dir), args, **dict(P, **env))


def check(name, wants, code=1):
    r = pcli(["check", "main.lmn"])
    for w in wants:
        ok("pkgs-" + name, r[0] == code and w in r[1] + r[2], "no %r in %s" % (w, show(r)))


plock = at(pat("app/limen.lock"))


def no_lock():
    if os.path.exists(plock):
        os.remove(plock)


def runs(name, want):
    r = pcli(["run", "main.lmn"])
    ok("pkgs-" + name, r[0] == 0 and r[1] == want, show(r))


release("color", "v1.0.0", [("color.lmn", says("color1.0.0"))])
release("color", "v1.4.0", [("color.lmn", says("color1.4.0"))])
release("color", "v2.0.0", [("color.lmn", says("color2.0.0"))])
release("table", "v1.0.0", [("table.lmn", says("table1.0.0", ["color"])), ("limen.toml", toml([dep("color", "v1.0.0")]))])
release("table", "v1.1.0", [("table.lmn", says("table1.1.0", ["color"])), ("limen.toml", toml([dep("color", "v1.4.0")]))])
release("table", "v1.2.0", [("table.lmn", says("table1.2.0")), ("limen.toml", '[package]\nname = "table"\n')])
release("table", "v2.0.0", [("table.lmn", says("table2.0.0", ["color"])), ("limen.toml", toml([dep("color", "v2.0.0")]))])
release("report", "v1.0.0", [("report.lmn", says("report1.0.0", ["table"])), ("limen.toml", toml([dep("table", "v1.0.0")]) + '\n[future]\nx = "y"\n')])
# a package's conversions are written for what the program uses of it: called,
# through another function of the package, and as a value (derive.expand)
put(pat("kinds/kinds.lmn"), "use json\n\n" + "".join("pub struct %s {\n    pub %s: Int,\n}\n\npub fn %s(x: %s) -> Str {\n    json.encode(x)\n}\n\n" % (t, t.lower(), t.lower() + "_text", t) for t in ["One", "Two", "Three", "Four"]) + "pub fn two() -> Str {\n    two_text(Two { two: 2 })\n}\n")
app([], ['kinds = { path = "../kinds" }\n'], name="uses")
for want, use in [("{\"one\":1}", "kinds.one_text(kinds.One { one: 1 })"), ("{\"two\":2}", "kinds.two()"), ("{\"three\":3}", "[kinds.Three { three: 3 }].map(kinds.three_text).join(\"\")")]:
    put(pat("uses/main.lmn"), "use kinds\n\nfn main(root: Root) {\n    root.stdout.print(%s)\n}\n" % use)
    for how in [[], ["--quick"], ["--dev"]]:
        r = pcli(["build"] + how + ["main.lmn", "-o", "p"], dir="uses")
        g = subprocess.run([at(pat("uses/p"))], capture_output=True, text=True).stdout if r[0] == 0 else show(r)
        ok("pkgs-conversions", g == want + "\n", "%s: %s" % (use, g))
# three levels, none but the first in limen.toml
app(["report"], [dep("report", "v1.0.0")])
check("check-writes-no-lock", ["ok"], code=0)
ok("pkgs-check-no-lock", not os.path.exists(plock), "check wrote limen.lock")
runs("three-levels", "report1.0.0 table1.0.0 color1.0.0\n")
l = read(plock)
ok("pkgs-lock", [x.split(" ")[0] for x in l.strip().split("\n")[1:]] == ["report", "color", "table"]
   and "color %s tag:v1.0.0 %s blake2b:" % (purl("color"), rev(pat("color"), "v1.0.0")) in l, l)
# the later of two versions, whoever asks for it
app(["report", "color"], [dep("report", "v1.0.0"), dep("color", "v1.4.0")])
runs("later-from-program", "report1.0.0 table1.0.0 color1.4.0\ncolor1.4.0\n")
app(["table", "color"], [dep("table", "v1.1.0"), dep("color", "v1.0.0")])
runs("later-from-package", "table1.1.0 color1.4.0\ncolor1.4.0\n")
ok("pkgs-lock-dropped", "report " not in read(plock), read(plock))
# a later version that needs less drops what it no longer asks for
app(["report", "table"], [dep("report", "v1.0.0"), dep("table", "v1.2.0")])
runs("dropped", "report1.0.0 table1.2.0\ntable1.2.0\n")
ok("pkgs-dropped-lock", "color " not in read(plock), read(plock))
# what limen.lock has is used while it still fits, from the cache alone
app(["report"], [dep("report", "v1.0.0")])
runs("back", "report1.0.0 table1.0.0 color1.0.0\n")
before = read(plock)
ok("pkgs-lsp", lsp_codes(pat("app"), "main.lmn", PATH="", **P) == [], "")
os.rename(at(pat("cache")), at(pat("cache-away")))
got = lsp_codes(pat("app"), "main.lmn", PATH="", **P)
ok("pkgs-lsp-empty", got == ["E0322"], repr(got))
runs("cache-lost", "report1.0.0 table1.0.0 color1.0.0\n")
ok("pkgs-cache-lost-lock", read(plock) == before, read(plock))
# versions that do not fit, and the ways out
no_lock()
app(["report", "color"], [dep("report", "v1.0.0"), dep("color", "v2.0.0")])
check("conflict", ["limen.toml:3:1", "E0325", "two versions of `color` are needed, and they are not compatible", "limen.toml asks for color v2.0.0",
                   "table v1.0.0 (brought by report v1.0.0) asks for color v1.0.0", "versions of `color` and `report` that agree",
                   'color = { git = "%s", commit = "%s" }' % (purl("color"), rev(pat("color"), "v2.0.0"))])
app(["report", "color"], [dep("report", "v1.0.0"), 'color = { git = "%s", commit = "%s" }\n' % (purl("color"), rev(pat("color"), "v2.0.0"))])
runs("program-commit", "report1.0.0 table1.0.0 color2.0.0\ncolor2.0.0\n")
before = read(plock)
runs("program-commit-again", "report1.0.0 table1.0.0 color2.0.0\ncolor2.0.0\n")
ok("pkgs-program-commit-lock", read(plock) == before, read(plock))
put(pat("mine/color.lmn"), says("my color"))
app(["report", "color"], [dep("report", "v1.0.0"), 'color = { path = "../mine" }\n'])
runs("program-path", "report1.0.0 table1.0.0 my color\nmy color\n")
ok("pkgs-program-path-lock", "color " not in read(plock), read(plock))
no_lock()
# a conflict only a version that is not chosen has is none
app(["table", "report", "color"], [dep("table", "v2.0.0"), dep("color", "v2.0.0")])
put(pat("app/main.lmn"), "use table\n\nfn main(root: Root) {\n    root.stdout.print(table.v())\n}\n")
runs("agree", "table2.0.0 color2.0.0\n")
no_lock()
# another repository of the same name
release("fork", "v1.0.0", [("color.lmn", says("fork"))])
app(["table", "color"], [dep("table", "v1.0.0"), 'color = { git = "%s", tag = "v1.0.0" }\n' % purl("fork")])
check("two-sources", ["E0325", "two different packages named `color` are needed", " from " + purl("fork"), " from " + purl("color")])


# two commits, from two packages
def by_commit(n, tag):
    return [(n + ".lmn", says(n, ["color"])), ("limen.toml", toml(['color = { git = "%s", commit = "%s" }\n' % (purl("color"), rev(pat("color"), tag))]))]


release("pina", "v1", by_commit("pina", "v1.0.0"))
release("pinb", "v1", by_commit("pinb", "v1.4.0"))
app(["pina", "pinb"], [dep("pina", "v1"), dep("pinb", "v1")])
check("two-commits", ["E0325", "pina v1 asks for color at commit", "pinb v1 asks for color at commit"])
app(["pina"], [dep("pina", "v1")])
runs("package-commit", "pina color1.0.0\n")
no_lock()
# a circle
put(pat("ring/a/a.lmn"), says("a"))
put(pat("ring/a/limen.toml"), toml(['b = { path = "../b" }\n']))
put(pat("ring/b/b.lmn"), says("b", ["a"]))
put(pat("ring/b/limen.toml"), toml(['a = { path = "../a" }\n']))
app(["a"], ['a = { path = "../ring/a" }\n'])
check("circle", ["limen.toml:2:1", "E0326", "packages depend on each other in a circle: `a` needs `b` needs `a`"])
# a path of a git package is inside its repository, links followed
release("multi", "v1", [("multi.lmn", says("multi", ["part"])), ("limen.toml", toml(['part = { path = "part" }\n'])), ("part/part.lmn", says("part"))])
app(["multi"], [dep("multi", "v1")])
runs("path-inside", "multi part\n")
release("multi", "v2", [("limen.toml", toml(['part = { path = "../../../../mine" }\n']))])
app(["multi"], [dep("multi", "v2")])
check("path-outside", ["limen.toml:2:1", "E0321", "its dependency `part` is not a directory of its repository"])
os.symlink(at(pat("mine")), at(pat("multi/away")))
release("multi", "v3", [("limen.toml", toml(['part = { path = "away" }\n']))])
app(["multi"], [dep("multi", "v3")])
check("path-link-outside", ["E0321", "is not a directory of its repository"])
# a malformed limen.toml of a package, at its place
release("multi", "v4", [("limen.toml", '[package]\nname = "multi"\n\n[dependencies]\npart = { tag = "v1" }\n')])
app(["multi"], [dep("multi", "v4")])
check("bad-toml", ["limen.toml:5:1", "E0321", "a dependency needs `path"])
no_lock()
# who may use what
app(["table", "color"], [dep("table", "v1.0.0")])
check("unlisted-use", ["E0401", "cannot find module `color`", "`table` brings a package `color`", 'color = { git = "%s", tag = "v1.0.0" }' % purl("color")])
put(pat("old/old.lmn"), says("old", ["color"]))
app(["old"], ['old = { path = "../old" }\n', dep("color", "v1.0.0")])
check("undeclared", ["E0401", "package `old` uses `color`, which its own limen.toml does not list", "add `color` to [dependencies] in", "old/limen.toml"])
no_lock()
# capabilities: only the program's limen.toml grants
netsrc = 'pub fn v() -> Str {\n    "socket"\n}\n\npub fn dial(net: Net) -> Bool {\n    util.is_up(net)\n}\n'
utilsrc = 'pub fn is_up(net: Net) -> Bool {\n    net.connect("localhost:1").is_ok()\n}\n'
release("socket", "v1.0.0", [("socket.lmn", "use util\n\n" + netsrc), ("util.lmn", utilsrc)])
release("fetch", "v1.0.0", [("fetch.lmn", 'use socket\n\npub fn v() -> Str {\n    "fetch " + socket.v()\n}\n\npub fn get(net: Net) -> Bool {\n    socket.dial(net)\n}\n'),
                            ("limen.toml", '[package]\nname = "fetch"\n\n[dependencies]\n' + dep("socket", "v1.0.0", ', caps = ["net"]') + '\n[grants]\nnet = "*"\n')])
fetch = dep("fetch", "v1.0.0", ', caps = ["net"]')
app(["fetch"], [fetch])
check("caps-denied", ["limen.toml:2:1", "E0320", "package `socket`, which `fetch` brings, uses capability `Net`, which limen.toml does not grant it",
                      'to allow it, add to limen.toml: [caps] socket = ["net"]'])
app(["fetch"], [fetch], rest='\n[caps]\nsocket = ["net"]\n')
runs("caps-granted", "fetch socket\n")
r = pcli(["caps", "main.lmn"])
ok("pkgs-caps", r[0] == 0 and r[1].endswith("package fetch v1.0.0: net\npackage socket v1.0.0 (from fetch): net\n"), show(r))
r = pcli(["caps", "main.lmn", "--json"])
ok("pkgs-caps-json", r[0] == 0 and '"packages":[{"name":"fetch","version":"v1.0.0","listed":true,"from":[],"caps":["net"],"libs":[]},{"name":"socket","version":"v1.0.0","listed":false,"from":["fetch"],"caps":["net"],"libs":[]}]' in r[1], show(r))
# another repository for a package nobody listed
put(plock, read(plock).replace(purl("socket"), "https://example.com/socket.git", 1))
check("moved", ["E0323", "package `socket`, which `fetch` brings, now comes from " + purl("socket"), "then delete the line `socket ...` from limen.lock"])
no_lock()
for name, rest, want in [("caps-stale", '[caps]\nsocket = ["net"]\nold = ["net"]', "[caps] names `old`, which no dependency brings"),
                         ("caps-listed", '[caps]\nfetch = ["net"]', "`fetch` is in [dependencies]: write its caps on its line there"),
                         ("caps-twice", '[caps]\nsocket = []\nsocket = ["net"]', "`socket` is in [caps] twice"),
                         ("caps-foreign", '[caps]\nsocket = ["foreign"]', "`caps` cannot grant foreign"),
                         ("caps-unknown", '[caps]\nsocket = ["nett"]', "unknown capability `nett`"),
                         ("caps-malformed", '[caps]\nsocket = "net"', "write a line of [caps] as"),
                         ("trust-stale", '[caps]\nsocket = ["net"]\n\n[trust]\nforeign = ["old"]', "[trust] names `old`, which is not in [dependencies]")]:
    app(["fetch"], [fetch], rest="\n" + rest + "\n")
    check(name, ["E0321", want])
# C in a package nobody listed
pid = 'foreign "c" {\n    fn getpid() -> Int32\n}\n\npub fn v() -> Str {\n    "cfun"\n}\n\npub fn pid(f: Foreign) -> Int {\n    getpid(f).to_int()\n}\n'
release("cfun", "v1.0.0", [("cfun.lmn", pid)])
release("wrap", "v1.0.0", [("wrap.lmn", says("wrap", ["cfun"])), ("limen.toml", toml([dep("cfun", "v1.0.0")]) + '\n[trust]\nforeign = ["cfun"]\n')])
app(["wrap"], [dep("wrap", "v1.0.0")])
check("foreign-denied", ["E0320", "package `cfun`, which `wrap` brings, uses capability `Foreign`", 'add [trust] foreign = ["cfun"] to limen.toml'])
app(["wrap"], [dep("wrap", "v1.0.0")], rest='\n[trust]\nforeign = ["cfun"]\n')
runs("foreign-trusted", "wrap cfun\n")
ok("pkgs-foreign-lock", "foreign cfun c\n" in read(plock), read(plock))
put(plock, read(plock).replace("foreign cfun c\n", "foreign cfun m\n"))
check("foreign-changed", ["E0324", "trusted dependency `cfun` now calls C library `c`"])
app(["wrap"], [dep("wrap", "v1.0.0")], rest='\n[caps]\ncfun = ["foreign=z"]\n\n[trust]\nforeign = ["cfun"]\n')
check("foreign-library", ["E0320", "package `cfun`, which `wrap` brings, calls C library `c`"])
no_lock()
# limen add and limen index entry
os.makedirs(at(pat("index")))
for r in ["fetch", "wrap"]:
    git(pat(r), "remote", "add", "origin", purl(r))
    res = pcli(["index", "entry"], dir=r)
    ok("pkgs-entry/" + r, res[0] == 0, show(res))
    put(pat("index/" + r + ".toml"), res[1] + 'home = "a field of a later version"\n')
I = dict(LIMEN_INDEX=at(pat("index")))
os.makedirs(at(pat("new")))
r = pcli(["add", "fetch"], dir="new", **I)
ok("pkgs-add", r[0] == 0 and "fetch may use: net\nit brings 1 package:\n  socket v1.0.0  net, written to [caps]\nthese are what you grant; each gets one only when your code, or a package you gave it to, passes it in\n" in r[1], show(r))
ok("pkgs-add-toml", read(pat("new/limen.toml")) == toml([fetch]) + '\n[caps]\nsocket = ["net"]\n', read(pat("new/limen.toml")))
ok("pkgs-add-lock", "\nfetch " in read(pat("new/limen.lock")) and "\nsocket " in read(pat("new/limen.lock")), read(pat("new/limen.lock")))
r = pcli(["add", "wrap"], dir="new", **I)
ok("pkgs-add-foreign", r[0] == 0 and "it brings 1 package:\n  cfun v1.0.0  no capabilities\ncfun calls C (c)" in r[1] and '[trust]\nforeign = ["cfun"]\n' in r[1]
   and "[trust]" not in read(pat("new/limen.toml")), show(r))
release("outside", "v1", [("outside.lmn", says("outside", ["color"])), ("limen.toml", toml(['color = { path = "../mine" }\n']))])
r = pcli(["index", "entry"], dir="outside")
ok("pkgs-entry-outside", r[0] == 1 and "its dependency `color` is at" in r[2] and "outside the repository" in r[2], show(r))
release("leans", "v1", [("leans.lmn", says("leans", ["old", "color"])), ("limen.toml", toml(['old = { path = "old" }\n', dep("color", "v1.0.0")])), ("old/old.lmn", says("old", ["color"]))])
r = pcli(["index", "entry"], dir="leans")
ok("pkgs-entry-undeclared", r[0] == 1 and "package `old` uses `color`, which its own limen.toml does not list" in r[2], show(r))

# ---------- the package index: limen index entry, limen search and limen add ----------
R = dict(LIMEN_CACHE=at("registry/cache"))


def rp(p):
    return "registry/" + p


def rcli(dir, args, **env):
    return cli(rp(dir) if dir else "registry", args, **dict(R, **env))


for d in ["index", "color", "peek", "mover", "cfun", "app0", "app1", "app2", "app3", "app4"]:
    os.makedirs(at(rp(d)), exist_ok=True)


def index_entry(repo, file):
    r = rcli(repo, ["index", "entry"])
    if r[0] == 0:
        put(rp("index/" + file), r[1])
    return r


def rurl(repo):
    return url(rp(repo))


put(rp("color/limen.toml"), '[package]\nname = "color"\ndescription = "Colors for terminal output"\n')
put(rp("color/color.lmn"), 'pub fn name() -> Str {\n    "red"\n}\n')
ok("registry-setup", git(rp("color"), "init", "-q") and git(rp("color"), "add", ".") and git(rp("color"), "commit", "-qm", "one") and git(rp("color"), "tag", "v1.2.0")
   and git(rp("color"), "remote", "add", "origin", rurl("color")), "could not create the color repository")
# a package with no tag yet, or with uncommitted changes, has no entry
put(rp("color/color.lmn"), 'pub fn name() -> Str {\n    "red"\n}\n\npub fn red(out: Stdout, s: Str) {\n    out.print(s)\n}\n')
r = rcli("color", ["index", "entry"])
ok("registry-entry-dirty", r[0] == 1 and "uncommitted changes" in r[2], show(r))
ok("registry-commit", git(rp("color"), "commit", "-qam", "two"), "commit")
r = rcli("color", ["index", "entry"])
ok("registry-entry-untagged", r[0] == 1 and "has no tag" in r[2], show(r))
ok("registry-tag", git(rp("color"), "tag", "v1.10.0"), "tag")
r = index_entry("color", "color-1.10.0.toml")
ok("registry-entry", r[0] == 0 and all(s in r[1] for s in ['[[package]]\nname = "color"\n', 'git = "%s"\n' % rurl("color"), 'tag = "v1.10.0"\n',
                                                          'description = "Colors for terminal output"\n', 'caps = ["stdout"]\n', 'commit = "']), show(r))
ok("registry-checkout-old", git(rp("color"), "checkout", "-q", "v1.2.0"), "checkout")
r = index_entry("color", "color-1.2.0.toml")
ok("registry-entry-pure", r[0] == 0 and 'tag = "v1.2.0"\n' in r[1] and "caps = []\n" in r[1], show(r))
# a package that uses Fs, indexed as pure: the index entry lies
put(rp("peek/peek.lmn"), 'pub fn peek(fs: Fs) -> Bool {\n    fs.exists("x")\n}\n')
ok("registry-peek", git(rp("peek"), "init", "-q") and git(rp("peek"), "add", ".") and git(rp("peek"), "commit", "-qm", "one") and git(rp("peek"), "tag", "v1"), "peek")
r = rcli("peek", ["index", "entry"])
ok("registry-entry-fs", r[0] == 0 and 'caps = ["fs"]\n' in r[1] and "# no git remote" in r[1], show(r))


def entry(name, repo, tag, commit, desc, caps):
    return '[[package]]\nname = "%s"\ngit = "%s"\ntag = "%s"\ncommit = "%s"\ndescription = "%s"\ncaps = [%s]\n' % (name, rurl(repo), tag, commit, desc, ", ".join('"%s"' % c for c in caps))


put(rp("index/peek.toml"), entry("peek", "peek", "v1", rev(rp("peek"), "v1"), "Looks for a file", []))
# a package whose tag moves after it is indexed
put(rp("mover/mover.lmn"), 'pub fn hi() -> Str {\n    "one"\n}\n')
ok("registry-mover", git(rp("mover"), "init", "-q") and git(rp("mover"), "add", ".") and git(rp("mover"), "commit", "-qm", "one") and git(rp("mover"), "tag", "v1"), "mover")
put(rp("index/mover.toml"), entry("mover", "mover", "v1", rev(rp("mover"), "v1"), "Says hi", []))
put(rp("mover/mover.lmn"), 'pub fn hi() -> Str {\n    "two"\n}\n')
ok("registry-mover-moved", git(rp("mover"), "commit", "-qam", "two") and git(rp("mover"), "tag", "-f", "v1"), "move the tag")
# a package that calls C
put(rp("cfun/cfun.lmn"), 'foreign "c" {\n    fn getpid() -> Int32\n}\n\npub fn pid(f: Foreign) -> Int {\n    getpid(f).to_int()\n}\n')
ok("registry-cfun", git(rp("cfun"), "init", "-q") and git(rp("cfun"), "add", ".") and git(rp("cfun"), "commit", "-qm", "one") and git(rp("cfun"), "tag", "v0.1.0"), "cfun")
r = rcli("cfun", ["index", "entry"])
ok("registry-entry-foreign", r[0] == 0 and 'caps = ["foreign"]\n' in r[1], show(r))
put(rp("index/cfun.toml"), entry("cfun", "cfun", "v0.1.0", rev(rp("cfun"), "v0.1.0"), "The process id, from C", ["foreign"]))


# without LIMEN_INDEX the hosted index is used; git's insteadOf points its
# URL at a local repository, so the test needs no network
def default_at(u):
    return dict(GIT_CONFIG_COUNT="1", GIT_CONFIG_KEY_0="url.%s.insteadOf" % u, GIT_CONFIG_VALUE_0=DEFAULT_INDEX)


r = rcli(None, ["search", "color"], **default_at(rurl("nowhere")))
ok("registry-default-unreachable", r[0] == 1 and "fetching the package index from " + DEFAULT_INDEX in r[2]
   and "cannot reach the package index at " + DEFAULT_INDEX in r[2] and "LIMEN_INDEX" in r[2], show(r))
# an unreachable index, a malformed one
r = rcli(None, ["search", "color"], LIMEN_INDEX="file://" + at(rp("nowhere")))
ok("registry-unreachable", r[0] == 1 and "cannot reach the package index" in r[2], show(r))
put(rp("bad.toml"), '[[package]]\nname = "x"\ngit = "ftp://x"\ntag = "v1"\ncommit = "abcdef0"\n')
r = rcli(None, ["search"], LIMEN_INDEX=at(rp("bad.toml")))
ok("registry-bad-index", r[0] == 1 and "bad.toml:3: `git` must be" in r[2], show(r))
# search: every word in the name or description; the latest version by number
RI = dict(LIMEN_INDEX=at(rp("index")))
r = rcli(None, ["search", "terminal", "COLORS"], **RI)
ok("registry-search", r[0] == 0 and "color v1.10.0: Colors for terminal output\n  caps: stdout\n  older: v1.2.0\n" in r[1] and "peek" not in r[1], show(r))
r = rcli(None, ["search"], **RI)
ok("registry-search-all", r[0] == 0 and "peek v1: Looks for a file\n  caps: none (pure)\n" in r[1] and "cfun v0.1.0" in r[1] and "it calls C" in r[1], show(r))
r = rcli(None, ["search", "nothing-like-this"], **RI)
ok("registry-search-none", r[0] == 0 and "no package matches" in r[1], show(r))
# the index as a git repository
ok("registry-index-git", git(rp("index"), "init", "-q") and git(rp("index"), "add", ".") and git(rp("index"), "commit", "-qm", "index"), "index repo")
r = rcli(None, ["search", "color"], LIMEN_INDEX=rurl("index"))
ok("registry-search-git", r[0] == 0 and "color v1.10.0" in r[1] and "fetching the package index from " + rurl("index") in r[2], show(r))
# the default index, when LIMEN_INDEX is unset or empty
r = rcli(None, ["search", "color"], **default_at(rurl("index")))
ok("registry-default-search", r[0] == 0 and "color v1.10.0" in r[1] and "fetching the package index from " + DEFAULT_INDEX in r[2], show(r))
r = rcli("app0", ["add", "color"], **default_at(rurl("index")))
ok("registry-default-add", r[0] == 0 and "added color v1.10.0" in r[1] and rurl("color") in read(rp("app0/limen.toml")), show(r))
# LIMEN_INDEX overrides it: a directory is read, nothing is fetched
r = rcli(None, ["search", "color"], **dict(RI, **default_at(rurl("index"))))
ok("registry-override", r[0] == 0 and "color v1.10.0" in r[1] and "fetching" not in r[2], show(r))
# add: the latest version, with the caps the index lists; then it builds and runs
put(rp("app1/main.lmn"), "use color\n\nfn main(root: Root) {\n    color.red(root.stdout, color.name())\n}\n")
put(rp("app1/limen.toml"), '[package]\nname = "app"\n\n[dependencies]\n\n[grants]\nenv = ["HOME"]\n')
r = rcli("app1", ["add", "color"], **RI)
ok("registry-add", r[0] == 0 and "added color v1.10.0" in r[1] and "color may use: stdout\n" in r[1], show(r))
t = read(rp("app1/limen.toml"))
ok("registry-add-toml", t == '[package]\nname = "app"\n\n[dependencies]\ncolor = { git = "%s", tag = "v1.10.0", caps = ["stdout"] }\n\n[grants]\nenv = ["HOME"]\n' % rurl("color"), t)
ok("registry-add-lock", "color %s tag:v1.10.0 %s blake2b:" % (rurl("color"), rev(rp("color"), "v1.10.0")) in read(rp("app1/limen.lock")), read(rp("app1/limen.lock")))
r = rcli("app1", ["run", "main.lmn"], **RI)
ok("registry-add-run", r[0] == 0 and r[1] == "red\n", show(r))
r = rcli("app1", ["add", "color"], **RI)
ok("registry-add-twice", r[0] == 1 and "already a dependency" in r[2], show(r))
# a chosen version, with or without its `v`; a new limen.toml when there is none
r = rcli("app2", ["add", "color@1.2.0"], **RI)
ok("registry-add-version", r[0] == 0 and "color may use no capabilities: it is pure" in r[1]
   and read(rp("app2/limen.toml")) == '[dependencies]\ncolor = { git = "%s", tag = "v1.2.0", caps = [] }\n' % rurl("color"), show(r) + read(rp("app2/limen.toml")))
r = rcli("app3", ["add", "color@v9"], **RI)
ok("registry-add-no-version", r[0] == 1 and "no version v9 of `color`; it has v1.10.0, v1.2.0" in r[2], show(r))
r = rcli("app3", ["add", "nosuch"], **RI)
ok("registry-add-unknown", r[0] == 1 and "no package named `nosuch`" in r[2], show(r))
# refused: the code uses more than the index lists, or the tag moved
r = rcli("app3", ["add", "peek"], **RI)
ok("registry-add-caps-mismatch", r[0] == 1 and "`peek` v1 uses fs, which the index does not list (it lists none)" in r[2] and not os.path.exists(at(rp("app3/limen.toml"))), show(r))
r = rcli("app3", ["add", "mover"], **RI)
ok("registry-add-moved-tag", r[0] == 1 and "tag v1 of" in r[2] and "was moved after the package was indexed" in r[2] and not os.path.exists(at(rp("app3/limen.toml"))), show(r))
# a package that calls C is added without trust; the program builds once the user trusts it
put(rp("app4/main.lmn"), 'use cfun\n\nfn main(root: Root) {\n    root.stdout.print("{cfun.pid(root.foreign) > 0}")\n}\n')
r = rcli("app4", ["add", "cfun"], **RI)
ok("registry-add-foreign", r[0] == 0 and "cfun calls C (c)" in r[1] and '[trust]\nforeign = ["cfun"]' in r[1] and "[trust]" not in read(rp("app4/limen.toml")), show(r))
r = rcli("app4", ["check", "main.lmn"], **RI)
ok("registry-add-foreign-untrusted", r[0] == 1 and "E0320" in r[2], show(r))
put(rp("app4/limen.toml"), read(rp("app4/limen.toml")) + '\n[trust]\nforeign = ["cfun"]\n')
r = rcli("app4", ["check", "main.lmn"], **RI)
ok("registry-add-foreign-trusted", r[0] == 0 and "ok" in r[1], show(r))

# a package that is one directory of its repository: two of them in one, that
# share tags, one asking for the other
os.makedirs(at(rp("many/packages/shade")))
MANY = "%s\", dir = \"packages/" % rurl("many")
put(rp("many/README"), "not part of a package\n")
put(rp("many/packages/shade/limen.toml"), '[package]\nname = "shade"\ndescription = "Shades"\n')
put(rp("many/packages/shade/shade.lmn"), 'pub fn dark(out: Stdout) {\n    out.print("dark 1")\n}\n')
put(rp("many/packages/tint/limen.toml"), '[package]\nname = "tint"\n\n[dependencies]\nshade = { git = "%sshade", tag = "v1.0.0" }\n' % MANY)
put(rp("many/packages/tint/tint.lmn"), 'use shade\n\npub fn both(out: Stdout) {\n    shade.dark(out)\n}\n')
os.symlink("packages/shade", at(rp("many/linked")))
ok("dir-setup", git(rp("many"), "init", "-q") and git(rp("many"), "add", ".") and git(rp("many"), "commit", "-qm", "one") and git(rp("many"), "tag", "v1.0.0")
   and git(rp("many"), "remote", "add", "origin", rurl("many")), "many")
put(rp("many/README"), "a change outside the package does not matter\n")
for p in ["shade", "tint"]:
    r = rcli("many/packages/" + p, ["index", "entry"])
    ok("dir-entry/" + p, r[0] == 0 and 'git = "%s"\ndir = "packages/%s"\ntag = "v1.0.0"\n' % (rurl("many"), p) in r[1] and 'caps = ["stdout"]\n' in r[1], show(r))
    put(rp("index/%s.toml" % p), r[1])
os.makedirs(at(rp("dir1")))
put(rp("dir1/main.lmn"), "use tint\n\nfn main(root: Root) {\n    tint.both(root.stdout)\n}\n")
r = rcli("dir1", ["add", "tint"], **RI)
ok("dir-add", r[0] == 0 and "added tint v1.0.0" in r[1] and "  shade v1.0.0  stdout, written to [caps]" in r[1], show(r))
t = read(rp("dir1/limen.toml"))
ok("dir-add-toml", 'tint = { git = "%stint", tag = "v1.0.0", caps = ["stdout"] }\n' % MANY in t, t)
lock = read(rp("dir1/limen.lock"))
ok("dir-lock", re.search(r"(?m)^tint \S+ tag:v1\.0\.0 [0-9a-f]{40} blake2b:[0-9a-f]+ packages/tint$", lock) and re.search(r"(?m)^shade .* packages/shade$", lock), lock)
r = rcli("dir1", ["run", "main.lmn"], **RI)
ok("dir-run", r[0] == 0 and r[1] == "dark 1\n", show(r))
kept = [d for d, _, fs in os.walk(at("registry/cache/git")) if "shade.lmn" in fs]
ok("dir-cache", len(kept) == 1 and sorted(os.listdir(kept[0])) == ["limen.toml", "shade.lmn"], str(kept))
# the lock is enough to fetch it again, and its hash is checked
shutil.rmtree(at("registry/cache/git"))
r = rcli("dir1", ["run", "main.lmn"], **RI)
ok("dir-fetch-again", r[0] == 0 and r[1] == "dark 1\n", show(r))
put(os.path.join(kept[0], "shade.lmn"), 'pub fn dark(out: Stdout) {\n    out.print("changed")\n}\n')
r = rcli("dir1", ["run", "main.lmn"], **RI)
ok("dir-hash", r[0] == 1 and "E0323" in r[2] and "`shade`" in r[2], show(r))
shutil.rmtree(at("registry/cache/git"))
# update finds the repository's tags, and gives a package others brought its directory
put(rp("many/packages/shade/shade.lmn"), 'pub fn dark(out: Stdout) {\n    out.print("dark 2")\n}\n')
ok("dir-second", git(rp("many"), "commit", "-qam", "two") and git(rp("many"), "tag", "v1.1.0"), "two")
r = rcli("dir1", ["update", "shade@1.1.0"], **RI)
t = read(rp("dir1/limen.toml"))
ok("dir-update", r[0] == 0 and 'shade = { git = "%sshade", tag = "v1.1.0", caps = ["stdout"] }\n' % MANY in t, show(r) + t)
r = rcli("dir1", ["update"], **RI)
ok("dir-update-all", r[0] == 0 and 'dir = "packages/tint", tag = "v1.1.0"' in read(rp("dir1/limen.toml")), show(r))
r = rcli("dir1", ["run", "main.lmn"], **RI)
ok("dir-update-run", r[0] == 0 and r[1] == "dark 2\n", show(r))
# another directory of the repository is another package
put(rp("dir1/limen.toml"), t.replace('dir = "packages/shade"', 'dir = "packages/tint"'))
r = rcli("dir1", ["check", "main.lmn"], **RI)
ok("dir-other", r[0] == 1 and "E0325" in r[2] and "packages/shade of " in r[2], show(r))
for i, (d, want) in enumerate([("packages/none", "has no directory `packages/none` at tag `v1.0.0`"), ("linked", "has no directory `linked`"), ("README", "has no directory `README`"),
                               ("../x", "`dir` is the package's directory"), ("/x", "`dir` is the package's directory"), ("packages/shade/", "`dir` is the package's directory"),
                               (".git/hooks", "`dir` is the package's directory"), ("", "`dir` is the package's directory")]):
    put(rp("dir2/limen.toml"), '[dependencies]\nshade = { git = "%s", dir = "%s", tag = "v1.0.0" }\n' % (rurl("many"), d))
    put(rp("dir2/main.lmn"), "fn main(root: Root) {\n}\n")
    r = rcli("dir2", ["check", "main.lmn"])
    ok("dir-bad/%d" % i, r[0] == 1 and want in r[2], show(r))
put(rp("dir2/limen.toml"), '[dependencies]\nshade = { path = "x", dir = "y" }\n')
r = rcli("dir2", ["check", "main.lmn"])
ok("dir-with-path", r[0] == 1 and "`dir` goes with `git`" in r[2], show(r))
# what a package needs from beside it, it has to ask for with git
put(rp("many/packages/tint/limen.toml"), '[package]\nname = "tint"\n\n[dependencies]\nshade = { path = "../shade" }\n')
ok("dir-third", git(rp("many"), "commit", "-qam", "three") and git(rp("many"), "tag", "v1.2.0"), "three")
r = rcli("many/packages/tint", ["index", "entry"])
ok("dir-entry-beside", r[0] == 1 and "outside the package's directory" in r[2], show(r))
put(rp("dir2/limen.toml"), '[dependencies]\ntint = { git = "%stint", tag = "v1.2.0", caps = ["stdout"] }\n' % MANY)
r = rcli("dir2", ["check", "main.lmn"])
ok("dir-beside", r[0] == 1 and "is not a directory of its own, packages/tint" in r[2], show(r))

# ---------- the standard library's manifest ----------
# src/std/limen.toml declares each std module's capabilities, and the
# compiler checks the standard library against it
import tomllib

std = os.path.join(here, "..", "src", "std")
with open(os.path.join(std, "limen.toml"), "rb") as f:
    manifest = tomllib.load(f)
deps = manifest.get("dependencies", {})
modules = sorted(f[:-4] for f in os.listdir(std) if f.endswith(".lmn") and f != "methods.lmn")
ok("std-manifest-complete", sorted(deps) == modules, "listed %s, modules %s" % (sorted(deps), modules))
for name, caps, why in [("http", ["net", "listen", "clock", "fs"], "server time limits, files to serve"),
                        ("sql", ["fs", "foreign=sqlite3"], "trusted with C"),
                        ("time", ["clock", "fs"], "within, load_zone"),
                        ("log", ["stdout", "stderr", "clock", "fs"], "to_file"),
                        ("path", ["fs"], "walk"),
                        ("settings", ["env", "fs"], "what it reads from"),
                        ("uuid", ["rand", "clock"], ""),
                        ("postgres", ["net", "rand"], "SCRAM's nonce"),
                        ("mysql", ["net", "rand"], "the login's encryption"),
                        ("stream", ["fs"], ""),
                        ("websocket", ["net", "rand"], "a client's masks"),
                        ("crypto", ["rand"], "keys and nonces"),
                        ("password", ["rand"], "salts"),
                        ("session", ["rand", "clock"], "ids, when they end"),
                        ("schedule", ["clock"], "when jobs are due"),
                        ("jwt", ["net", "clock"], "a provider's keys, when tokens end"),
                        ("idempotency", ["clock"], "how long answers are kept"),
                        ("api", ["clock"], "idempotency's keys"),
                        ("redis", ["net"], ""),
                        ("inspect", ["listen", "clock"], "its server, how long it watches"),
                        ("nats", ["net", "clock", "rand"], ""),
                        ("kube", ["net", "listen", "fs", "env", "exec", "clock", "rand"], "the service account and the API server's address, a kubeconfig's exec plugin, the wait before a watch is tried again, and kube.fake's server in tests"),
                        ("http2", ["net", "listen", "clock"], "the server, deadlines"),
                        ("quic", ["net", "listen", "clock", "rand"], "timers, keys and ids"),
                        ("http3", ["net", "listen", "clock", "rand"], "as quic, which it runs on"),
                        ("metrics", ["clock"], "instrument's timings"),
                        ("trace", ["net", "clock", "rand", "stdout", "stderr", "fs"], "exporters, span times, ids, span.logger"),
                        ("otlp", ["net", "clock", "stdout", "stderr", "fs"], "exporters, times, logs.logger"),
                        ("supervisor", ["clock"], "how often it restarts, how long it waits"),
                        ("pubsub", ["rand"], "the name of a copy of the program, for link"),
                        ("cache", ["clock"], "how old a value is, how long the store may take"),
                        ("mmio", ["mmio", "foreign=mmio"], "registers, and addresses written to them"),
                        ("ui", ["ui", "foreign=limen_ui"], "windows, their backends")]:
    got = deps.get(name, {}).get("caps", [])
    ok("std-manifest-" + name, got == caps, "%s: %s, want %s (%s)" % (name, got, caps, why))
ok("std-manifest-trust", manifest.get("trust", {}).get("foreign") == ["sql", "mysql", "crypto", "protobuf", "http", "http2", "metrics", "inspect", "prop", "arena", "ui", "quic", "http3", "supervisor", "actor", "kube", "hash", "compress", "bigint", "path", "mmio", "json", "hpack", "postgres", "redis", "nats", "jwt", "vmnet", "grpc", "kafka", "cache"], repr(manifest.get("trust")))
with_caps = {"settings", "http", "sql", "time", "log", "path", "uuid", "postgres", "mysql", "redis", "nats", "kafka", "stream", "websocket", "crypto", "password", "session", "schedule", "jwt", "idempotency", "api", "kube", "http2", "quic", "http3", "grpc", "metrics", "inspect", "trace", "otlp", "ui", "supervisor", "actor", "pubsub", "cache", "mmio"}
ok("std-manifest-pure", all(n in with_caps or not d.get("caps") for n, d in deps.items()), "the others are pure")
# the real standard library checks against it, with no limen.toml of the program's
put("std/main.lmn", "use http\nuse json\n\nfn main(root: Root) {\n    root.stdout.print(http.reason(200))\n}\n")
ok("std-real-ok", codes_of("std", "main.lmn") == [], repr(codes_of("std", "main.lmn")))

subprocess.run(["chmod", "-R", "u+w", tmp])
shutil.rmtree(tmp, ignore_errors=True)
print("packages: %d checks, %d failed" % (total[0], len(failed)))
sys.exit(1 if failed else 0)
