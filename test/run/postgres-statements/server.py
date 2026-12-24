"""A Postgres server that takes any login and answers each query with the kinds
of the messages it came in (`P` parses, `C` closes a statement) and its text.
It keeps statements by name. `forget` drops them all, `alter` makes the ones
it has fail with 0A000, `BEGIN` and `COMMIT` are a transaction's."""
import socket
import struct
import threading


def message(kind, body):
    return kind + struct.pack(">I", len(body) + 4) + body


def serve(sock):
    f = sock.makefile("rb")
    f.read(struct.unpack(">I", f.read(4))[0] - 4)
    state = b"I"
    sock.sendall(message(b"R", struct.pack(">I", 0)) + message(b"Z", state))
    kept, stale = {}, set()
    while True:
        kinds, text, code, described = b"", b"", None, False
        while not kinds.endswith((b"S", b"Q")):
            kind = f.read(1)
            if kind in (b"", b"X"):
                return
            body = f.read(struct.unpack(">I", f.read(4))[0] - 4)
            kinds += kind
            if kind == b"Q":
                text, described = body[:-1], True
            elif kind == b"C":
                kept.pop(body[1:-1], None)
                stale.discard(body[1:-1])
            elif kind == b"P":
                name, sql = body.split(b"\0")[:2]
                kept[name] = sql
            elif kind == b"D":
                described = True
            elif kind == b"B":
                name = body.split(b"\0")[1]
                text = kept.get(name, b"")
                code = b"26000" if name not in kept else b"0A000" if name in stale else None
        if text == b"forget":
            kept, stale = {}, set()
        if text == b"alter":
            stale = set(kept)
        if text == b"BEGIN":
            state = b"T"
        if text in (b"COMMIT", b"ROLLBACK"):
            state = b"I"
        if state == b"E":
            code = b"25P02"
        if code:
            state = b"E" if state in b"TE" else state
            sock.sendall(message(b"E", b"C" + code + b"\0Mno\0\0") + message(b"Z", state))
            continue
        value = b"%s %s, %d kept" % (kinds, text, len([n for n in kept if n]))
        columns = message(b"T", struct.pack(">H", 1) + b"v\0" + struct.pack(">IHIhIH", 0, 0, 25, -1, 0, 0))
        sock.sendall((columns if described else b"") + message(b"D", struct.pack(">HI", 1, len(value)) + value)
                     + message(b"C", b"SELECT 1\0") + message(b"Z", state))


def run(sock):
    try:
        serve(sock)
    except (OSError, struct.error):
        pass
    sock.close()


listener = socket.create_server(("127.0.0.1", 0))
print(listener.getsockname()[1], flush=True)
while True:
    threading.Thread(target=run, args=(listener.accept()[0],), daemon=True).start()
