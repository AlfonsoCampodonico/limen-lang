"""A small NATS server: subscriptions with wildcards and queue groups, headers
and the 503 for a request that nobody answers. `cut` ends the connection that
publishes to it, and `test.pings` is answered with how many pings of the
server were answered."""
import json
import socket
import threading

lock = threading.Lock()
subs = []  # (connection, subject's words, queue, sid)
turn = [0]


class Conn:
    def __init__(self, sock):
        self.sock = sock
        self.f = sock.makefile("rb")
        self.pongs = 0

    def send(self, data):
        try:
            self.sock.sendall(data)
        except OSError:
            pass


def covers(pattern, words):
    for i, p in enumerate(pattern):
        if p == b">":
            return len(words) > i
        if i >= len(words) or p not in (b"*", words[i]):
            return False
    return len(pattern) == len(words)


def deliver(subject, reply, head, data):
    """To every subscription, and to one of each queue group."""
    words = subject.split(b".")
    with lock:
        to = [s for s in subs if covers(s[1], words)]
        groups = {}
        for s in to:
            if s[2]:
                groups.setdefault(s[2], []).append(s)
        turn[0] += 1
        chosen = [s for s in to if not s[2]] + [g[turn[0] % len(g)] for g in groups.values()]
        for conn, _, _, sid in chosen:
            r = reply + b" " if reply else b""
            if head:
                conn.send(b"HMSG %s %s %s%d %d\r\n%s%s\r\n" % (subject, sid, r, len(head), len(head) + len(data), head, data))
            else:
                conn.send(b"MSG %s %s %s%d\r\n%s\r\n" % (subject, sid, r, len(data), data))
    return bool(chosen)


def serve(c):
    c.send(b"INFO " + json.dumps({"server_id": "S", "version": "2.10.0", "proto": 1, "headers": True, "max_payload": 1000, "auth_required": True}).encode() + b"\r\n")
    while True:
        line = c.f.readline()
        if not line:
            return
        words = line.split()
        what = words[0].upper()
        if what == b"CONNECT":
            if json.loads(line[8:]).get("pass") != "s3cret":
                c.send(b"-ERR 'Authorization Violation'\r\n")
                return
            # answered by whoever reads
            c.send(b"PING\r\n")
        elif what == b"PING":
            c.send(b"PONG\r\n")
        elif what == b"PONG":
            c.pongs += 1
        elif what == b"SUB":
            with lock:
                subs.append((c, words[1].split(b"."), words[2] if len(words) == 4 else b"", words[-1]))
        elif what == b"UNSUB" and len(words) == 2:
            with lock:
                subs[:] = [s for s in subs if s[0] is not c or s[3] != words[1]]
        elif what in (b"PUB", b"HPUB"):
            n = int(words[-1])
            body = c.f.read(n + 2)[:n]
            h = int(words[-2]) if what == b"HPUB" else 0
            reply = words[2] if len(words) == (5 if h else 4) else b""
            if words[1] == b"cut":
                return
            if words[1] == b"test.pings":
                deliver(reply, b"", b"", b"%d" % c.pongs)
            elif not deliver(words[1], reply, body[:h], body[h:]) and reply:
                deliver(reply, b"", b"NATS/1.0 503\r\n\r\n", b"")


def run(sock):
    c = Conn(sock)
    try:
        serve(c)
    except (OSError, ValueError, IndexError):
        pass
    with lock:
        subs[:] = [s for s in subs if s[0] is not c]
    try:
        sock.shutdown(socket.SHUT_RDWR)
    except OSError:
        pass
    sock.close()


listener = socket.create_server(("127.0.0.1", 0))
print(listener.getsockname()[1], flush=True)
while True:
    threading.Thread(target=run, args=(listener.accept()[0],), daemon=True).start()
