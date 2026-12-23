#!/usr/bin/env python3
"""`limen run --watch` (selfhost/watch.lmn), driven as a person would: save
files, see what runs, press Ctrl-C.

  python3 test/watch.py [LIMEN]      _build/limen unless given
"""

import os
import pty
import queue
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))
LIMEN = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else os.path.join(HERE, "..", "_build", "limen"))
WAIT = int(os.environ.get("WATCH_WAIT", "60"))
CACHE = tempfile.mkdtemp(prefix="limen-watch-cache-")


class Watched:
    """`limen run --watch ARGS` in a directory of its own holding `files`."""

    def __init__(self, files, args, env=None, tty=False):
        self.dir = os.path.realpath(tempfile.mkdtemp(prefix="limen-watch-"))
        for name, text in files.items():
            self.save(name, text)
        e = dict(os.environ, LIMEN_CACHE=CACHE)
        e.pop("LIMEN_STAMP", None)
        e.update(env or {})
        cmd = [LIMEN, "run", "--watch"] + args
        self.master = None
        if tty:
            pid, self.master = pty.fork()
            if pid == 0:
                os.chdir(self.dir)
                os.execve(LIMEN, cmd, e)
            self.pid, self.p, out = pid, None, os.fdopen(os.dup(self.master), "rb", 0)
        else:
            self.p = subprocess.Popen(cmd, cwd=self.dir, env=e, stdin=subprocess.PIPE,
                                      stdout=subprocess.PIPE, stderr=subprocess.STDOUT, bufsize=0)
            self.pid, out = self.p.pid, self.p.stdout
        self.lines, self.seen = queue.Queue(), []
        threading.Thread(target=self.read, args=(out,), daemon=True).start()

    def read(self, out):
        buf = b""
        while True:
            try:
                b = out.read(4096)
            except OSError:   # the terminal's other end is gone
                b = b""
            if not b:
                break
            buf += b
            *whole, buf = buf.split(b"\n")
            for l in whole:
                self.lines.put(l.decode().rstrip("\r"))
        self.lines.put(None)

    def save(self, name, text):
        path = os.path.join(self.dir, name)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        # as editors do: a new file put in the old one's place
        with open(path + "~", "w") as f:
            f.write(text)
        os.rename(path + "~", path)

    def until(self, text):
        """Read lines until one has `text`; the lines read."""
        got, end = [], time.time() + WAIT
        while True:
            try:
                l = self.lines.get(timeout=max(0.01, end - time.time()))
            except queue.Empty:
                l = None
            if l is None:
                raise AssertionError("no line with %r in: %s" % (text, "\n".join(self.seen + got)))
            got.append(l)
            if text in l:
                self.seen += got
                return got

    def quiet(self, secs):
        """That nothing is printed for `secs`."""
        try:
            l = self.lines.get(timeout=secs)
        except queue.Empty:
            return
        raise AssertionError("printed %r after: %s" % (l, "\n".join(self.seen)))

    def ended(self):
        """Its exit status, waiting for it."""
        end = time.time() + WAIT
        while time.time() < end:
            if self.p:
                code = self.p.poll()
                if code is not None:
                    return code
            else:
                pid, st = os.waitpid(self.pid, os.WNOHANG)
                if pid:
                    self.pid = None
                    return os.WEXITSTATUS(st) if os.WIFEXITED(st) else -os.WTERMSIG(st)
            time.sleep(0.02)
        raise AssertionError("still running after: %s" % "\n".join(self.seen))

    def close(self):
        if self.p and self.p.poll() is None or not self.p and self.pid:
            os.kill(self.pid, signal.SIGTERM)
            self.ended()
        if self.master is not None:
            os.close(self.master)
        shutil.rmtree(self.dir, ignore_errors=True)


def says(what):
    return 'fn main(root: Root) {\n    root.stdout.print("%s")\n}\n' % what


def server(port, what):
    """A program that holds a port and says when it was told to stop."""
    return '''fn main(root: Root) -> Result[(), IoError] {
    let l = root.listen.on("127.0.0.1:%d")?
    root.stdout.print("%s up")
    let _ = root.signals.stop_requested().recv()
    root.clock.sleep(300ms)
    root.stdout.print("%s down")
    let _ = l
    Ok(())
}
''' % (port, what, what)


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def program(env):
    """A program that ends, its modules, what it embeds, and mistakes."""
    main = 'use part\n\nfn main(root: Root) {\n    root.stdout.print("main1 {part.name()} {embed("t.txt").trim()} {root.args()}")\n}\n'
    part = 'pub fn name() -> Str {\n    "%s"\n}\n'
    w = Watched({"app.lmn": main, "part.lmn": part % "part1", "t.txt": "text1"}, ["app.lmn", "--", "--watch", "x"], env)
    try:
        w.until('main1 part1 text1 ["--watch", "x"]')
        w.until("ended with status 0; waiting for a change")
        w.save("app.lmn", main.replace("main1", "main2"))
        w.until("app.lmn changed")
        w.until("main2 part1 text1")
        w.until("ended")
        w.save("part.lmn", part % "part2")
        w.until("part.lmn changed")
        w.until("main2 part2 text1")
        w.until("ended")
        w.save("t.txt", "text2")
        w.until("t.txt changed")
        w.until("main2 part2 text2")
        w.until("ended")
        # saved as it was, and a file that is not the program's
        w.save("part.lmn", part % "part2")
        w.save("other.txt", "x")
        w.quiet(1)
        # a type error, a syntax error, a module that is not there yet
        w.save("part.lmn", 'pub fn name() -> Str {\n    3\n}\n')
        w.until("E0201")
        w.until("waiting for a change")
        w.quiet(1)
        w.save("part.lmn", "pub fn name( {\n")
        w.until("error[")
        w.until("waiting for a change")
        w.quiet(1)
        w.save("part.lmn", "use late\n\npub fn name() -> Str {\n    late.name()\n}\n")
        w.until("error[")
        w.until("waiting for a change")
        w.quiet(1)
        w.save("late.lmn", part % "late")
        w.until("main2 late text2")
        w.until("ended")
        # gone, and back
        os.remove(os.path.join(w.dir, "app.lmn"))
        w.until("waiting for a change")
        w.save("app.lmn", main.replace("main1", "main3"))
        w.until("main3 late text2")
        w.until("ended")
        w.save("app.lmn", "fn main(root: Root) -> Int {\n    let _ = root\n    7\n}\n")
        w.until("ended with status 7")
        os.kill(w.pid, signal.SIGINT)
        assert w.ended() == 0
    finally:
        w.close()


def stamped():
    program({})


def unstamped():
    program({"LIMEN_STAMP": "off"})


def servers():
    """One that listens: the old program has ended when the new one starts,
    a mistake leaves it running, and grants come from limen.toml too."""
    port = free_port()
    toml = '[package]\nname = "app"\nversion = "0.1.0"\n\n[grants]\nlisten = ["%s"]\n'
    w = Watched({"app.lmn": server(port, "one"), "limen.toml": toml % "127.0.0.1:1"}, ["app.lmn"])
    try:
        w.until("ended with status 1")
        w.save("limen.toml", toml % ("127.0.0.1:%d" % port))
        w.until("limen.toml changed")
        w.until("one up")
        w.save("app.lmn", server(port, "two"))
        w.until("one down")
        w.until("two up")
        w.save("app.lmn", server(port, "three") + "oops")
        w.until("the program built before goes on; waiting for a change")
        socket.create_connection(("127.0.0.1", port)).close()
        w.quiet(1)
        w.save("app.lmn", server(port, "three"))
        w.until("two down")
        w.until("three up")
        os.kill(w.pid, signal.SIGTERM)
        w.until("three down")
        assert w.ended() == 0
    finally:
        w.close()


def stubborn():
    """A program that takes no notice of SIGTERM is killed."""
    deaf = '''fn main(root: Root) {
    let stop = root.signals.stop_requested()
    root.stdout.print("deaf")
    let _ = stop.recv()
    root.clock.sleep(60s)
}
'''
    w = Watched({"app.lmn": deaf}, ["app.lmn"])
    try:
        w.until("deaf")
        w.save("app.lmn", says("hears"))
        t0 = time.time()
        w.until("hears")
        assert 4 < time.time() - t0 < 30, time.time() - t0
    finally:
        w.close()


def terminal():
    """On a terminal: the program reads it, and a Ctrl-C lets it end as it
    would alone."""
    port = free_port()
    ask = '''fn main(root: Root) {
    root.stdout.print("name?")
    let name = root.stdin.read_line() ?? "nobody"
    root.stdout.print("hello {name}")
}
'''
    w = Watched({"app.lmn": ask}, ["--grant", "listen=127.0.0.1:%d" % port, "app.lmn"], tty=True)
    try:
        w.until("name?")
        os.write(w.master, b"ann\n")
        w.until("hello ann")
        w.until("ended with status 0")
        w.save("app.lmn", server(port, "one"))
        w.until("one up")
        os.write(w.master, b"\x03")
        w.until("one down")
        assert w.ended() == 0
    finally:
        w.close()


def usage():
    def run(*args):
        r = subprocess.run([LIMEN, "run", "--watch"] + list(args), stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=WAIT)
        return r.returncode, r.stderr
    for args, want in [([], "run needs exactly one FILE"), (["a.lmn", "--grant", "bad=1"], "unknown grant"), (["/nowhere/a.lmn"], "no such file")]:
        code, err = run(*args)
        assert code == 2 and want in err, (args, code, err)


def main():
    failed = []

    def one(t):
        try:
            t()
        except Exception as e:
            failed.append(t.__name__)
            print("FAIL %s: %s: %s" % (t.__name__, type(e).__name__, e), flush=True)

    ts = [threading.Thread(target=one, args=(t,)) for t in [stamped, unstamped, servers, stubborn, usage]]
    for t in ts:
        t.start()
    for t in ts:
        t.join()
    # (forks, so with no other thread at work)
    one(terminal)
    shutil.rmtree(CACHE, ignore_errors=True)
    print("watch: %d of 6 failed" % len(failed) if failed else "watch: ok")
    sys.exit(1 if failed else 0)


main()
