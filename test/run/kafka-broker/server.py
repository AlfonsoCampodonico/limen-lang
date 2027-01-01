"""A Kafka broker in memory, as much of one as std kafka needs: a topic's
partitions are lists of batches, which it checks as Kafka does (the checksum,
the producer's numbers). What goes wrong goes by the topic's name:
`lost` keeps its first batch and hangs up without an answer, `moved` says
once that another broker leads it, `small` takes no batch over 500 bytes, and
`refused` nothing. `packed` holds batches that Java's client wrote, one of
each way of packing."""
import base64
import socket
import struct
import threading
import time

PACKED = [
    # gzip
    "AAAAAAAAAAAAAAERAAAAAAJGUl+4AAEAAAATAAABotIYWYIAAAGi0hhZjwAAAAAAAAAgAAAAAAAAAAAAFB+LCAAAAAAAAP+l0rsKwlAQhOETWY"
    "KIiIiEEEQOIlYWObnncQKKymIEI9iKj5DC53Wz9jbTDfzwVdN7xhji+OU9zkfbNdejfd7uh842p+bS2qY9/Nbe/u82Nr1nghGxgymnFBEnMJUM"
    "VOgTpzCVKjUmzmAqU2pCnMNUrtSUuICpQqkZcQlTpVJz4gqmKqUWxDVM1eYj1NJnF7/hj8aKBYI5HHOKhYIlOJYoFgmW4liq2EqwDMeyAYvWgu"
    "U4litmBStwrFBsI1iJY6ViW8EqHKsU2wlW41htvoutscXwBQAA",
    # snappy
    "AAAAAAAAAAAAAAGQAAAAAAJ063ZlAAIAAAATAAABotIYZIcAAAGi0hhkpwAAAAAAAAAhAAAAAAAAAAAAFIJTTkFQUFkAAAAAAQAAAAEAAAFL8A"
    "uIkgEAAAAEazCAAXRoZSBzYW1lIHdvcmRzIGFnYWluIGFuZCAFCgQsIHYgACggMACSAQA+AgRrMe5LAAVLADEFSwwEBGsy7ksABUsAMgVLDAYE"
    "azPuSwAFSwAzBUsMCARrNO5LAAVLADQFSwwKBGs17ksABUsANQVLDAwEazbuSwAFSwA2BUsMDgRrN+5LAAVLADcBSxBAEARrOO5LAAVLADgFSw"
    "wSBGs57ksABUssOQCWAQBAFAZrMTCC/u8CBDEwBU0QFgZrMTHuTQAJTQAxBU0QGAZrMTLuTQAJTQAyBU0QGgZrMTPuTQAJTQAzBU0QHAZrMTTu"
    "TQAJTQA0BU0QHgZrMTXuTQAJTQA1BU0QIAZrMTbuTQAJTQA2BU0QIgZrMTfuTQAJTQA3BU0QJAZrMTjuTQAJTQA4BU0QJgZrMTnuTQAJTQQ5AA"
    "==",
    # lz4
    "AAAAAAAAAAAAAAFoAAAAAALJXF0yAAMAAAATAAABotIYb10AAAGi0hhveAAAAAAAAAAiAAAAAAAAAAAAFAQiTRhgQIIoAQAA8hOSAQAAAARrMI"
    "ABdGhlIHNhbWUgd29yZHMgYWdhaW4gYW5kCgAvLCAgAAu/IDAAkgEANAIEazFLAC4RMUsATwQEazJLAC4RMksATwYEazNLAC4QM0sAXzYIBGs0"
    "SwAuETRLAE8KBGs1SwAuETVLAE8MBGs2SwAuETZLAE8OBGs3SwAuETdLAE8QBGs4SwAuEThLAE8SBGs5SwAuzzkAlgEANhQGazEwgu8CLSExME"
    "0AXxYGazExTQAvETFNAF8YBmsxMk0ALxEyTQBfGgZrMTNNAC8RM00AXxwGazE0TQAvETRNAF8eBmsxNU0ALxE1TQBfIAZrMTZNAC8RNk0AXyIG"
    "azE3TQAvETdNAF8kBmsxOE0ALxE4TQBfJgZrMTlNACxQbiAxOQAAAAAA",
    # zstd
    "AAAAAAAAAAAAAAEOAAAAAALNGS7bAAQAAAATAAABotIYefQAAAGi0hh6CAAAAAAAAAAjAAAAAAAAAAAAFCi1L/0AWIwGANKJIiZAa6sDEAw4zF"
    "LCwExGXFgWRVGEu0u2LRW+q6LtDMQIIUaIlItEBipln5MY+1wAYZ8J3utzcq7PA631WYCxPges1WeA7j5HVEOoPkMURREq5fcR49cB4bfx3peh"
    "OPddtPZVMPbltb7b/U0kih5VKRkszUxNwjyYyVkYFhwSozCdxCA0oAf1VVX0BCYgwJNCBxdt2eVtxUVbdnlbcdGWXd5WXLRll7cVh2hIWtxHSh"
    "bSXgu110Lba1GLWVLLLNkyS2qZJd8yO1Kag4imYo0MAQAA",
]

TABLE = []
for n in range(256):
    for _ in range(8):
        n = n >> 1 ^ 0x82F63B78 if n & 1 else n >> 1
    TABLE.append(n)


def crc32c(data):
    c = 0xFFFFFFFF
    for b in data:
        c = TABLE[(c ^ b) & 255] ^ c >> 8
    return c ^ 0xFFFFFFFF


class In:
    def __init__(self, data):
        self.data, self.at = data, 0

    def num(self, form):
        v, = struct.unpack_from(">" + form, self.data, self.at)
        self.at += struct.calcsize(">" + form)
        return v

    def take(self, n):
        self.at += n
        return self.data[self.at - n:self.at]

    def str(self):
        n = self.num("h")
        return None if n < 0 else self.take(n).decode()

    def bytes(self):
        return self.take(max(0, self.num("i")))

    def list(self, one):
        return [one() for _ in range(max(0, self.num("i")))]


def text(s):
    return struct.pack(">h", -1) if s is None else struct.pack(">h", len(s.encode())) + s.encode()


def blob(b):
    return struct.pack(">i", len(b)) + b


def array(parts):
    return struct.pack(">i", len(parts)) + b"".join(parts)


lock = threading.Condition()
topics = {}
once = set()
numbers = {}
producers = [1000]


def make(name, partitions):
    topics[name] = [[] for _ in range(partitions)]


def end(log):
    return log[-1][0] + log[-1][1] if log else 0


def put(log, batch):
    count, = struct.unpack_from(">i", batch, 57)
    base = end(log)
    log.append((base, count, struct.pack(">q", base) + batch[8:]))
    return base


for name, n in [("plain", 3), ("lost", 1), ("moved", 1), ("small", 1), ("refused", 1), ("packed", 1), ("work", 4)]:
    make(name, n)
for p in PACKED:
    put(topics["packed"][0], base64.b64decode(p))


def first_time(what):
    if what in once:
        return False
    once.add(what)
    return True


def produce(r):
    r.str(), r.num("h"), r.num("i")
    (name, [(p, batch)]), = r.list(lambda: (r.str(), r.list(lambda: (r.num("i"), r.bytes()))))
    said, = struct.unpack_from(">I", batch, 17)
    log = topics[name][p]
    producer, _epoch, number, count = struct.unpack_from(">qhii", batch, 43)
    code, base = 0, -1
    last = numbers.get((producer, name, p), (-1, 0, 0))
    if said != crc32c(batch[21:]) or len(batch) != 12 + struct.unpack_from(">i", batch, 8)[0]:
        code = 2
    elif name == "refused":
        code = 29
    elif name == "small" and len(batch) > 500:
        code = 10
    elif name == "moved" and first_time("moved"):
        code = 6
    elif number == last[0]:
        base = last[2]
    elif number != last[0] + last[1] if last[1] else number != 0:
        code = 45
    else:
        base = put(log, batch)
        numbers[(producer, name, p)] = (number, count, base)
        lock.notify_all()
    if name == "lost" and first_time("lost"):
        return None
    answer = struct.pack(">ihqqq", p, code, base, -1, 0) + array([]) + text(None)
    return array([text(name) + array([answer])]) + struct.pack(">i", 0)


def fetch(r):
    r.num("i")
    until = time.time() + r.num("i") / 1000
    r.num("i"), r.num("i"), r.num("b"), r.num("i"), r.num("i")
    asked = r.list(lambda: (r.str(), r.list(lambda: (r.num("i"), r.num("i"), r.num("q"), r.num("q"), r.num("i")))))
    r.num("i"), r.str()
    while True:
        out, some = [], False
        for name, parts in asked:
            each = []
            for p, _epoch, offset, _start, _most in parts:
                log = topics[name][p] if name in topics else []
                code = 3 if name not in topics else 1 if offset > end(log) else 0
                # as Kafka does, the whole of the batch that has the offset
                data = b"".join(b for base, n, b in log if base + n > offset)
                some = some or code != 0 or data != b""
                each.append(struct.pack(">ihqqq", p, code, end(log), end(log), 0) + array([]) + struct.pack(">i", -1) + blob(data))
            out.append(text(name) + array(each))
        left = until - time.time()
        if some or left <= 0:
            return struct.pack(">ihi", 0, 0, 0) + array(out)
        lock.wait(left)


def offsets(r):
    r.num("i"), r.num("b")
    out = []
    for name, parts in r.list(lambda: (r.str(), r.list(lambda: (r.num("i"), r.num("q"))))):
        out.append(text(name) + array([struct.pack(">ihqq", p, 0, -1, 0 if when == -2 else end(topics[name][p])) for p, when in parts]))
    return struct.pack(">i", 0) + array(out)


def metadata(r):
    n = r.num("i")
    names = sorted(topics) if n < 0 else [r.str() for _ in range(n)]
    r.num("b")
    out = []
    for name in names:
        parts = [struct.pack(">hiii", 0, p, 0, 0) + array([struct.pack(">i", 0)]) * 2 + array([]) for p in range(len(topics.get(name, [])))]
        out.append(struct.pack(">h", 0 if name in topics else 3) + text(name) + b"\0" + array(parts))
    broker = struct.pack(">i", 0) + text("127.0.0.1") + struct.pack(">i", port) + text(None)
    return struct.pack(">i", 0) + array([broker]) + text("fake") + struct.pack(">i", 0) + array(out)


class Group:
    def __init__(self):
        self.members, self.joined, self.shares = {}, {}, {}
        self.generation, self.sharing, self.kept, self.named = 0, False, {}, 0


groups = {}


def join(r):
    g = groups.setdefault(r.str(), Group())
    r.num("i"), r.num("i")
    me = r.str()
    r.str(), r.str()
    (protocol, about), = r.list(lambda: (r.str(), r.bytes()))
    no = lambda code, id: struct.pack(">ihi", 0, code, -1) + text("") + text("") + text(id) + array([])
    if me == "":
        g.named += 1
        g.members["m%d" % g.named] = None
        return no(79, "m%d" % g.named)
    if me not in g.members:
        return no(25, me)
    g.sharing = True
    g.joined[me] = about
    lock.notify_all()
    now = g.generation
    while g.generation == now:
        if set(g.members) <= set(g.joined):
            g.generation += 1
            g.members, g.joined, g.shares, g.sharing = g.joined, {}, None, False
            lock.notify_all()
        else:
            lock.wait()
    leader = min(g.members)
    all = [text(m) + text(None) + blob(a) for m, a in sorted(g.members.items())] if me == leader else []
    return struct.pack(">ihi", 0, 0, g.generation) + text(protocol) + text(leader) + text(me) + array(all)


def sync(r):
    g = groups[r.str()]
    generation, me = r.num("i"), r.str()
    r.str()
    shares = dict(r.list(lambda: (r.str(), r.bytes())))
    if shares:
        g.shares = shares
        lock.notify_all()
    while g.shares is None and g.generation == generation and not g.sharing:
        lock.wait()
    if g.generation != generation or g.sharing:
        return struct.pack(">ih", 0, 27) + blob(b"")
    return struct.pack(">ih", 0, 0) + blob(g.shares.get(me, b""))


def standing(g, generation, me):
    return 25 if me not in g.members else 22 if generation != g.generation else 27 if g.sharing else 0


def heartbeat(r):
    g = groups[r.str()]
    code = standing(g, r.num("i"), r.str())
    r.str()
    return struct.pack(">ih", 0, code)


def leave(r):
    g = groups[r.str()]
    left = r.list(lambda: (r.str(), r.str()))
    for m, _ in left:
        g.members.pop(m, None)
        g.sharing = bool(g.members)
    lock.notify_all()
    return struct.pack(">ih", 0, 0) + array([text(m) + text(i) + struct.pack(">h", 0) for m, i in left])


def commit(r):
    g = groups[r.str()]
    code = standing(g, r.num("i"), r.str())
    r.str()
    out = []
    for name, parts in r.list(lambda: (r.str(), r.list(lambda: (r.num("i"), r.num("q"), r.num("i"), r.str())))):
        for p, offset, _, _ in parts:
            if code == 0:
                g.kept[(name, p)] = offset
        out.append(text(name) + array([struct.pack(">ih", p[0], code) for p in parts]))
    return struct.pack(">i", 0) + array(out)


def committed(r):
    g = groups.setdefault(r.str(), Group())
    out = []
    for name, parts in r.list(lambda: (r.str(), r.list(lambda: r.num("i")))):
        out.append(text(name) + array([struct.pack(">iqi", p, g.kept.get((name, p), -1), -1) + text("") + struct.pack(">h", 0) for p in parts]))
    return struct.pack(">i", 0) + array(out) + struct.pack(">h", 0)


def create(r):
    (name, n), = r.list(lambda: (r.str(), r.num("i"), r.num("h"), r.list(lambda: 0), r.list(lambda: (r.str(), r.str()))))[0][:2],
    r.num("i"), r.num("b")
    code = 36 if name in topics else 0
    if code == 0:
        make(name, max(n, 1))
    return struct.pack(">i", 0) + array([text(name) + struct.pack(">h", code) + text(None)])


def delete(r):
    name, = r.list(r.str)
    r.num("i")
    return struct.pack(">i", 0) + array([text(name) + struct.pack(">h", 0 if topics.pop(name, None) else 3)])


def coordinator(r):
    r.str(), r.num("b")
    return struct.pack(">ih", 0, 0) + text(None) + struct.pack(">i", 0) + text("127.0.0.1") + struct.pack(">i", port)


def producer(r):
    r.str(), r.num("i")
    producers[0] += 1
    return struct.pack(">ihqh", 0, 0, producers[0], 0)


def versions(r):
    return struct.pack(">h", 0) + array([struct.pack(">hhh", api, 0, v) for (api, v) in DO])


DO = {(0, 8): produce, (1, 11): fetch, (2, 2): offsets, (3, 7): metadata, (8, 7): commit, (9, 5): committed,
      (10, 2): coordinator, (11, 5): join, (12, 3): heartbeat, (13, 3): leave, (14, 3): sync, (18, 0): versions,
      (19, 4): create, (20, 3): delete, (22, 1): producer}


def serve(sock):
    f = sock.makefile("rb")
    while True:
        head = f.read(4)
        if len(head) < 4:
            return
        r = In(f.read(struct.unpack(">i", head)[0]))
        api, version, number = r.num("h"), r.num("h"), r.num("i")
        r.str()
        with lock:
            said = DO[(api, version)](r)
        if r.at != len(r.data):
            print("request %d: read %d of %d bytes" % (api, r.at, len(r.data)), flush=True)
            return
        if said is None:
            return
        sock.sendall(struct.pack(">ii", len(said) + 4, number) + said)


def run(sock):
    try:
        serve(sock)
        sock.shutdown(socket.SHUT_RDWR)
    except OSError:
        pass
    sock.close()


listener = socket.create_server(("127.0.0.1", 0))
port = listener.getsockname()[1]
print(port, flush=True)
while True:
    threading.Thread(target=run, args=(listener.accept()[0],), daemon=True).start()
