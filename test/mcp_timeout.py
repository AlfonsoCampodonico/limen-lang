#!/usr/bin/env python3
"""A program or a test that never ends, sent to `limen mcp` with a time limit:
when the answer comes, every process the call started is gone, however deep
(the shell that keeps the time, `limen run`, the C compiler, the program).
So it is when the program ends by itself, and when Ctrl-C ends the server in
the middle of a call.
Usage: python3 test/mcp_timeout.py LIMEN_EXE"""
import json, os, signal, subprocess, sys, threading, time

# in a session of its own, so that a signal to its process group is Ctrl-C
p = subprocess.Popen([sys.argv[1], "mcp"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, start_new_session=True)


def processes():
    """pid -> (parent, command), without those that ended and wait to be reaped."""
    table = {}
    for line in subprocess.run(["ps", "-A", "-o", "pid=,ppid=,stat=,args="], stdout=subprocess.PIPE, check=True).stdout.decode(errors="replace").splitlines():
        f = line.split(None, 3)
        if len(f) == 4 and not f[2].startswith("Z"):
            table[int(f[0])] = (int(f[1]), f[3])
    return table


def below(table, root):
    """The processes [root] started, and those they started."""
    found, level = {}, {root}
    while level:
        level = {pid for pid, (parent, _) in table.items() if parent in level and pid not in found}
        found.update((pid, table[pid][1]) for pid in level)
    return found


def program_in(seen):
    """Whether the program itself ran, not only what builds it. (macOS's ps
    says `(program)` when it cannot read the arguments of a process.)"""
    return any("/program" in what.split(" ")[0] or what == "(program)" for what in seen.values())


def call(tool, source, timeout, interrupt=False):
    """The tool's answer, and every process seen under the server meanwhile.
    With [interrupt], Ctrl-C once the program runs."""
    seen, done = {}, threading.Event()

    def watch():
        sent = False
        while not done.is_set():
            seen.update(below(processes(), p.pid))
            if interrupt and not sent and program_in(seen):
                os.killpg(p.pid, signal.SIGINT)
                sent = True
            time.sleep(0.05)

    watcher = threading.Thread(target=watch)
    watcher.start()
    msg = {"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": tool, "arguments": {"source": source, "timeout_seconds": timeout}}}
    p.stdin.write((json.dumps(msg) + "\n").encode())
    p.stdin.flush()
    line = p.stdout.readline()
    done.set()
    watcher.join()
    return json.loads(line)["result"]["content"][0]["text"] if line else None, seen


def all_gone(tool, seen):
    """Whether none of [seen] still runs, once the killed ones had time to
    go. Those that do are named, and stopped."""
    for _ in range(40):
        now = processes()
        alive = [pid for pid, what in seen.items() if pid in now and now[pid][1] == what]
        if not alive:
            return True
        time.sleep(0.05)
    for pid in alive:
        print("%s left process %d running: %s" % (tool, pid, seen[pid]))
        os.kill(pid, signal.SIGKILL)
    return False


programs = {
    "limen_run": "fn main() {\n    while true {\n    }\n}\n",
    "limen_test": 'test "never ends" {\n    let mut n = 0\n    while true {\n        n = (n + 1) % 7\n    }\n}\n',
}
ok = True
for tool, source in programs.items():
    # 1 s can go by in the C compiler on a busy machine or with a cold
    # cache: nothing may be left then either, and the next try has longer
    for timeout in (1, 5, 20, 60):
        reply, seen = call(tool, source, timeout)
        assert reply and reply.startswith("timed out after %d s" % timeout), reply
        ok = all_gone(tool, seen) and ok
        if program_in(seen):
            break
    assert program_in(seen), "%s: the program never started: %r" % (tool, seen)
reply, seen = call("limen_run", "fn main() {\n}\n", 60)
assert reply and reply.startswith("exit 0"), reply
ok = all_gone("a program that ends", seen) and ok
reply, seen = call("limen_run", programs["limen_run"], 60, interrupt=True)
assert reply is None and program_in(seen), (reply, seen)
assert p.wait(timeout=5) != 0
ok = all_gone("Ctrl-C", seen) and ok
if not ok:
    sys.exit(1)
print("mcp timeout: ok")
