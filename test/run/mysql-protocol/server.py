"""A MySQL server that says only what mysql-protocol.lmn asks for, a few
bytes at a time, so that every message arrives in pieces. What the client
sends is checked: a wrong byte ends the connection with an error saying so."""
import hashlib
import socket
import struct
import threading

NONCE = b"0123456789abcdefghij"
PASSWORD = b"p@ss"


def lenenc(b):
    if len(b) < 251:
        return bytes([len(b)]) + b
    return b"\xfc" + struct.pack("<H", len(b)) + b


def ok(changed=0, last=0, status=2):
    return bytes([0, changed, last]) + struct.pack("<HH", status, 0)


def eof(status=2):
    return b"\xfe" + struct.pack("<HH", 0, status)


def err(code, state, text):
    return b"\xff" + struct.pack("<H", code) + b"#" + state + text


def column(name, kind, flags=0, charset=63, decimals=0):
    return b"".join(lenenc(x) for x in (b"def", b"", b"", b"", name, b"")) + b"\x0c" + struct.pack("<HIBHBH", charset, 0, kind, flags, decimals, 0)


class Client:
    def __init__(self, sock):
        self.sock = sock
        self.seq = 0

    def exact(self, n):
        out = b""
        while len(out) < n:
            more = self.sock.recv(n - len(out))
            if not more:
                raise EOFError
            out += more
        return out

    def read(self):
        head = self.exact(4)
        self.seq = head[3] + 1
        return self.exact(int.from_bytes(head[:3], "little"))

    def send(self, *messages):
        data = b""
        for m in messages:
            data += len(m).to_bytes(3, "little") + bytes([self.seq % 256]) + m
            self.seq += 1
        for i in range(0, len(data), 7):
            self.sock.sendall(data[i:i + 7])


def sha(b):
    return hashlib.sha256(b).digest()


P = 2 ** 255 - 19
ORDER = 2 ** 252 + 27742317777372353535851937790883648493
D = -121665 * pow(121666, -1, P) % P
BASE = (15112221349535400772501151409588531511454012693041857206046113283949847762202, 4 * pow(5, -1, P) % P)


def add(p, q):
    (a, b), (c, d) = p, q
    t = D * a * b * c * d % P
    return (a * d + c * b) * pow(1 + t, -1, P) % P, (b * d + a * c) * pow(1 - t, -1, P) % P


def times(n):
    r, q = (0, 1), BASE
    while n:
        if n & 1:
            r = add(r, q)
        q = add(q, q)
        n >>= 1
    return (r[1] | (r[0] & 1) << 255).to_bytes(32, "little")


def number(b):
    return int.from_bytes(b, "little")


def signature(password, nonce):
    """MariaDB's client_ed25519: Ed25519 with the password as the secret."""
    h = hashlib.sha512(password).digest()
    a = number(h[:32]) & ((1 << 254) - 8) | 1 << 254
    r = number(hashlib.sha512(h[32:] + nonce).digest()) % ORDER
    first = times(r)
    k = number(hashlib.sha512(first + times(a) + nonce).digest())
    return first + ((r + k * a) % ORDER).to_bytes(32, "little")


def kept(c, m, state):
    """`select kept ?`, which the client is to keep prepared: each answer is
    how many times it was prepared so far. Its third run is refused as MySQL
    refuses a statement whose tables changed."""
    if m[0] == 22:
        state["id"] += 1
        c.send(b"\0" + struct.pack("<IHHBH", state["id"], 1, 1, 0, 0), column(b"?", 253), eof(), column(b"n", 3), eof())
        return
    if m[1:5] != struct.pack("<I", state["id"]):
        c.send(err(1243, b"HY000", b"unknown statement"))
        return
    state["runs"] += 1
    if state["runs"] == 3:
        c.send(err(1615, b"HY000", b"prepare it again"))
    else:
        c.send(b"\x01", column(b"n", 3), eof(), b"\0\0" + struct.pack("<i", state["id"] - 9), eof())


def serve(sock):
    sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    c = Client(sock)
    can = 0x81ffffff & ~0x800
    c.send(b"\x0a8.4.0\0" + struct.pack("<I", 7) + NONCE[:8] + b"\0" + struct.pack("<HBHH", can & 0xffff, 255, 2, can >> 16) + b"\x15" + b"\0" * 10 + NONCE[8:] + b"\0caching_sha2_password\0")
    hello = c.read()
    user, rest = hello[32:].split(b"\0", 1)
    proof, rest = rest[1:1 + rest[0]], rest[1 + rest[0]:]
    if user == b"switched":
        c.send(b"\xfemysql_native_password\0" + NONCE[::-1] + b"\0")
        got = c.read()
        once = hashlib.sha1(PASSWORD).digest()
        want = bytes(a ^ b for a, b in zip(once, hashlib.sha1(NONCE[::-1] + hashlib.sha1(once).digest()).digest()))
        c.send(ok() if got == want else err(1045, b"28000", b"wrong proof"))
    elif user == b"unknown":
        c.send(b"\xfedialog\0" + NONCE + b"\0")
        return
    elif user == b"signs":
        nonce = bytes(range(200, 232))
        c.send(b"\xfeclient_ed25519\0" + nonce + b"\0")
        c.send(ok() if c.read() == signature(PASSWORD, nonce) else err(1045, b"28000", b"wrong proof"))
    else:
        want = bytes(a ^ b for a, b in zip(sha(PASSWORD), sha(sha(sha(PASSWORD)) + NONCE)))
        if proof != want or rest != b"app\0caching_sha2_password\0":
            c.send(err(1045, b"28000", b"wrong proof"))
            return
        if user == b"cold":
            c.send(b"\x01\x04")
            return
        c.send(b"\x01\x03", ok())
    state = {"id": 9, "runs": 0}
    closed = []
    while True:
        m = c.read()
        if m[0] == 1:
            return
        if m[0] == 14:
            c.send(ok())
        elif m[0] == 3:
            text = m[1:]
            if text == b"use other":
                c.send(ok(len(closed)))
                continue
            if text == b"rows":
                wide = b"w" * 300
                c.send(b"\x04", column(b"n", 3), column(b"u", 8, 32), column(b"t", 253, 0, 255), column(b"b", 252),
                       eof(),
                       lenenc(b"-7") + lenenc(b"18446744073709551615") + lenenc(wide) + lenenc(b"\0\xff"),
                       b"\xfb\xfb\xfb\xfb",
                       eof())
            elif text == b"two":
                c.send(b"\x01", column(b"a", 3), eof(10), lenenc(b"1"), eof(10), ok(5, 9))
            elif text == b"file":
                c.send(b"\xfb/etc/passwd")
            elif text == b"cut":
                c.send(b"\x01", column(b"a", 3))
                return
            else:
                c.send(err(1064, b"42000", b"no such statement"))
        elif m == b"\x16select kept ?" or m[0] == 23:
            kept(c, m, state)
        elif m[0] == 25:
            closed.append(m[1:])
        elif m[0] == 22:
            wanted = m.count(b"?")
            c.send(b"\0" + struct.pack("<IHHBH", 5, 2, wanted, 0, 0), *[column(b"?", 253)] * wanted, eof(),
                   column(b"d", 12, 0, 63, 3), column(b"f", 5), eof())
            m = c.read()
            if m[0] == 25:
                continue
            want = (b"\x17" + struct.pack("<IBI", 5, 0, 1) + b"\x02\x01" + b"\x08\x00" b"\x06\x00" b"\x08\x80" b"\x05\x00" b"\xfd\x00" b"\xfc\x00"
                    + struct.pack("<q", -2) + b"\xff" * 8 + struct.pack("<d", 0.25) + b"\x02hi" + b"\x01\0")
            if m != want:
                c.send(err(1, b"HY000", b"not the parameters: " + m.hex().encode()))
            else:
                c.send(b"\x02", column(b"d", 12, 0, 63, 3), column(b"f", 5), eof(),
                       b"\0\0" + b"\x0b" + struct.pack("<HBBBBBI", 2024, 2, 29, 1, 2, 3, 45000) + struct.pack("<d", 1.5),
                       b"\0\x08" + b"\x04" + struct.pack("<HBB", 7, 1, 1),
                       eof())
            c.seq = 0
            if c.read() != b"\x19" + struct.pack("<I", 5):
                return
        else:
            c.send(err(1047, b"08S01", b"unknown command"))


def run(sock):
    try:
        serve(sock)
    except (EOFError, OSError):
        pass
    sock.close()


listener = socket.create_server(("127.0.0.1", 0))
print(listener.getsockname()[1], flush=True)
while True:
    threading.Thread(target=run, args=(listener.accept()[0],), daemon=True).start()
