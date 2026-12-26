#!/usr/bin/env python3
"""LIMEN_URING=1: a web server that sends its answers in batches through
io_uring, with clients that pipeline, read slowly, leave early or close
after their last request, and beside a handler that takes long.

  python3 test/uring.py LIMEN_EXE
"""
import glob, os, platform, select, signal, socket, subprocess, sys, tempfile, threading, time

limen = os.path.abspath(sys.argv[1]) if os.sep in sys.argv[1] else sys.argv[1]
failed = []
total = [0]
SMALL, BIG = b"hello, world\n", 1900
src = """use http

fn app(r: http.Raw, mut out: http.Reply) {
    if r.path_is("/slow") {
        let mut n = 1
        for i in 0..<150000000 {
            n = (n * 31 + i) %% 1000003
        }
        out.send(200, "text/plain", "slow {n}\\n")
    } else if r.path_is("/big") {
        out.send(200, "text/plain", "%s")
    } else {
        out.send(200, "text/plain", "hello, world\\n")
    }
}

fn main(root: Root) -> Result[(), IoError] {
    let l = root.listen.on(root.args().first() ?? "127.0.0.1:8080")?
    Err(http.serve_raw(l, app))
}
""" % ("b" * BIG)


def ok(name, cond, msg=""):
    total[0] += 1
    if not cond:
        failed.append(name)
        print("FAIL %s: %s" % (name, msg))


def req(path="/", close=False):
    return ("GET %s HTTP/1.1\r\nHost: x\r\n%s\r\n" % (path, "Connection: close\r\n" if close else "")).encode()


class Server:
    def __init__(self, exe, threads, uring):
        with socket.socket() as s:
            s.bind(("127.0.0.1", 0))
            self.port = s.getsockname()[1]
        at = "127.0.0.1:%d" % self.port
        self.p = subprocess.Popen([exe, "--grant", "listen=" + at, "--", at], env=dict(os.environ, LIMEN_THREADS=str(threads), LIMEN_URING=uring))
        end = time.time() + 20
        while True:
            try:
                self.conn().close()
                return
            except OSError:
                if time.time() > end or self.p.poll() is not None:
                    raise
                time.sleep(0.02)

    def conn(self, rcvbuf=0):
        s = socket.socket()
        if rcvbuf:
            s.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, rcvbuf)
        s.settimeout(60)
        s.connect(("127.0.0.1", self.port))
        return s

    def rings(self):
        n = 0
        for f in glob.glob("/proc/%d/fd/*" % self.p.pid):
            try:
                n += "io_uring" in os.readlink(f)
            except FileNotFoundError:   # closed meanwhile
                pass
        return n


def answers(s, n, body=SMALL):
    """How many answers came, reading until there are n or the server closes."""
    got = b""
    while got.count(body) < n:
        more = s.recv(1 << 16)
        if not more:
            break
        got += more
    return got.count(body)


def check(exe, threads, uring):
    v = Server(exe, threads, uring)
    try:
        talk(v, "%d threads, LIMEN_URING=%s: " % (threads, uring), threads, uring)
    finally:
        v.p.kill()
        v.p.wait()


def talk(v, say, threads, uring):
    if uring == "1":
        ok(say + "a ring for each thread", v.rings() == threads, "%d rings" % v.rings())
    else:
        ok(say + "no rings", v.rings() == 0, "%d rings" % v.rings())
    s = v.conn()
    ok(say + "one at a time", all(s.sendall(req()) or answers(s, 1) == 1 for _ in range(200)))
    for n in (10, 500):
        s.sendall(req() * n)
        ok(say + "%d at once on a connection" % n, answers(s, n) == n)

    for _ in range(200):   # gone before the answer
        c = v.conn()
        c.sendall(req())
        c.close()

    def many(out):
        c, n = v.conn(), 0
        for _ in range(200):
            c.sendall(req())
            n += answers(c, 1)
        out.append(n)
    out = []
    ts = [threading.Thread(target=many, args=(out,)) for _ in range(32)]
    [t.start() for t in ts]
    [t.join() for t in ts]
    ok(say + "32 connections at once", out == [200] * 32, out)

    # one that sends and does not read holds up nobody, and gets all of it
    z = v.conn()
    z.setblocking(False)
    piece, left, sent, end = req() * 50, b"", 0, time.time() + 1.5
    while time.time() < end:
        try:
            left = left or piece
            k = z.send(left)
            left, sent = left[k:], sent + k
        except BlockingIOError:
            time.sleep(0.005)
    s.sendall(req())
    ok(say + "others beside one that does not read", answers(s, 1) == 1)
    z.setblocking(True)
    z.settimeout(60)
    n = sent // len(req())
    ok(say + "a slow reader gets every answer", answers(z, n) == n)

    # the last answers are not cut off when the connection closes after them
    cut = []

    def last(n):
        c, got = v.conn(4096), 0
        for i in range(n):
            c.sendall(req("/big", i == n - 1))
        time.sleep(0.05)
        try:
            while True:
                more = c.recv(65536)
                if not more:
                    break
                got += more.count(b"b")
        except OSError as e:
            got = repr(e)
        if got != n * BIG:
            cut.append((n, got))
    for first in range(1, 129, 16):
        ts = [threading.Thread(target=last, args=(n,)) for n in range(first, first + 16)]
        [t.start() for t in ts]
        [t.join() for t in ts]
    ok(say + "all of it before the close", not cut, cut[:4])

    # quick answers do not wait for a slow handler that came after them
    cs = [v.conn() for _ in range(31)]
    for _ in range(100):
        [c.sendall(req()) for c in cs]
        [answers(c, 1) for c in cs]
    os.kill(v.p.pid, signal.SIGSTOP)
    time.sleep(0.05)
    [c.sendall(req()) for c in cs[:30]]
    cs[30].sendall(req("/slow"))
    time.sleep(0.05)
    os.kill(v.p.pid, signal.SIGCONT)
    order, left = [], cs[:]
    while left:
        ready = select.select(left, [], [], 60)[0]
        if not ready:
            break
        for c in ready:
            c.recv(4096)
            order.append(c)
            left.remove(c)
    ok(say + "quick answers before a slow one", len(order) == 31 and order[-1] is cs[30], "the slow one came %dth of %d" % (order.index(cs[30]) + 1 if cs[30] in order else 0, len(order)))
    ok(say + "still up", v.p.poll() is None, v.p.poll())


if platform.system() != "Linux":
    print("io_uring: only on Linux")
    sys.exit(0)
try:
    with open("/proc/sys/kernel/io_uring_disabled") as f:
        off = f.read().strip() != "0"
except OSError:
    off = False
with tempfile.TemporaryDirectory(prefix="limen-uring-") as tmp:
    exe = os.path.join(tmp, "server")
    with open(exe + ".lmn", "w") as f:
        f.write(src)
    subprocess.run([limen, "build", exe + ".lmn", "-o", exe], check=True, stdout=subprocess.DEVNULL)
    if off:
        print("skipped: this system has io_uring turned off")
    for threads in (1, 2, 4):
        for uring in "0" if off else "01":
            check(exe, threads, uring)
print("%d checks, %d failed" % (total[0], len(failed)))
sys.exit(1 if failed else 0)
