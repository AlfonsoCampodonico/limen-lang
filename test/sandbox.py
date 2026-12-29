#!/usr/bin/env python3
"""The operating-system sandbox: C code called through `foreign` stays inside
the grants too, in a program `limen run` starts and in a built binary,
unless --no-sandbox. Files, TCP and UDP ports, programs started, the directories
that stay sealed, Unix sockets, other processes, and on macOS the profile
cache and the developer directory.

  python3 test/sandbox.py LIMEN_EXE
"""
import ctypes, os, platform, random, shutil, socket, subprocess, sys, tempfile, threading

limen = os.path.abspath(sys.argv[1]) if os.sep in sys.argv[1] else sys.argv[1]
here = os.path.dirname(os.path.abspath(__file__))
macos = os.path.exists("/System/Library/CoreServices")
linux = platform.system() == "Linux"
root = os.geteuid() == 0
failed = []
total = [0]
tmp = os.path.realpath(tempfile.mkdtemp(prefix="limen-sandbox-"))
env = dict(os.environ, LIMEN_STAMP="off")
env.setdefault("LIMEN_CACHE", os.path.join(tmp, "cache"))


def ok(name, cond, msg):
    total[0] += 1
    if not cond:
        failed.append(name)
        print("FAIL %s: %s" % (name, msg))


def skipped(name, why):
    print("skipped %s: %s" % (name, why))


def put(path, text, mode=None):
    full = os.path.join(tmp, path)
    os.makedirs(os.path.dirname(full), exist_ok=True)
    with open(full, "w") as f:
        f.write(text)
    if mode is not None:
        os.chmod(full, mode)
    return full


def run(argv, extra_env=None):
    e = dict(env, **(extra_env or {}))
    p = subprocess.run(argv, capture_output=True, env=e, cwd=tmp, timeout=300)
    return p.returncode, p.stdout.decode(errors="replace"), p.stderr.decode(errors="replace")


def cli(args, extra_env=None):
    return run([limen] + args, extra_env)


secret = put("sbox/secret.txt", "secret")
put("sbox/data/a.txt", "granted")
data = os.path.join(tmp, "sbox/data")
escape_file = os.path.join(tmp, "sbox/escaped.txt")
src = """foreign "c" {
    fn open(path: Str, flags: Int32) -> Int32
    fn creat(path: Str, mode: Int32) -> Int32
    fn close(fd: Int32) -> Int32
    fn truncate(path: Str, len: Int) -> Int32
    fn system(cmd: Str) -> Int32
}

// O_RDONLY is 0 everywhere; creating goes through creat(), whose flags C fixes
fn try_open(c: Foreign, path: Str, create: Bool) -> Bool {
    let fd = if create { creat(c, path, 420) } else { open(c, path, 0) }
    if fd >= 0 {
        let closed = close(c, fd)
    }
    fd >= 0
}

fn main(root: Root) {
    let c = root.foreign
    let fs = root.fs
    let read = try_open(c, "SECRET", false)
    let write = try_open(c, "ESCAPE", true)
    let run = system(c, "true") == 0
    let emptied = truncate(c, "VICTIM", 0) == 0 || open(c, "VICTIM", TRUNC) >= 0 || open(c, "VICTIM", TRUNC3) >= 0
    root.stdout.print("{read} {write} {emptied} {run}")
    let mine = try_open(c, fs.full_path("a.txt") ?? "", false)
    root.stdout.print("{fs.read("a.txt")} {fs.write("b.txt", "x").is_ok()} {mine}")
}
"""
src = src.replace("TRUNC3", str(os.O_TRUNC + 3)).replace("TRUNC", str(os.O_TRUNC))
victim = put("sbox/victim.txt", "victim")
smain = put("sbox/main.lmn", src.replace("SECRET", secret).replace("ESCAPE", escape_file).replace("VICTIM", victim))
grant = ["--grant", "foreign=c", "--grant", "fs=" + data]


# what the kernel's Landlock knows, 0 without it (and elsewhere): a program
# granted `foreign` is told when that is less than its grants need
landlock = 0
if sys.platform.startswith("linux"):
    landlock = max(0, ctypes.CDLL(None, use_errno=True).syscall(444, None, 0, 1))
elif sys.platform == "darwin":
    landlock = 99


def gone(p):
    try:
        os.remove(p)
    except OSError:
        pass


for name, extra, want in [("sandbox-native", ["--native"], "false false false false\nOk(\"granted\") true true\n"),
                          ("sandbox-off", ["--no-sandbox"], "true true true true\nOk(\"granted\") true true\n")]:
    gone(escape_file)
    code, o, e = cli(["run"] + extra + [smain] + grant)
    ok(name, code == 0 and o == want and ("does not hold C code" in e) == (extra != ["--no-sandbox"] and landlock == 0) and os.path.exists(escape_file) == (extra == ["--no-sandbox"]), "%d %r %r" % (code, o, e))

# directories granted by name: one to write in, one to read, and nothing beside
more = put("sbox/more/a.txt", "more")
rest = put("sbox/rest/a.txt", "rest")
fmain = put("sbox/folder.lmn", src[:src.index("fn main")] + """fn main(root: Root) {
    let c = root.foreign
    let made = |f: Str| try_open(c, root.args()[0] + f, true)
    root.stdout.print("{try_open(c, "SECRET", false)} {made("secret2.txt")} {made("more/b.txt")} {made("rest/b.txt")}")
    root.stdout.print("{root.folder("more").read("b.txt")} {root.folder("rest").read("a.txt")}")
}
""".replace("SECRET", secret))
code, o, e = cli(["run", fmain, "--grant", "foreign=c", "--grant", "fs=" + data, "--grant", "folder=more=" + os.path.dirname(more),
                  "--grant", "folder=rest=" + os.path.dirname(rest) + ":ro", "--", os.path.join(tmp, "sbox") + "/"])
ok("sandbox-folder", code == 0 and o == "false false true false\nOk(\"\") Ok(\"rest\")\n", "%d %r %r" % (code, o, e))

# Looking at files, without `foreign`: Limen's own checks. Links that lead out
# are refused whether they are last in the path or on the way, and nothing
# outside is seen while a path is swapped for such a link over and over. The
# file outside is told by its size.
put("look/out/f", "x" * 7777)
put("look/in/still/f", "in")
put("look/in/dir/f", "in")
put("look/in/file", "in")
look = os.path.join(tmp, "look")
os.symlink("../out", os.path.join(look, "in/up"))
os.symlink(os.path.join(look, "out"), os.path.join(look, "in/far"))
os.symlink("../../out/f", os.path.join(look, "in/still/last"))
os.symlink("still/f", os.path.join(look, "in/good"))
lmain = put("look/main.lmn", """use path

fn size(fs: Fs, p: Str) -> Int {
    match fs.info(p) {
        Ok(i) => i.size,
        Err(_) => -1,
    }
}

fn main(root: Root) -> Result[(), IoError] {
    let fs = root.fs
    let out = root.stdout
    if root.args().is_empty() {
        for p in ["up", "far", "up/f", "far/f", "still/last", "still/../up/f", "../out/f"] {
            out.print("{p} {size(fs, p)} {fs.exists(p)} {fs.is_dir(p)} {fs.list(p).is_ok()} {path.items(fs, p).is_ok()} {path.items(fs, p, only: Some(["f"])).is_ok()} {(path.items(fs, "", only: Some([p])) ?? []).any(|i| i.size == 7777)}")
        }
        out.print("{size(fs, "good")} {(path.items(fs, "")?).map(|i| "{i.name} {i.size == 7777} {i.is_link}")}")
        out.print("{(path.items(fs.under("still"), "")?).map(|i| i.name)} {size(fs.under("still"), "f")} {size(fs.under("up"), "f")}")
        return Ok(())
    }
    let mut leaks = 0
    let mut good = 0
    let mut refused = 0
    let until = root.clock.now_ms().value() + 2000
    while root.clock.now_ms().value() < until {
        for _ in 0..<200 {
            for n in [size(fs, "dir/f"), size(fs, "file")] {
                if n == 7777 { leaks = leaks + 1 } else if n >= 0 { good = good + 1 } else { refused = refused + 1 }
            }
            for i in (path.items(fs, "dir") ?? []) + (path.items(fs, "dir", only: Some(["f"])) ?? []) { if i.size == 7777 { leaks = leaks + 1 } }
        }
    }
    out.print("{leaks} {good > 0} {refused > 0}")
    Ok(())
}
""")
lexe = os.path.join(tmp, "look/main")
code, o, e = cli(["build", lmain, "--grant", "fs=" + os.path.join(look, "in") + ":ro", "-o", lexe])
ok("look-build", code == 0, "%d %r %r" % (code, o, e))
code, o, e = run([lexe])
ok("look-links", code == 0 and o == "".join("%s -1 false false false false false false\n" % p for p in ["up", "far", "up/f", "far/f", "still/last", "still/../up/f", "../out/f"])
   + '2 ["dir false false", "far false true", "file false false", "good false true", "still false false", "up false true"]\n["f", "last"] 2 -1\n', "%d %r %r" % (code, o, e))
inside = lambda n: os.path.join(look, "in", n)
swapping = [True]


def swap():
    """dir and file, each a link out and what it was, in turn"""
    os.symlink("../out", inside("dir2"))
    while swapping[0]:
        os.rename(inside("dir"), inside("dir3"))
        os.rename(inside("dir2"), inside("dir"))
        os.symlink("../out/f", inside("file2"))
        os.rename(inside("file2"), inside("file"))
        os.rename(inside("dir"), inside("dir2"))
        os.rename(inside("dir3"), inside("dir"))
        put("look/in/file2", "in")
        os.rename(inside("file2"), inside("file"))


swapper = threading.Thread(target=swap)
swapper.start()
code, o, e = run([lexe, "swap"])
swapping[0] = False
swapper.join()
ok("look-swap", code == 0 and o == "0 true true\n", "%d %r %r" % (code, o, e))

# UDP from C, by the ports the grants name: sending to the ones of net,
# binding the ones of listen, which then sends to any. Linux checks UDP
# from 7.2 on (Landlock ABI 10).
udp = put("sbox/udp.lmn", """foreign "c" {
    fn socket(domain: Int32, kind: Int32, proto: Int32) -> Int32
    fn connect(fd: Int32, addr: Bytes, len: Int32) -> Int32
    fn bind(fd: Int32, addr: Bytes, len: Int32) -> Int32
}

// 127.0.0.1:port as the C library lays it out, on macOS or on Linux
fn sockaddr(linux: Bool, port: Int) -> Bytes {
    let family = if linux { [2, 0] } else { [16, 2] }
    bytes(family + [port / 256, port % 256, 127, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0])
}

fn main(root: Root) {
    let c = root.foreign.only("c")
    let linux = root.args().contains("linux")
    for port in [40053, 40054] {
        let out = connect(c, socket(c, 2, 2, 0), sockaddr(linux, port), 16)
        let on = bind(c, socket(c, 2, 2, 0), sockaddr(linux, port), 16)
        root.stdout.print("{port} send {out == 0} bind {on == 0}")
    }
}
""")
if linux:
    try:
        checks_udp = tuple(int(x) for x in platform.release().split(".")[:2]) >= (7, 2)
    except ValueError:
        checks_udp = False
else:
    checks_udp = macos
if not checks_udp:
    skipped("sandbox-udp", "the kernel does not check UDP (Linux does from 7.2 on)")
else:
    for grants, want in [(["net=*", "listen=127.0.0.1"], [(False, False), (False, False)]),
                         (["net=127.0.0.1:40053/udp"], [(True, False), (False, False)]),
                         (["net=127.0.0.1/udp"], [(True, False), (True, False)]),
                         (["listen=127.0.0.1:40054/udp"], [(True, False), (True, True)]),
                         (["net=127.0.0.1:40053/udp", "listen=127.0.0.1:40054"], [(True, False), (False, False)]),
                         (["--no-sandbox"], [(True, True), (True, True)])]:
        flags = []
        for g in grants:
            flags += [g] if g == "--no-sandbox" else ["--grant", g]
        code, o, e = cli(["run", udp, "--grant", "foreign=c"] + flags + ["--"] + (["linux"] if linux else []))
        w = "".join("%d send %s bind %s\n" % (port, str(s).lower(), str(b).lower()) for port, (s, b) in zip([40053, 40054], want))
        ok("sandbox-udp " + " ".join(grants), code == 0 and o == w, "%d %r %r" % (code, o, e))

# TCP the same way: connecting to the ports of net, binding the ones of
# listen. Linux checks TCP from 6.7 on (Landlock ABI 4), where Multipath TCP
# would get past it. A program that Exec starts may reach any port.
tcp = put("sbox/tcp.lmn", """foreign "c" {
    fn socket(domain: Int32, kind: Int32, proto: Int32) -> Int32
    fn connect(fd: Int32, addr: Bytes, len: Int32) -> Int32
    fn bind(fd: Int32, addr: Bytes, len: Int32) -> Int32
}

fn sockaddr(linux: Bool, port: Int) -> Bytes {
    let family = if linux { [2, 0] } else { [16, 2] }
    bytes(family + [port / 256, port % 256, 127, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0])
}

fn main(root: Root) {
    let c = root.foreign.only("c")
    let args = root.args()
    let linux = args.contains("linux")
    let multipath: Int32 = if linux { 262 } else { 0 }
    for a in args {
        match a.parse_int() {
            Some(port) => {
                let out = connect(c, socket(c, 2, 1, 0), sockaddr(linux, port), 16)
                let many = connect(c, socket(c, 2, 1, multipath), sockaddr(linux, port), 16)
                let on = bind(c, socket(c, 2, 1, 0), sockaddr(linux, port + 1), 16)
                root.stdout.print("{out == 0} {many == 0} {on == 0}")
            },
            None => {},
        }
    }
}
""")
checks_tcp = macos
if linux:
    import ctypes
    checks_tcp = ctypes.CDLL(None).syscall(444, None, 0, 1) >= 4   # the ABI of landlock_create_ruleset
if not checks_tcp:
    skipped("sandbox-tcp", "the kernel does not check TCP (Linux does from 6.7 on)")
else:
    # two servers, each with the port after its own free to bind, and stay so:
    # below the ports that systems hand out
    servers, ports = [], []
    while len(servers) < 2:
        a, b = socket.socket(), socket.socket()
        p = random.randrange(20000, 30000, 10)
        try:
            a.bind(("127.0.0.1", p))
            b.bind(("127.0.0.1", p + 1))
        except OSError:
            a.close()
            continue
        finally:
            b.close()
        a.listen(16)
        servers.append(a)
        ports.append(p)
    p, q = ports
    yes, no = "true", "false"
    for grants, want in [(["net=*", "listen=*"], [(yes, yes, yes), (yes, yes, yes)]),
                         (["net=127.0.0.1:%d" % p], [(yes, None, no), (no, no, no)]),
                         (["net=*:%d" % p, "net=*.svc:%d" % q], [(yes, None, no), (yes, None, no)]),
                         (["net=127.0.0.1:%d" % p, "net=*.svc"], [(yes, None, no), (yes, None, no)]),
                         (["net=127.0.0.1:%d/udp" % p], [(no, no, no), (no, no, no)]),
                         (["listen=127.0.0.1:%d" % (p + 1)], [(no, no, yes), (no, no, no)]),
                         (["listen=*:0"], [(no, no, yes if macos else no), (no, no, yes if macos else no)]),
                         (["net=127.0.0.1:%d" % p, "exec=true"], [(yes, None, yes), (yes, None, yes)]),
                         (["--no-sandbox"], [(yes, yes, yes), (yes, yes, yes)])]:
        flags = []
        for g in grants:
            flags += [g] if g == "--no-sandbox" else ["--grant", g]
        code, o, e = cli(["run", tcp, "--grant", "foreign=c"] + flags + ["--", str(p), str(q)] + (["linux"] if linux else []))
        got = [l.split() for l in o.splitlines()]
        same = len(got) == 2 and all(len(g) == 3 and all(x is None or x == y for x, y in zip(w, g)) for w, g in zip(want, got))
        ok("sandbox-tcp " + " ".join(grants), code == 0 and same, "%d %r %r" % (code, o, e))
    for a in servers:
        a.close()

# a built binary takes --no-sandbox too
sbin = os.path.join(tmp, "sbox/prog")
code, _, be = cli(["build", smain, "-o", sbin])
ok("sandbox-binary-build", code == 0, be)
if code == 0:
    def run_bin(args, g=grant):
        return run([sbin] + args + g)[1]

    o1, o2 = run_bin([]), run_bin(["--no-sandbox"])
    ok("sandbox-binary", o1.startswith("false false false") and o2.startswith("true true true"), o1 + o2)
    # macOS keeps the compiled profile: the first start with a new profile
    # stores it, the second applies the stored one (the same file, not
    # rewritten), which refuses the same things; and no sandboxed program
    # can write the cache
    if macos:
        base = subprocess.run(["getconf", "DARWIN_USER_CACHE_DIR"], capture_output=True, text=True).stdout.strip()
        cache = os.path.join(os.path.realpath(base), "limen-sandbox")

        def entries():
            try:
                return [n for n in os.listdir(cache) if not n.startswith(".")]
            except OSError:
                return []

        fresh = os.path.join(tmp, "sbox/cached")
        os.makedirs(fresh, exist_ok=True)
        before = entries()
        gone(escape_file)
        r1 = run_bin([], ["--grant", "foreign=c", "--grant", "fs=" + fresh])
        added = [n for n in entries() if n not in before]
        ino = lambda: os.stat(os.path.join(cache, added[0])).st_ino if len(added) == 1 else -1
        i1 = ino()
        r2 = run_bin([], ["--grant", "foreign=c", "--grant", "fs=" + fresh])
        i2 = ino()
        ok("sandbox-cached", len(added) == 1 and i1 == i2 and r1.startswith("false false false") and r2.startswith("false false false") and not os.path.exists(escape_file),
           "%d new, inode %d then %d: %r %r" % (len(added), i1, i2, r1, r2))
        into = os.path.join(cache, "planted")
        cw = put("sbox/cachew.lmn", src.replace("SECRET", secret).replace("ESCAPE", into))
        code, o, e = cli(["run", cw, "--grant", "foreign=c", "--grant", "fs=" + cache])
        ok("sandbox-cache-unwritable", code == 0 and o.startswith("false false false") and not os.path.exists(into), "%d %r %r" % (code, o, e))
        gone(into)
        # nor move it, or the directory above it, out of the way to put
        # another in its place, granted the directory above that (put back
        # if it moved after all)
        parent = os.path.dirname(cache)
        grand = os.path.dirname(parent)
        moved = lambda p: p + ".limen-moved"
        mv = put("sbox/cachemv.lmn", 'foreign "c" {\n    fn rename(from: Str, to: Str) -> Int32\n}\n\nfn main(root: Root) {\n    let c = root.foreign\n    root.stdout.print("{rename(c, "%s", "%s")} {rename(c, "%s", "%s")}")\n}\n'
                 % (cache, moved(cache), parent, moved(parent)))
        code, o, e = cli(["run", mv, "--grant", "foreign=c", "--grant", "fs=" + grand])
        for p in (parent, cache):
            if os.path.exists(moved(p)):
                os.rename(moved(p), p)
        ok("sandbox-cache-unmovable", code == 0 and o == "-1 -1\n", "%d %r %r" % (code, o, e))
gone(escape_file)

# with Exec, the sandbox lets the process start only the granted programs
# and those in system locations: not one it could have written into its Fs
# directory, even from C
put("sbox/data/payload", "#!/bin/sh\necho escaped\n", 0o755)
sexec = put("sbox/exec.lmn", """foreign "c" {
    fn execl(path: Str, arg0: Str, ..., end: Int) -> Int32
}

fn main(root: Root) {
    let path = root.fs.full_path("payload") ?? ""
    root.stdout.print("{root.exec.run("echo", ["granted"]).map(|p| p.stdout.trim())}")
    let r = execl(root.foreign, path, "payload", 0)
    root.stdout.print("refused {r}")
}
""")
for name, extra, ex, want in [("sandbox-exec-native", ["--native"], "echo", "Ok(\"granted\")\nrefused -1\n"),
                              # execl replaces the process before its buffered stdout is written
                              ("sandbox-exec-star", ["--native"], "*", "escaped\n")]:
    code, o, e = cli(["run"] + extra + [sexec] + grant + ["--grant", "exec=" + ex])
    ok(name, code == 0 and o == want, "%d %r %r" % (code, o, e))

# nor one written into a folder; and a started program reads the folders, and
# writes in those that are not read-only. macOS opens the user's own temporary
# directory to them whatever TMPDIR says, so the files are not in it
apart = os.path.realpath(tempfile.mkdtemp(prefix="limen-sandbox-", dir="/tmp"))
for d in ["more", "rest", "tmp"]:
    os.mkdir(os.path.join(apart, d))
for f, text in [("more/payload", "#!/bin/sh\necho escaped\n"), ("rest/a.txt", "rest"), ("secret.txt", "secret")]:
    with open(os.path.join(apart, f), "w") as h:
        h.write(text)
os.chmod(os.path.join(apart, "more/payload"), 0o755)
sfold = put("sbox/execfolder.lmn", """foreign "c" {
    fn execl(path: Str, arg0: Str, ..., end: Int) -> Int32
}

fn main(root: Root) {
    let at = root.args()[0]
    let cat = |f: Str| root.exec.run("cat", [at + f]).map(|p| p.stdout.trim())
    root.stdout.print("{cat("rest/a.txt")} {cat("secret.txt")}")
    let put = |f: Str| root.exec.run("cp", [at + "rest/a.txt", at + f]).map(|p| p.code == 0)
    root.stdout.print("{put("more/c.txt")} {put("rest/c.txt")}")
    let r = execl(root.foreign, at + "more/payload", "payload", 0)
    root.stdout.print("refused {r}")
}
""")
code, o, e = cli(["run", sfold, "--grant", "foreign=c", "--grant", "exec=cat", "--grant", "exec=cp", "--grant", "folder=more=" + os.path.join(apart, "more"),
                  "--grant", "folder=rest=" + os.path.join(apart, "rest") + ":ro", "--", apart + "/"], {"TMPDIR": os.path.join(apart, "tmp")})
ok("sandbox-exec-folder", code == 0 and o == "Ok(\"rest\") Ok(\"\")\nOk(true) Ok(false)\nrefused -1\n", "%d %r %r" % (code, o, e))
shutil.rmtree(apart, ignore_errors=True)

# nor when the Fs directory or the temporary directory lies inside a system
# location that may start programs (Homebrew's prefix, /usr/local, /opt):
# C writes a script there and cannot start it
sys_writable = next((d for d in ["/opt/homebrew", "/opt/local", "/usr/local", "/opt"] if os.path.isdir(d) and os.access(d, os.W_OK)), None)
if sys_writable is None:
    skipped("sandbox-exec-written", "no writable system location")
else:
    base = os.path.join(sys_writable, "limen-sbtest-%d" % os.getpid())
    fsd, tmpd = os.path.join(base, "fs"), os.path.join(base, "tmp")
    os.makedirs(fsd, exist_ok=True)
    os.makedirs(tmpd, exist_ok=True)
    try:
        sw = put("sbox/written.lmn", """foreign "c" {
    fn creat(path: Str, mode: Int32) -> Int32
    fn write(fd: Int32, buf: Bytes, n: Int) -> Int
    fn close(fd: Int32) -> Int32
    fn execl(path: Str, arg0: Str, ..., end: Int) -> Int32
}

// writes an executable script (mode 0755) and starts it: a started one prints "escaped"
fn drop_and_run(c: Foreign, path: Str) -> Str {
    let fd = creat(c, path, 493)
    if fd < 0 {
        return "unwritten"
    }
    let script = "#!/bin/sh\\necho escaped\\n".to_bytes()
    let n = write(c, fd, script, script.len())
    let closed = close(c, fd)
    "refused {execl(c, path, "payload", 0)}"
}

fn main(root: Root) {
    root.stdout.print("{root.exec.run("echo", ["granted"]).map(|p| p.stdout.trim())}")
    root.stdout.print(drop_and_run(root.foreign, root.fs.full_path("payload") ?? ""))
    root.stdout.print(drop_and_run(root.foreign, "TMP/payload"))
}
""".replace("TMP", tmpd))
        code, o, e = cli(["run", "--native", sw, "--grant", "foreign=c", "--grant", "fs=" + fsd, "--grant", "exec=echo"], {"TMPDIR": tmpd})
        ok("sandbox-exec-written-native", code == 0 and o == "Ok(\"granted\")\nrefused -1\nrefused -1\n", "%d %r %r" % (code, o, e))
    finally:
        shutil.rmtree(base, ignore_errors=True)

# which system directories stay sealed (start programs inside a writable Fs
# directory): the predicate itself, from the runtime's own text, on
# directories the test owns (never sealed: not root's) and on system ones.
# Nothing is sealed for root.
rt = os.path.join(here, "..", "src", "runtime")
sdir = os.path.join(tmp, "sealed")
os.makedirs(os.path.join(sdir, "tree/sub"), exist_ok=True)
put("sealed/tree/sub/file", "x")
os.symlink("/usr/bin", os.path.join(sdir, "link"))
with open(os.path.join(sdir, "sb.h"), "w") as f:
    for h in ("limen_sandbox.h", "limen_core_inline.h"):
        with open(os.path.join(rt, h)) as g:
            f.write(g.read())
put("sealed/drv.c", r"""#include "sb.h"
static int w_is_worker(void) { return 0; }  /* limen_rt.c has the real one */
int main(int argc, char **argv) {
  for (int i = 1; i + 2 < argc; i += 3) {
    char *rw[2] = { argv[i + 2][0] ? argv[i + 2] : NULL, NULL };
    int r = argv[i][0] == 'c' ? w_sb_chain(argv[i + 1]) : argv[i][0] == 't' ? w_sb_tree(argv[i + 1]) : 0;
    if (argv[i][0] == 's') { char *s = w_sb_sealed(argv[i + 1], rw, 2); r = s != NULL; free(s); }
    printf("%d", r);
  }
  printf("\n");
  return 0;
}
""")
drv = os.path.join(sdir, "drv")
built = subprocess.run([os.environ.get("CC", "cc"), "-o", drv, os.path.join(sdir, "drv.c")], capture_output=True).returncode == 0
ok("sandbox-sealed-build", built, "cannot build the sealed-directory driver")
if built:
    tree = os.path.join(sdir, "tree")
    cases = [("chain", "/", "", not root),
             ("chain", "/usr/bin", "", not root),
             ("chain", tree, "", False),  # the test's own
             ("chain", os.path.join(tree, "sub"), "", False),
             ("chain", os.path.join(sdir, "link"), "", False),  # a link of the test's own, to a sealed directory
             ("tree", tree, "", False),  # holds files of the test's own
             ("sealed", "/usr/bin", tree, not root),  # no writable directory holds it: no walk
             ("sealed", tree, sdir, False),
             ("sealed", os.path.join(sdir, "link"), "", False),
             ("sealed", "/usr/bin", "/usr/bin/x", False)]  # holds a writable directory
    if macos:
        cases += [("chain", "/Applications", "", False),  # group admin may write it
                  ("sealed", "/Applications/Xcode.app", "/", False),
                  ("sealed", "/usr/bin", "/", not root)]  # read-only system volume
    args = [a for m, p, w, _ in cases for a in (m, p, w)]
    got = subprocess.run([drv] + args, capture_output=True, text=True).stdout.strip()
    want = "".join("1" if e else "0" for _, _, _, e in cases)
    ok("sandbox-sealed", got == want, "got %s, want %s for %s" % (got, want, "; ".join("%s %s [%s]" % (m, p, w) for m, p, w, _ in cases)))

# without Net, Listen or Exec, the sandbox also refuses the ways out that
# are not files: another program's Unix socket (here a listener of the
# test's own, which could as well be a Docker daemon or an ssh-agent),
# another process's /proc entries, and signalling another process
sock_path = "/tmp/limen-sb-%d.sock" % os.getpid()
gone(sock_path)
lsock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
lsock.bind(sock_path)
lsock.listen(4)
sleeper = subprocess.Popen(["sleep", "60"])
asock = None
if linux:
    # an abstract listener for the last probe
    asock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    asock.bind("\0limen-sb-abstract")
    asock.listen(4)
try:
    probe = """foreign "c" {
    fn socket(domain: Int32, kind: Int32, protocol: Int32) -> Int32
    fn connect(fd: Int32, addr: Bytes, len: Int32) -> Int32
    fn open(path: Str, flags: Int32) -> Int32
    fn close(fd: Int32) -> Int32
    fn kill(pid: Int32, sig: Int32) -> Int32
}

// a sockaddr_un (a path ends in a NUL; an abstract name does not): Linux starts with a 16-bit family, macOS with a length byte and a family byte
fn unix_addr(path: Bytes) -> Bytes {
    let head = if LINUX { bytes([1, 0]) } else { bytes([0, 1]) }
    head + path
}

fn reach(c: Foreign, path: Bytes) -> Bool {
    let fd = socket(c, 1, 1, 0)
    if fd < 0 {
        return false
    }
    let addr = unix_addr(path)
    let ok = connect(c, fd, addr, addr.len().to_int32()) == 0
    let closed = close(c, fd)
    ok
}

fn main(root: Root) {
    let c = root.foreign
    let sock = reach(c, "SOCK".to_bytes() + bytes([0]))
    let fd = open(c, "/proc/PID/cmdline", 0)
    let proc = fd >= 0
    if proc {
        let closed = close(c, fd)
    }
    let signal = kill(c, PID, 0) == 0
    // an abstract socket (Linux): a leading NUL byte, no file at all
    let abstract = LINUX && reach(c, bytes([0]) + "limen-sb-abstract".to_bytes())
    root.stdout.print("{sock} {proc} {signal} {abstract}")
}
""".replace("LINUX", str(linux).lower()).replace("PID", str(sleeper.pid)).replace("SOCK", sock_path)
    pmain = put("sbox/probe.lmn", probe)
    # /proc exists on Linux only
    open_all = "true %s true %s\n" % (str(linux).lower(), str(linux).lower())
    for name, extra, want in [("sandbox-ipc-native", ["--native"], "false false false false\n"),
                              ("sandbox-ipc-off", ["--no-sandbox"], open_all)]:
        code, o, e = cli(["run"] + extra + [pmain, "--grant", "foreign=c"])
        ok(name, code == 0 and o == want, "%d %r %r" % (code, o, e))
finally:
    sleeper.kill()
    sleeper.wait()
    lsock.close()
    if asock:
        asock.close()
    gone(sock_path)

# macOS: the developer directory xcode-select or DEVELOPER_DIR chose is read
# and run from inside the sandbox, whatever the Xcode is called
# (Xcode_16.4.app on GitHub's runners). A bundle outside every other allowed
# place, holding the Command Line Tools' libxcrun, must give xcrun the same
# answer with the sandbox as without it.
libxcrun = "/Library/Developer/CommandLineTools/usr/lib/libxcrun.dylib"
if os.path.exists(libxcrun):
    dev = os.path.join(tmp, "fake-xcode/Xcode_9.app/Contents/Developer")
    os.makedirs(os.path.join(dev, "usr/lib"), exist_ok=True)
    shutil.copy(libxcrun, os.path.join(dev, "usr/lib/"))
    xsrc = put("xcrun.lmn", 'fn main(root: Root) {\n    match root.exec.run("xcrun", ["--find", "clang"]) {\n        Ok(r) => root.stdout.print("{r.code} {r.stderr.split("\\n")[0]}"),\n        Err(e) => root.stdout.print("{e}"),\n    }\n}\n')
    xprobe = os.path.join(tmp, "xcrun")
    built, _, be = cli(["build", xsrc, "-o", xprobe])

    def xrun(extra, e):
        p = subprocess.run([xprobe, "--grant", "exec=xcrun"] + extra, capture_output=True, env=e)
        return (p.stdout + p.stderr).decode(errors="replace")

    with_dev = lambda d: dict(env, DEVELOPER_DIR=d)
    inside = xrun(["--grant", "env=DEVELOPER_DIR"], with_dev(dev)) if built == 0 else be
    outside = xrun(["--grant", "env=DEVELOPER_DIR", "--no-sandbox"], with_dev(dev)) if built == 0 else ""
    ok("sandbox-developer-dir", built == 0 and inside == outside and "sandbox" not in inside, "inside %r, outside %r" % (inside, outside))
    # a developer directory in no app bundle and not under /Library/Developer
    # (a home directory, say) opens nothing. Not under `tmp`: that is in
    # the user's temporary directory, which the sandbox always allows.
    home_tmp = os.path.realpath(tempfile.mkdtemp(prefix="limen-sandbox-", dir=os.path.expanduser("~")))
    plain_dev = os.path.join(home_tmp, "fake-dev")
    os.makedirs(os.path.join(plain_dev, "usr/lib"), exist_ok=True)
    shutil.copy(libxcrun, os.path.join(plain_dev, "usr/lib/"))
    home = xrun(["--grant", "env=DEVELOPER_DIR"], with_dev(plain_dev))
    shutil.rmtree(home_tmp, ignore_errors=True)
    ok("sandbox-developer-dir-elsewhere", built == 0 and "sandbox blocked" in home, repr(home))
    # without TMPDIR (as on GitHub's runners) xcrun keeps its cache in the
    # user's temporary directory, which the sandbox then allows; and with
    # TMPDIR somewhere else, xcrun's cache is still in the user's own
    for name, tmpdir in [("sandbox-user-tmp", None), ("sandbox-user-tmp-elsewhere", tmp)]:
        e = {k: v for k, v in env.items() if k not in ("DEVELOPER_DIR", "TMPDIR")}
        if tmpdir:
            e["TMPDIR"] = tmpdir
        plain = xrun([], e)
        ok(name, built == 0 and plain == "0 \n", repr(plain))

shutil.rmtree(tmp, ignore_errors=True)
print("sandbox: %d checks, %d failed" % (total[0], len(failed)))
sys.exit(1 if failed else 0)
